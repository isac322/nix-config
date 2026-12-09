#!/usr/bin/env python3
"""Append-only JSONL cleanup-resource ledger manager and fail-closed sweeper."""

from __future__ import annotations

import argparse
from collections import deque
import datetime
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

DEFAULT_LEDGER_DIR = os.path.expanduser("~/.cache/cleanup-ledgers")
DEFAULT_CAMOFOX_URL = "http://127.0.0.1:9377"
DEFAULT_CAMOFOX_USER = "omp"
SYSTEM_TMP_ROOTS = ("/tmp", "/data/tmp")

KNOWN_RECORD_TYPES = frozenset(
    {"add", "removed", "link", "unreported", "resolved", "unresolved", "kept"}
)
VALID_LINK_MODES = frozenset({"child", "parent", "takeover"})
BUILTIN_DOCKER_NETWORKS = frozenset({"bridge", "host", "none"})
ADVISORY_DIR_NAMES = frozenset(
    {"dist", ".output", ".next", "build", "target", "coverage", ".astro", ".parcel-cache"}
)
EXCLUDED_ADVISORY_NAMES = frozenset(
    {".env", "node_modules", ".venv", "venv", "__pycache__", ".turbo", ".git"}
)
COMPOSE_FILENAMES = ("compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml")
WILDCARD_CHARS = ("*", "?", "[")
COMPOSE_NAME_RE = re.compile(
    r"^name\s*:\s*['\"]?([A-Za-z0-9][A-Za-z0-9_.-]*)['\"]?\s*(?:#.*)?$"
)
WILDCARD_TOKEN_MIN_LEN = 4


def utc_now_iso() -> str:
    return (
        datetime.datetime.now(datetime.timezone.utc)
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z")
    )


def parse_iso_utc(raw: Any) -> datetime.datetime | None:
    if not isinstance(raw, str) or not raw.strip():
        return None
    s = raw.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    # Normalize Docker Go timestamps such as "2026-12-09 14:21:05 +0900 KST"
    m = re.match(
        r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.(\d+))?(?:\s*(Z|[+-]\d{2}:?\d{2}))?",
        s,
    )
    if m:
        date_p, time_p, frac_p, tz_p = m.groups()
        frac_norm = f".{frac_p[:6]}" if frac_p else ""
        if tz_p and re.match(r"^[+-]\d{4}$", tz_p):
            tz_p = f"{tz_p[:3]}:{tz_p[3:]}"
        elif not tz_p:
            tz_p = "+00:00"
        try:
            return datetime.datetime.fromisoformat(f"{date_p}T{time_p}{frac_norm}{tz_p}").astimezone(
                datetime.timezone.utc
            )
        except ValueError:
            return None
    try:
        dt = datetime.datetime.fromisoformat(s)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        return dt.astimezone(datetime.timezone.utc)
    except ValueError:
        return None


def slugify_segment(value: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9._-]+", "-", value.strip()).strip("-")
    cleaned = re.sub(r"-{2,}", "-", cleaned)
    if not cleaned:
        raise ValueError(f"invalid empty identifier segment: {value!r}")
    return cleaned


def validate_exact_id(value: str, label: str = "id") -> str:
    if not value or not value.strip():
        raise ValueError(f"{label} must not be empty")
    if any(ch in value for ch in WILDCARD_CHARS):
        raise ValueError(f"{label} must be an exact identifier, not a wildcard pattern: {value!r}")
    return value


def append_jsonl(path: Path, record: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    line = json.dumps(record, separators=(",", ":"), ensure_ascii=False) + "\n"
    fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
    try:
        os.write(fd, line.encode("utf-8"))
    finally:
        os.close(fd)


def run_cmd(cmd: list[str], timeout: float = 10.0) -> tuple[int, str, str]:
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except FileNotFoundError as exc:
        return 127, "", str(exc)
    except subprocess.TimeoutExpired as exc:
        return 124, exc.stdout or "", f"timed out after {timeout}s"


def parse_ledger_filename(path: Path) -> tuple[str | None, str | None, str | None]:
    stem = path.name
    if stem.endswith(".jsonl"):
        stem = stem[:-6]
    parts = stem.split("--")
    if len(parts) >= 3:
        return parts[0], parts[1], "--".join(parts[2:])
    return None, None, None


def read_ledger_records(
    path: Path,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]], str | None]:
    records: list[dict[str, Any]] = []
    malformed: list[dict[str, Any]] = []
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        return records, malformed, str(exc)
    for idx, raw_line in enumerate(text.splitlines(), start=1):
        stripped = raw_line.strip()
        if not stripped:
            continue
        try:
            obj = json.loads(stripped)
        except json.JSONDecodeError as exc:
            malformed.append(
                {
                    "ledger": str(path),
                    "line": idx,
                    "raw": raw_line[:200],
                    "error": f"invalid JSON: {exc.msg}",
                }
            )
            continue
        if not isinstance(obj, dict) or not isinstance(obj.get("type"), str):
            malformed.append(
                {
                    "ledger": str(path),
                    "line": idx,
                    "raw": raw_line[:200],
                    "error": "record must be a JSON object with string 'type'",
                }
            )
            continue
        if obj["type"] not in KNOWN_RECORD_TYPES:
            malformed.append(
                {
                    "ledger": str(path),
                    "line": idx,
                    "raw": raw_line[:200],
                    "error": f"unknown record type: {obj['type']!r}",
                }
            )
            continue
        records.append(obj)
    return records, malformed, None


def normalize_path_key(raw: str) -> str:
    try:
        p = Path(raw).expanduser()
        if p.is_symlink() and not p.exists():
            return str(p.parent.resolve() / p.name)
        return str(p.resolve())
    except OSError:
        return raw


def load_ledger_graph(root_ledger: Path) -> dict[str, Any]:
    root_abs = Path(normalize_path_key(str(root_ledger)))
    if not root_abs.exists():
        return {
            "error": f"ledger file does not exist: {root_abs}",
            "read_ledgers": [],
            "adds": [],
            "unreported": [],
            "unresolved": [],
            "malformed_lines": [],
            "unaccepted_links": [],
            "first_timestamp": None,
            "sessions": set(),
            "tasks": set(),
            "projects": set(),
        }

    visited: set[str] = set()
    read_ledgers: list[str] = []
    ledger_records: dict[str, list[dict[str, Any]]] = {}
    malformed_lines: list[dict[str, Any]] = []
    unaccepted_links: list[dict[str, Any]] = []
    queue: deque[tuple[str, str | None, str | None]] = deque([(str(root_abs), None, None)])

    while queue:
        current_raw, via_mode, link_session = queue.popleft()
        current_key = normalize_path_key(current_raw)
        if current_key in visited:
            if via_mode is not None:
                unaccepted_links.append(
                    {
                        "ledger": current_key,
                        "mode": via_mode,
                        "session": link_session,
                        "reason": "cyclic or duplicate link target already visited",
                    }
                )
            continue

        current_path = Path(current_key)
        recs, bad, err = read_ledger_records(current_path)
        if err is not None:
            unaccepted_links.append(
                {
                    "ledger": current_key,
                    "mode": via_mode or "root",
                    "session": link_session,
                    "reason": f"unreadable ledger: {err}",
                }
            )
            if via_mode is None:
                return {
                    "error": f"cannot read root ledger {current_key}: {err}",
                    "read_ledgers": [],
                    "adds": [],
                    "unreported": [],
                    "unresolved": [],
                    "malformed_lines": [],
                    "unaccepted_links": unaccepted_links,
                    "first_timestamp": None,
                    "sessions": set(),
                    "tasks": set(),
                    "projects": set(),
                }
            continue

        visited.add(current_key)
        read_ledgers.append(current_key)
        ledger_records[current_key] = recs
        malformed_lines.extend(bad)

        for rec in recs:
            if rec.get("type") != "link":
                continue
            mode = rec.get("mode")
            if mode == "parent":
                continue
            if mode not in ("child", "takeover"):
                unaccepted_links.append(
                    {
                        "source": current_key,
                        "ledger": str(rec.get("ledger")),
                        "mode": mode,
                        "session": rec.get("session"),
                        "reason": f"unknown link mode: {mode!r}",
                    }
                )
                continue
            target_raw = rec.get("ledger")
            target_session = rec.get("session")
            if not isinstance(target_raw, str) or not os.path.isabs(target_raw):
                unaccepted_links.append(
                    {
                        "source": current_key,
                        "ledger": str(target_raw),
                        "mode": mode,
                        "session": target_session,
                        "reason": "linked ledger path must be an absolute path",
                    }
                )
                continue
            target_key = normalize_path_key(target_raw)
            if target_key in visited:
                unaccepted_links.append(
                    {
                        "source": current_key,
                        "ledger": target_key,
                        "mode": mode,
                        "session": target_session,
                        "reason": "cyclic or duplicate link",
                    }
                )
                continue
            target_recs, _, target_err = read_ledger_records(Path(target_key))
            if target_err is not None:
                unaccepted_links.append(
                    {
                        "source": current_key,
                        "ledger": target_key,
                        "mode": mode,
                        "session": target_session,
                        "reason": f"missing or unreadable target ledger: {target_err}",
                    }
                )
                continue

            if mode == "child":
                parent_sessions = {
                    r.get("session")
                    for r in recs
                    if isinstance(r.get("session"), str)
                }
                _, root_fn_session, _ = parse_ledger_filename(Path(current_key))
                if root_fn_session:
                    parent_sessions.add(root_fn_session)
                has_parent_backlink = any(
                    r.get("type") == "link"
                    and r.get("mode") == "parent"
                    and (
                        r.get("session") in parent_sessions
                        or (
                            isinstance(r.get("ledger"), str)
                            and normalize_path_key(r["ledger"]) == current_key
                        )
                    )
                    for r in target_recs
                )
                if not has_parent_backlink:
                    unaccepted_links.append(
                        {
                            "source": current_key,
                            "ledger": target_key,
                            "mode": "child",
                            "session": target_session,
                            "reason": "child ledger lacks matching parent link back to this session",
                        }
                    )
                    continue
            elif mode == "takeover":
                if not isinstance(target_session, str) or not target_session:
                    unaccepted_links.append(
                        {
                            "source": current_key,
                            "ledger": target_key,
                            "mode": "takeover",
                            "session": target_session,
                            "reason": "takeover link lacks session identifier",
                        }
                    )
                    continue
                _, fn_session, _ = parse_ledger_filename(Path(target_key))
                target_adds = [r for r in target_recs if r.get("type") == "add"]
                has_matching_add = all(
                    r.get("session") == target_session for r in target_adds
                )
                if fn_session != target_session or not has_matching_add:
                    unaccepted_links.append(
                        {
                            "source": current_key,
                            "ledger": target_key,
                            "mode": "takeover",
                            "session": target_session,
                            "reason": "takeover target filename or add records do not carry link session",
                        }
                    )
                    continue

            queue.append((target_key, mode, target_session))

    removed_pairs: set[tuple[str, str]] = set()
    removed_entries: set[str] = set()
    kept_entries: set[str] = set()
    kept_ids: set[str] = set()
    resolved_entries: set[str] = set()
    first_ts: datetime.datetime | None = None
    sessions: set[str] = set()
    tasks: set[str] = set()
    projects: set[str] = set()

    for ledger_key, recs in ledger_records.items():
        _, fn_sess, fn_task = parse_ledger_filename(Path(ledger_key))
        if fn_sess:
            sessions.add(fn_sess)
        if fn_task:
            tasks.add(fn_task)
        for rec in recs:
            ts = parse_iso_utc(rec.get("time"))
            if ts is not None and (first_ts is None or ts < first_ts):
                first_ts = ts
            sess = rec.get("session")
            if isinstance(sess, str) and sess:
                sessions.add(sess)
            proj = rec.get("project")
            if isinstance(proj, str) and proj:
                projects.add(proj)
            rtype = rec.get("type")
            entry = rec.get("entry")
            if rtype == "removed" and isinstance(entry, str):
                removed_entries.add(entry)
                if isinstance(rec.get("source"), str):
                    removed_pairs.add((entry, normalize_path_key(rec["source"])))
            elif rtype == "kept" and isinstance(entry, str):
                kept_entries.add(entry)
                kid = rec.get("id")
                if isinstance(kid, str) and kid:
                    kept_ids.add(kid)
                    if kid.startswith("/"):
                        kept_ids.add(normalize_path_key(kid))
            elif rtype == "resolved" and isinstance(entry, str):
                resolved_entries.add(entry)

    open_adds: list[dict[str, Any]] = []
    open_unreported: list[dict[str, Any]] = []
    open_unresolved: list[dict[str, Any]] = []

    for ledger_key, recs in ledger_records.items():
        for rec in recs:
            rtype = rec.get("type")
            entry = rec.get("entry")
            if rtype == "add":
                if not isinstance(entry, str) or (entry, ledger_key) not in removed_pairs:
                    open_adds.append({"ledger": ledger_key, **rec})
            elif rtype == "unreported":
                if not isinstance(entry, str) or entry not in resolved_entries:
                    open_unreported.append({"ledger": ledger_key, **rec})
            elif rtype == "unresolved":
                is_removed = isinstance(entry, str) and entry in removed_entries
                if not isinstance(entry, str) or (not is_removed and entry not in kept_entries):
                    open_unresolved.append({"ledger": ledger_key, **rec})

    return {
        "error": None,
        "read_ledgers": read_ledgers,
        "adds": open_adds,
        "unreported": open_unreported,
        "unresolved": open_unresolved,
        "malformed_lines": malformed_lines,
        "unaccepted_links": unaccepted_links,
        "kept_ids": kept_ids,
        "first_timestamp": first_ts,
        "sessions": sessions,
        "tasks": tasks,
        "projects": projects,
    }


def discover_compose_projects(workspace: Path | None, ledger_projects: set[str]) -> set[str]:
    projects: set[str] = {p.lower() for p in ledger_projects if p}
    if workspace is None:
        return projects
    ws_name = workspace.name
    if ws_name:
        projects.add(ws_name.lower())
        normalized = re.sub(r"[^a-z0-9_-]", "", ws_name.lower())
        if normalized:
            projects.add(normalized)
    for fname in COMPOSE_FILENAMES:
        fpath = workspace / fname
        if not fpath.is_file():
            continue
        try:
            for line in fpath.read_text(encoding="utf-8").splitlines():
                m = COMPOSE_NAME_RE.match(line)
                if m:
                    projects.add(m.group(1).lower())
        except OSError:
            continue
    return projects


def parse_docker_labels(raw: Any) -> dict[str, str]:
    result: dict[str, str] = {}
    if isinstance(raw, dict):
        return {str(k): str(v) for k, v in raw.items()}
    if not isinstance(raw, str) or not raw:
        return result
    for part in raw.split(","):
        if "=" in part:
            k, v = part.split("=", 1)
            result[k.strip()] = v.strip()
    return result


def matches_project_or_tokens(
    name: str, labels: dict[str, str], projects: set[str], tokens: set[str]
) -> bool:
    lname = name.lower()
    comp_proj = labels.get("com.docker.compose.project", "").lower()
    if comp_proj:
        return comp_proj in projects
    for proj in projects:
        if lname == proj or lname.startswith(f"{proj}_") or lname.startswith(f"{proj}-"):
            return True
    for tok in tokens:
        if len(tok) >= WILDCARD_TOKEN_MIN_LEN and tok.lower() in lname:
            return True
    return False


def docker_json_lines(cmd: list[str]) -> tuple[list[dict[str, Any]], str | None]:
    rc, out, err = run_cmd(cmd)
    if rc != 0:
        msg = (err or out or f"exit {rc}").strip()
        return [], msg
    stripped = out.strip()
    if stripped.startswith("["):
        try:
            arr = json.loads(stripped)
            if isinstance(arr, list):
                return [item for item in arr if isinstance(item, dict)], None
        except json.JSONDecodeError as exc:
            return [], f"invalid JSON array from {cmd[0]}: {exc.msg}"
    rows: list[dict[str, Any]] = []
    for line in out.splitlines():
        s = line.strip()
        if not s:
            continue
        try:
            obj = json.loads(s)
            if isinstance(obj, dict):
                rows.append(obj)
        except json.JSONDecodeError:
            continue
    return rows, None


def probe_docker(
    projects: set[str],
    tokens: set[str],
    session_ids: set[str],
    open_ids_by_kind: dict[str, set[str]],
    first_ts: datetime.datetime | None,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    rc, _, err = run_cmd(["docker", "ps", "-a", "-q"])
    if rc != 0:
        return {
            "status": "unavailable",
            "reason": (err or f"docker exited {rc}").strip(),
        }, []

    candidates: list[dict[str, Any]] = []
    open_all = set().union(*open_ids_by_kind.values()) if open_ids_by_kind else set()

    ps_rows, ps_err = docker_json_lines(["docker", "ps", "-a", "--format", "{{json .}}"])
    vol_rows, vol_err = docker_json_lines(["docker", "volume", "ls", "--format", "{{json .}}"])
    net_rows, net_err = docker_json_lines(["docker", "network", "ls", "--format", "{{json .}}"])
    comp_rows, comp_err = docker_json_lines(["docker", "compose", "ls", "--all", "--format", "json"])
    img_rows, img_err = docker_json_lines(["docker", "image", "ls", "--format", "{{json .}}"])

    comp_fatal_err = (
        comp_err
        if comp_err and "is not a docker command" not in comp_err.lower()
        else None
    )
    if ps_err or vol_err or net_err or img_err or comp_fatal_err:
        return {
            "status": "error",
            "reason": ps_err or vol_err or net_err or img_err or comp_fatal_err or "docker probe failed",
        }, []

    # Map volume mounts across all containers so unattached vs attached volumes are explicit.
    volume_attachments: dict[str, list[str]] = {}
    all_cids = [r.get("ID") for r in ps_rows if isinstance(r.get("ID"), str) and r.get("ID")]
    if all_cids:
        rc_insp, out_insp, _ = run_cmd(["docker", "inspect", *all_cids])
        if rc_insp == 0 and out_insp.strip():
            try:
                insp_list = json.loads(out_insp)
                for item in insp_list:
                    cname = str(item.get("Name", "")).lstrip("/") or str(item.get("Id", ""))[:12]
                    for mount in item.get("Mounts") or []:
                        if mount.get("Type") == "volume" and mount.get("Name"):
                            volume_attachments.setdefault(mount["Name"], []).append(cname)
            except json.JSONDecodeError:
                pass

    # Containers
    matched_cnames: list[str] = []
    c_meta_by_row: dict[str, dict[str, Any]] = {}
    for row in ps_rows:
        cname = str(row.get("Names") or "").strip()
        cid = str(row.get("ID") or "").strip()
        labels = parse_docker_labels(row.get("Labels"))
        if cname in open_all or cid in open_all:
            continue
        if matches_project_or_tokens(cname, labels, projects, tokens):
            matched_cnames.append(cname or cid)
            c_meta_by_row[cname or cid] = {"row": row, "labels": labels}

    if matched_cnames:
        rc_c, out_c, _ = run_cmd(["docker", "inspect", *matched_cnames])
        insp_map: dict[str, dict[str, Any]] = {}
        if rc_c == 0 and out_c.strip():
            try:
                for item in json.loads(out_c):
                    key = str(item.get("Name", "")).lstrip("/")
                    insp_map[key] = item
            except json.JSONDecodeError:
                pass
        for cname in matched_cnames:
            meta = c_meta_by_row[cname]
            insp = insp_map.get(cname, {})
            created_raw = insp.get("Created") or meta["row"].get("CreatedAt")
            created_dt = parse_iso_utc(created_raw)
            preexisting = bool(first_ts and created_dt and created_dt < first_ts)
            candidates.append(
                {
                    "kind": "container",
                    "id": cname,
                    "ownership": "unproven",
                    "preexisting_likely": preexisting,
                    "created_at": created_raw,
                    "compose_project": meta["labels"].get("com.docker.compose.project"),
                    "state": meta["row"].get("State") or meta["row"].get("Status"),
                }
            )

    # Volumes
    matched_vnames: list[str] = []
    v_labels: dict[str, dict[str, str]] = {}
    for row in vol_rows:
        vname = str(row.get("Name") or "").strip()
        if not vname or vname in open_all:
            continue
        labels = parse_docker_labels(row.get("Labels"))
        if matches_project_or_tokens(vname, labels, projects, tokens):
            matched_vnames.append(vname)
            v_labels[vname] = labels

    if matched_vnames:
        rc_v, out_v, _ = run_cmd(["docker", "volume", "inspect", *matched_vnames])
        vinsp_map: dict[str, dict[str, Any]] = {}
        if rc_v == 0 and out_v.strip():
            try:
                for item in json.loads(out_v):
                    if item.get("Name"):
                        vinsp_map[item["Name"]] = item
            except json.JSONDecodeError:
                pass
        for vname in matched_vnames:
            insp = vinsp_map.get(vname, {})
            labels = parse_docker_labels(insp.get("Labels")) or v_labels[vname]
            created_raw = insp.get("CreatedAt")
            created_dt = parse_iso_utc(created_raw)
            preexisting = bool(first_ts and created_dt and created_dt < first_ts)
            candidates.append(
                {
                    "kind": "docker-volume",
                    "id": vname,
                    "ownership": "unproven",
                    "preexisting_likely": preexisting,
                    "created_at": created_raw,
                    "attached_containers": volume_attachments.get(vname, []),
                    "compose_project": labels.get("com.docker.compose.project"),
                }
            )

    # Networks
    matched_nnames: list[str] = []
    n_labels: dict[str, dict[str, str]] = {}
    for row in net_rows:
        nname = str(row.get("Name") or "").strip()
        if not nname or nname in BUILTIN_DOCKER_NETWORKS or nname in open_all:
            continue
        labels = parse_docker_labels(row.get("Labels"))
        if matches_project_or_tokens(nname, labels, projects, tokens):
            matched_nnames.append(nname)
            n_labels[nname] = labels

    if matched_nnames:
        rc_n, out_n, _ = run_cmd(["docker", "network", "inspect", *matched_nnames])
        ninsp_map: dict[str, dict[str, Any]] = {}
        if rc_n == 0 and out_n.strip():
            try:
                for item in json.loads(out_n):
                    if item.get("Name"):
                        ninsp_map[item["Name"]] = item
            except json.JSONDecodeError:
                pass
        for nname in matched_nnames:
            insp = ninsp_map.get(nname, {})
            labels = parse_docker_labels(insp.get("Labels")) or n_labels[nname]
            created_raw = insp.get("Created")
            created_dt = parse_iso_utc(created_raw)
            preexisting = bool(first_ts and created_dt and created_dt < first_ts)
            attached = [
                str(c.get("Name", k)) for k, c in (insp.get("Containers") or {}).items()
            ]
            candidates.append(
                {
                    "kind": "docker-network",
                    "id": nname,
                    "ownership": "unproven",
                    "preexisting_likely": preexisting,
                    "created_at": created_raw,
                    "attached_containers": attached,
                    "compose_project": labels.get("com.docker.compose.project"),
                }
            )

    # Compose stacks (non-empty)
    for row in comp_rows:
        pname = str(row.get("Name") or "").strip()
        if not pname or pname in open_all:
            continue
        if pname.lower() in projects or matches_project_or_tokens(pname, {}, projects, tokens):
            candidates.append(
                {
                    "kind": "compose-stack",
                    "id": pname,
                    "ownership": "unproven",
                    "preexisting_likely": False,
                    "status": row.get("Status"),
                    "config_files": row.get("ConfigFiles"),
                }
            )

    # Local-only images explicitly named after workspace project / tokens (never pulled third-party bases)
    for row in img_rows:
        repo = str(row.get("Repository") or "").strip()
        tag = str(row.get("Tag") or "").strip()
        ref = f"{repo}:{tag}" if tag and tag != "<none>" else repo
        if not repo or repo == "<none>" or ref in open_all or repo in open_all:
            continue
        # Only match local project-prefixed images without registry slash or containing explicit session ID
        is_local_proj = "/" not in repo and any(
            repo.lower() == p or repo.lower().startswith(f"{p}-") or repo.lower().startswith(f"{p}_")
            for p in projects
        )
        has_session_tok = any(len(s) >= 6 and s.lower() in repo.lower() for s in session_ids)
        if not (is_local_proj or has_session_tok):
            continue
        created_dt = parse_iso_utc(row.get("CreatedAt"))
        preexisting = bool(first_ts and created_dt and created_dt < first_ts)
        candidates.append(
            {
                "kind": "docker-image",
                "id": ref,
                "ownership": "unproven",
                "preexisting_likely": preexisting,
                "created_at": row.get("CreatedAt"),
            }
        )

    return {"status": "ok"}, candidates


def probe_filesystem(
    workspace: Path | None,
    tmp_tokens: set[str],
    cache_tokens: set[str],
    open_adds: list[dict[str, Any]],
    first_ts: datetime.datetime | None,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    home_cache_real = normalize_path_key("~/.cache")
    search_roots: list[tuple[Path, list[str]]] = []
    seen_roots: set[str] = set()
    valid_tmp = [t.lower() for t in tmp_tokens if len(t) >= WILDCARD_TOKEN_MIN_LEN]
    valid_cache = [t.lower() for t in cache_tokens if len(t) >= WILDCARD_TOKEN_MIN_LEN]
    raw_roots = [*SYSTEM_TMP_ROOTS, os.environ.get("TMPDIR", ""), os.path.expanduser("~/.cache")]
    for raw in raw_roots:
        if not raw:
            continue
        p = Path(os.path.expanduser(raw))
        if not p.is_dir():
            continue
        rp = str(p.resolve())
        if rp not in seen_roots:
            seen_roots.add(rp)
            toks = valid_cache if rp == home_cache_real else valid_tmp
            search_roots.append((p, toks))

    open_paths = {
        normalize_path_key(str(a["id"]))
        for a in open_adds
        if isinstance(a.get("id"), str) and a["id"].startswith("/")
    }
    ledger_dir_real = normalize_path_key(DEFAULT_LEDGER_DIR)
    ws_real = str(workspace.resolve()) if workspace and workspace.exists() else None
    candidates: list[dict[str, Any]] = []

    if not valid_tmp and not valid_cache:
        return {"status": "ok", "roots_checked": [str(r) for r, _ in search_roots]}, candidates

    for root, root_tokens in search_roots:
        if not root_tokens:
            continue
        try:
            entries = list(root.iterdir())
        except OSError:
            continue
        for entry in entries:
            entry_real = normalize_path_key(str(entry))
            if entry_real == ledger_dir_real or (ws_real and entry_real == ws_real):
                continue
            if entry_real in open_paths:
                continue
            name_lower = entry.name.lower()
            if not any(tok in name_lower for tok in root_tokens):
                continue
            preexisting = False
            try:
                st = entry.lstat()
                mtime = datetime.datetime.fromtimestamp(st.st_mtime, tz=datetime.timezone.utc)
                if first_ts and mtime < first_ts:
                    preexisting = True
            except OSError:
                pass
            candidates.append(
                {
                    "kind": "scratch-path",
                    "id": str(entry),
                    "ownership": "unproven",
                    "preexisting_likely": preexisting,
                }
            )

    return {"status": "ok", "roots_checked": [str(r) for r, _ in search_roots]}, candidates


def probe_git(
    workspace: Path | None,
    tokens: set[str],
    open_ids: set[str],
    first_ts: datetime.datetime | None,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    if workspace is None or not workspace.exists():
        return {"status": "skipped", "reason": "no workspace supplied"}, []
    rc, inside, err = run_cmd(["git", "-C", str(workspace), "rev-parse", "--is-inside-work-tree"])
    if rc != 0 or inside.strip() != "true":
        return {"status": "skipped", "reason": "workspace is not a git work tree"}, []

    candidates: list[dict[str, Any]] = []
    ws_real = str(workspace.resolve())
    valid_tokens = [t.lower() for t in tokens if len(t) >= WILDCARD_TOKEN_MIN_LEN]

    # Extra git worktrees created during this session or matching session/task tokens
    rc_wt, out_wt, err_wt = run_cmd(["git", "-C", str(workspace), "worktree", "list", "--porcelain"])
    if rc_wt != 0:
        return {"status": "error", "reason": err_wt.strip()}, []

    current_wt: dict[str, str] = {}
    worktrees: list[dict[str, str]] = []
    for line in out_wt.splitlines() + [""]:
        if not line.strip():
            if current_wt:
                worktrees.append(current_wt)
                current_wt = {}
        elif line.startswith("worktree "):
            current_wt["path"] = line[len("worktree ") :].strip()
        elif line.startswith("branch "):
            current_wt["branch"] = line[len("branch ") :].removeprefix("refs/heads/").strip()

    for idx, wt in enumerate(worktrees):
        wt_path = wt.get("path", "")
        if not wt_path:
            continue
        wt_real = normalize_path_key(wt_path)
        if idx == 0 or wt_real == ws_real or wt_real in open_ids or wt_path in open_ids:
            continue
        wt_branch = wt.get("branch", "")
        hay = f"{Path(wt_path).name} {wt_branch}".lower()
        token_hit = any(tok in hay for tok in valid_tokens)
        created_after = False
        try:
            git_marker = Path(wt_path) / ".git"
            st = (git_marker if git_marker.exists() else Path(wt_path)).lstat()
            mtime = datetime.datetime.fromtimestamp(st.st_mtime, tz=datetime.timezone.utc)
            if first_ts and mtime >= first_ts:
                created_after = True
        except OSError:
            pass
        if token_hit or created_after:
            candidates.append(
                {
                    "kind": "git-worktree",
                    "id": wt_path,
                    "branch": wt_branch or None,
                    "ownership": "unproven",
                    "preexisting_likely": bool(first_ts and not created_after),
                }
            )

    # refs/tmp/*
    rc_rt, out_rt, _ = run_cmd(
        ["git", "-C", str(workspace), "for-each-ref", "--format=%(refname)|%(committerdate:unix)", "refs/tmp"]
    )
    if rc_rt == 0:
        for line in out_rt.splitlines():
            if "|" not in line:
                continue
            refname, ts_raw = line.split("|", 1)
            if refname in open_ids:
                continue
            preexisting = False
            try:
                ct = datetime.datetime.fromtimestamp(int(ts_raw), tz=datetime.timezone.utc)
                if first_ts and ct < first_ts:
                    preexisting = True
            except ValueError:
                pass
            candidates.append(
                {
                    "kind": "git-tmp-ref",
                    "id": refname,
                    "ownership": "unproven",
                    "preexisting_likely": preexisting,
                }
            )

    # Stashes created during session or matching tokens
    rc_st, out_st, _ = run_cmd(
        ["git", "-C", str(workspace), "stash", "list", "--format=%gd|%ct|%gs"]
    )
    if rc_st == 0:
        for line in out_st.splitlines():
            parts = line.split("|", 2)
            if len(parts) != 3:
                continue
            ref, ct_raw, msg = parts
            if ref in open_ids:
                continue
            token_hit = any(tok in msg.lower() for tok in valid_tokens)
            created_after = False
            try:
                ct = datetime.datetime.fromtimestamp(int(ct_raw), tz=datetime.timezone.utc)
                if first_ts and ct >= first_ts:
                    created_after = True
            except ValueError:
                pass
            if token_hit or created_after:
                candidates.append(
                    {
                        "kind": "git-stash",
                        "id": ref,
                        "message": msg,
                        "ownership": "unproven",
                        "preexisting_likely": bool(first_ts and not created_after),
                    }
                )

    return {"status": "ok"}, candidates


def probe_processes(
    workspace: Path | None,
    session_ids: set[str],
    open_adds: list[dict[str, Any]],
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    rc, out, err = run_cmd(["ps", "-eo", "pid=,ppid=,command="])
    if rc != 0:
        return {"status": "unavailable", "reason": (err or f"ps exited {rc}").strip()}, []

    open_pids = {
        str(a.get("id")) for a in open_adds if a.get("kind") in {"process", "background-process", "preview-server"}
    }
    strict_session_tokens = [s.lower() for s in session_ids if len(s) >= 6]
    ws_str = str(workspace.resolve()) if workspace and workspace.exists() else (str(workspace) if workspace else "")
    ws_raw = str(workspace) if workspace else ""
    self_pid = os.getpid()
    parent_by_pid: dict[int, int] = {}
    parsed_rows: list[tuple[int, int, str]] = []
    for line in out.splitlines():
        m = re.match(r"^\s*(\d+)\s+(\d+)\s+(.+)$", line)
        if not m:
            continue
        pid_i = int(m.group(1))
        ppid_i = int(m.group(2))
        parent_by_pid[pid_i] = ppid_i
        parsed_rows.append((pid_i, ppid_i, m.group(3)))

    ancestors: set[int] = {self_pid}
    cur = parent_by_pid.get(self_pid, os.getppid())
    while cur and cur > 1 and cur not in ancestors:
        ancestors.add(cur)
        cur = parent_by_pid.get(cur, 0)

    candidates: list[dict[str, Any]] = []
    for pid, _, cmd in parsed_rows:
        pid_s = str(pid)
        if pid in ancestors or pid_s in open_pids or f"pid:{pid_s}" in open_pids:
            continue
        if "cleanup-ledger" in cmd or "cleanup_ledger.py" in cmd:
            continue
        # Ignore shells, agents, editors themselves
        exe = cmd.split()[0] if cmd.split() else ""
        exe_base = os.path.basename(exe)
        if exe_base in {"zsh", "bash", "sh", "fish", "claude", "codex", "omp", "omo", "agy", "herdr", "sshd", "ps"}:
            continue
        cmd_lower = cmd.lower()
        ws_hit = bool(
            (ws_str and len(ws_str) > 4 and ws_str in cmd)
            or (ws_raw and len(ws_raw) > 4 and ws_raw in cmd)
        )
        tok_hit = any(tok in cmd_lower for tok in strict_session_tokens)
        if ws_hit or tok_hit:
            candidates.append(
                {
                    "kind": "process",
                    "id": pid_s,
                    "command": cmd[:200],
                    "ownership": "unproven",
                }
            )

    return {"status": "ok"}, candidates


def probe_camofox(
    camofox_url: str,
    camofox_user: str,
    session_key: str | None,
    session_ids: set[str],
    open_adds: list[dict[str, Any]],
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    url = f"{camofox_url.rstrip('/')}/tabs?{urllib.parse.urlencode({'userId': camofox_user})}"
    req = urllib.request.Request(url, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=2.0) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, OSError, json.JSONDecodeError) as exc:
        return {"status": "unavailable", "reason": str(exc)}, []

    tabs = payload.get("tabs", []) if isinstance(payload, dict) else (payload if isinstance(payload, list) else [])
    open_tab_ids = {
        str(a.get("id")) for a in open_adds if a.get("kind") == "camofox-tab"
    }
    match_keys = {s for s in session_ids if len(s) >= 6}
    if session_key:
        match_keys.add(session_key)
    candidates: list[dict[str, Any]] = []
    if match_keys:
        for tab in tabs:
            if not isinstance(tab, dict):
                continue
            tid = str(tab.get("tabId") or tab.get("id") or "")
            tkey = str(tab.get("sessionKey") or "")
            if tkey in match_keys and tid and tid not in open_tab_ids:
                candidates.append(
                    {
                        "kind": "camofox-tab",
                        "id": tid,
                        "session_key": tkey,
                        "url": tab.get("url"),
                        "ownership": "unproven",
                    }
                )
    return {"status": "ok", "shared_tab_count": len(tabs)}, candidates


def probe_workspace_advisory(
    workspace: Path | None,
    first_ts: datetime.datetime | None,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    if workspace is None or not workspace.exists():
        return {"status": "skipped", "reason": "no workspace supplied"}, []
    rc, inside, _ = run_cmd(["git", "-C", str(workspace), "rev-parse", "--is-inside-work-tree"])
    if rc != 0 or inside.strip() != "true":
        return {"status": "skipped", "reason": "workspace is not a git work tree"}, []

    rc_st, out_st, err_st = run_cmd(
        ["git", "-C", str(workspace), "status", "--ignored", "--porcelain=v1", "-z"]
    )
    if rc_st != 0:
        return {"status": "error", "reason": err_st.strip()}, []

    advisory: list[dict[str, Any]] = []
    for entry in out_st.split("\0"):
        if len(entry) < 4:
            continue
        code = entry[:2]
        rel = entry[3:].rstrip("/")
        if code not in ("!!", "??"):
            continue
        parts = Path(rel).parts
        if any(p == ".env" or p.startswith(".env.") or p in EXCLUDED_ADVISORY_NAMES for p in parts):
            continue
        leaf = parts[-1] if parts else ""
        if leaf not in ADVISORY_DIR_NAMES:
            continue
        full = workspace / rel
        if not full.exists():
            continue
        try:
            st = full.lstat()
            mtime = datetime.datetime.fromtimestamp(st.st_mtime, tz=datetime.timezone.utc)
            preexisting = bool(first_ts and mtime < first_ts)
        except OSError:
            preexisting = False
        advisory.append(
            {
                "kind": "workspace-build-output",
                "id": rel,
                "path": str(full),
                "preexisting_likely": preexisting,
            }
        )

    return {"status": "ok"}, advisory


def cmd_init(args: argparse.Namespace) -> int:
    ws_base = slugify_segment(Path(args.workspace).expanduser().resolve().name)
    sess = slugify_segment(args.session)
    task = slugify_segment(args.task)
    ledger_dir = Path(args.ledger_dir).expanduser().resolve()
    ledger_dir.mkdir(parents=True, exist_ok=True)
    ledger_path = ledger_dir / f"{ws_base}--{sess}--{task}.jsonl"
    if not ledger_path.exists():
        fd = os.open(str(ledger_path), os.O_WRONLY | os.O_CREAT, 0o644)
        os.close(fd)
    if args.json:
        print(json.dumps({"ledger": str(ledger_path)}))
    else:
        print(str(ledger_path))
    return 0


def cmd_add(args: argparse.Namespace) -> int:
    validate_exact_id(args.kind, "kind")
    validate_exact_id(args.id, "id")
    validate_exact_id(args.session, "session")
    entry = secrets.token_hex(4)
    record: dict[str, Any] = {
        "time": utc_now_iso(),
        "type": "add",
        "entry": entry,
        "kind": args.kind,
        "id": args.id,
        "session": args.session,
    }
    if args.delete:
        record["delete"] = args.delete
    if args.project:
        record["project"] = args.project
    append_jsonl(Path(args.ledger).expanduser(), record)
    print(json.dumps(record, ensure_ascii=False) if args.json else f"{entry} {args.kind} {args.id}")
    return 0


def cmd_link(args: argparse.Namespace) -> int:
    if not os.path.isabs(args.target_ledger):
        raise ValueError(f"target-ledger must be an absolute path: {args.target_ledger!r}")
    validate_exact_id(args.session, "session")
    record = {
        "time": utc_now_iso(),
        "type": "link",
        "mode": args.mode,
        "ledger": args.target_ledger,
        "session": args.session,
    }
    append_jsonl(Path(args.ledger).expanduser(), record)
    print(json.dumps(record, ensure_ascii=False) if args.json else f"linked {args.mode} {args.target_ledger}")
    return 0


def cmd_mark(args: argparse.Namespace) -> int:
    ledger_path = Path(args.ledger).expanduser()
    status = args.status
    record: dict[str, Any] = {"time": utc_now_iso(), "type": status}

    if status == "removed":
        if not args.entry:
            raise ValueError("--entry is required for --status removed")
        validate_exact_id(args.id, "id")
        source = args.source or str(ledger_path.resolve())
        if not os.path.isabs(source):
            raise ValueError(f"--source must be an absolute path: {source!r}")
        record.update({"entry": args.entry, "id": args.id, "source": source})
    elif status == "kept":
        if not args.entry or not args.reason:
            raise ValueError("--entry and --reason are required for --status kept")
        validate_exact_id(args.id, "id")
        record.update({"entry": args.entry, "id": args.id, "reason": args.reason})
    elif status == "resolved":
        if not args.entry:
            raise ValueError("--entry is required for --status resolved")
        record["entry"] = args.entry
    elif status == "unresolved":
        validate_exact_id(args.id, "id")
        if not args.evidence:
            raise ValueError("--evidence is required for --status unresolved")
        record.update(
            {
                "entry": args.entry or secrets.token_hex(4),
                "id": args.id,
                "evidence": args.evidence,
            }
        )
    elif status == "unreported":
        if not args.agent:
            raise ValueError("--agent is required for --status unreported")
        paths = [p.strip() for p in (args.paths or "").split(",") if p.strip()]
        record.update(
            {
                "entry": args.entry or secrets.token_hex(4),
                "agent": args.agent,
                "paths": paths,
            }
        )

    append_jsonl(ledger_path, record)
    print(json.dumps(record, ensure_ascii=False) if args.json else f"{status} {record.get('entry', '')}")
    return 0


def cmd_sweep(args: argparse.Namespace) -> int:
    ledger_path = Path(args.ledger).expanduser()
    workspace = Path(args.workspace).expanduser().resolve() if args.workspace else None
    allow_unavailable = {
        p.strip() for part in (args.allow_unavailable or []) for p in part.split(",") if p.strip()
    }

    graph = load_ledger_graph(ledger_path)
    if graph["error"] is not None:
        report = {
            "clean": False,
            "exit_code": 2,
            "error": graph["error"],
            "probes": {},
        }
        if args.json:
            print(json.dumps(report, indent=2, ensure_ascii=False))
        else:
            print(f"ERROR: {graph['error']}", file=sys.stderr)
        return 2

    ws_fn, sess_fn, task_fn = parse_ledger_filename(ledger_path)
    tokens: set[str] = set()
    if workspace and workspace.name:
        tokens.add(workspace.name)
    elif ws_fn:
        tokens.add(ws_fn)
    tokens.update(graph["sessions"])
    tokens.update(graph["tasks"])
    if sess_fn:
        tokens.add(sess_fn)
    if task_fn:
        tokens.add(task_fn)

    projects = discover_compose_projects(workspace, graph["projects"])
    if ws_fn:
        projects.add(ws_fn.lower())

    open_ids_by_kind: dict[str, set[str]] = {}
    open_ids_all: set[str] = set()
    for add in graph["adds"]:
        aid = add.get("id")
        kind = str(add.get("kind") or "unknown")
        if isinstance(aid, str) and aid:
            open_ids_by_kind.setdefault(kind, set()).add(aid)
            open_ids_all.add(aid)
            if aid.startswith("/"):
                open_ids_all.add(normalize_path_key(aid))

    docker_tokens = set(graph["sessions"]) | set(graph["tasks"])
    if sess_fn:
        docker_tokens.add(sess_fn)
    if task_fn:
        docker_tokens.add(task_fn)

    all_sessions = set(graph["sessions"])
    if sess_fn:
        all_sessions.add(sess_fn)

    probes: dict[str, dict[str, Any]] = {}
    candidates: list[dict[str, Any]] = []

    p_docker, c_docker = probe_docker(
        projects, docker_tokens, all_sessions, open_ids_by_kind, graph["first_timestamp"]
    )
    probes["docker"] = p_docker
    candidates.extend(c_docker)

    p_fs, c_fs = probe_filesystem(
        workspace, tokens, docker_tokens, graph["adds"], graph["first_timestamp"]
    )
    probes["filesystem"] = p_fs
    candidates.extend(c_fs)

    p_git, c_git = probe_git(workspace, tokens, open_ids_all, graph["first_timestamp"])
    probes["git"] = p_git
    candidates.extend(c_git)

    p_proc, c_proc = probe_processes(workspace, all_sessions, graph["adds"])
    probes["processes"] = p_proc
    candidates.extend(c_proc)

    p_camo, c_camo = probe_camofox(
        args.camofox_url, args.camofox_user, args.camofox_session_key, all_sessions, graph["adds"]
    )
    probes["camofox"] = p_camo
    candidates.extend(c_camo)

    p_adv, advisory = probe_workspace_advisory(workspace, graph["first_timestamp"])
    probes["workspace_advisory"] = p_adv

    suppressed_ids: set[str] = set(graph["kept_ids"])
    for item in graph["unresolved"]:
        uid = item.get("id")
        if isinstance(uid, str) and uid:
            suppressed_ids.add(uid)
            if uid.startswith("/"):
                suppressed_ids.add(normalize_path_key(uid))

    filtered_candidates: list[dict[str, Any]] = []
    for cand in candidates:
        cid = str(cand.get("id") or "")
        c_norm = normalize_path_key(cid) if cid.startswith("/") else cid
        if cid in suppressed_ids or c_norm in suppressed_ids:
            continue
        filtered_candidates.append(cand)
    candidates = filtered_candidates

    blocking_probe_failures = [
        name
        for name, info in probes.items()
        if info.get("status") in ("unavailable", "error") and name not in allow_unavailable
    ]

    has_findings = bool(
        graph["adds"]
        or graph["unreported"]
        or graph["unresolved"]
        or graph["malformed_lines"]
        or graph["unaccepted_links"]
        or candidates
    )

    if blocking_probe_failures:
        exit_code = 2
    elif has_findings:
        exit_code = 1
    else:
        exit_code = 0

    report = {
        "clean": exit_code == 0,
        "exit_code": exit_code,
        "read_ledgers": graph["read_ledgers"],
        "open_adds": graph["adds"],
        "open_unreported": graph["unreported"],
        "open_unresolved": graph["unresolved"],
        "malformed_lines": graph["malformed_lines"],
        "unaccepted_links": graph["unaccepted_links"],
        "candidates": candidates,
        "advisory": advisory,
        "probes": probes,
        "blocking_probe_failures": blocking_probe_failures,
    }

    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        print(f"clean={report['clean']} exit={exit_code} open_adds={len(graph['adds'])} candidates={len(candidates)} advisory={len(advisory)}")
        for item in graph["adds"]:
            print(f"  OPEN_ADD [{item.get('kind')}] {item.get('id')} (entry={item.get('entry')})")
        for item in candidates:
            print(
                f"  CANDIDATE [{item.get('kind')}] {item.get('id')} ownership={item.get('ownership')} preexisting={item.get('preexisting_likely')}"
            )
        for item in advisory:
            print(f"  ADVISORY [{item.get('kind')}] {item.get('id')}")
        for name in blocking_probe_failures:
            print(f"  PROBE_FAILED [{name}] {probes[name].get('reason')}")
    return exit_code


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="cleanup-ledger")
    sub = parser.add_subparsers(dest="command", required=True)

    p_init = sub.add_parser("init", help="Create or return the session ledger path")
    p_init.add_argument("--workspace", required=True)
    p_init.add_argument("--session", required=True)
    p_init.add_argument("--task", required=True)
    p_init.add_argument("--ledger-dir", default=DEFAULT_LEDGER_DIR)
    p_init.add_argument("--json", action="store_true")

    p_add = sub.add_parser("add", help="Append an exact add record")
    p_add.add_argument("--ledger", required=True)
    p_add.add_argument("--kind", required=True)
    p_add.add_argument("--id", required=True)
    p_add.add_argument("--session", required=True)
    p_add.add_argument("--delete")
    p_add.add_argument("--project")
    p_add.add_argument("--json", action="store_true")

    p_link = sub.add_parser("link", help="Append a child/parent/takeover link record")
    p_link.add_argument("--ledger", required=True)
    p_link.add_argument("--mode", required=True, choices=sorted(VALID_LINK_MODES))
    p_link.add_argument("--target-ledger", required=True)
    p_link.add_argument("--session", required=True)
    p_link.add_argument("--json", action="store_true")

    p_mark = sub.add_parser("mark", help="Append removed/kept/resolved/unresolved/unreported")
    p_mark.add_argument("--ledger", required=True)
    p_mark.add_argument(
        "--status",
        required=True,
        choices=["removed", "kept", "resolved", "unresolved", "unreported"],
    )
    p_mark.add_argument("--entry")
    p_mark.add_argument("--id", default="")
    p_mark.add_argument("--source")
    p_mark.add_argument("--reason")
    p_mark.add_argument("--evidence")
    p_mark.add_argument("--agent")
    p_mark.add_argument("--paths")
    p_mark.add_argument("--json", action="store_true")

    p_sweep = sub.add_parser("sweep", help="Read ledger graph and sweep unrecorded candidates")
    p_sweep.add_argument("--ledger", required=True)
    p_sweep.add_argument("--workspace")
    p_sweep.add_argument("--camofox-url", default=DEFAULT_CAMOFOX_URL)
    p_sweep.add_argument("--camofox-user", default=DEFAULT_CAMOFOX_USER)
    p_sweep.add_argument("--camofox-session-key")
    p_sweep.add_argument("--allow-unavailable", action="append", default=[])
    p_sweep.add_argument("--json", action="store_true")

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        if args.command == "init":
            return cmd_init(args)
        if args.command == "add":
            return cmd_add(args)
        if args.command == "link":
            return cmd_link(args)
        if args.command == "mark":
            return cmd_mark(args)
        if args.command == "sweep":
            return cmd_sweep(args)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
