#!/usr/bin/env python3
"""PreToolUse hook for agy that blocks artifact creation while keeping scratch/ usable."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sys
from urllib.parse import unquote, urlparse

# Subdirectories under <appDataDir>/brain/<conversation-id>/ that agy's
# artifactreview.IsReviewPending ignores (see cortex/artifacts.IsSkippedArtifactURI).
ALLOWED_SUBDIRS = frozenset(
    {
        "scratch",
        ".system_generated",
        "browser_sandbox",
        "computer_sandbox",
        ".git",
        ".jj",
    }
)

APP_DATA_DIRS = ("antigravity-cli", "antigravity", "antigravity-ide")

DENY_REASON = (
    "Artifacts are disabled on this machine to avoid spurious review prompts. "
    "Put reports or plans directly in your reply, or write temporary files under "
    "scratch/ or the workspace instead."
)


def allow() -> int:
    sys.stdout.write('{"decision":"allow"}\n')
    return 0


def deny(reason: str = DENY_REASON) -> int:
    sys.stdout.write(json.dumps({"decision": "deny", "reason": reason}) + "\n")
    return 0


def resolve_target_path(raw_target: str, cwd: object) -> Path | None:
    target = raw_target.strip()
    if not target:
        return None
    if target.startswith("file://"):
        parsed = urlparse(target)
        if parsed.scheme != "file" or (parsed.netloc and parsed.netloc != "localhost"):
            return None
        target = unquote(parsed.path)
        if not target:
            return None
    expanded = os.path.expanduser(target)
    if not os.path.isabs(expanded) and isinstance(cwd, str) and cwd.strip():
        expanded = os.path.join(os.path.expanduser(cwd.strip()), expanded)
    return Path(os.path.realpath(expanded))


def extract_artifact_rel_parts(
    resolved_target: Path, artifact_dir_raw: object
) -> tuple[str, ...] | None:
    if isinstance(artifact_dir_raw, str) and artifact_dir_raw.strip():
        art_dir = Path(os.path.realpath(os.path.expanduser(artifact_dir_raw.strip())))
        try:
            return resolved_target.relative_to(art_dir).parts
        except ValueError:
            pass

    gemini_root = Path(os.path.realpath(os.path.expanduser("~/.gemini")))
    for app_dir in APP_DATA_DIRS:
        brain_root = gemini_root / app_dir / "brain"
        try:
            rel = resolved_target.relative_to(brain_root)
        except ValueError:
            continue
        if rel.parts:
            return rel.parts[1:]
    return None


def main() -> int:
    try:
        raw = sys.stdin.read()
        if not raw.strip():
            return allow()
        payload = json.loads(raw)
    except Exception:
        return allow()

    if not isinstance(payload, dict):
        return allow()

    tool_call = payload.get("toolCall")
    if not isinstance(tool_call, dict):
        return allow()

    args = tool_call.get("args")
    if not isinstance(args, dict):
        return allow()

    if args.get("ArtifactMetadata") or args.get("artifactMetadata"):
        return deny()
    if args.get("IsArtifact") is True or args.get("isArtifact") is True:
        return deny()

    raw_target = None
    for key in ("Path", "TargetFile", "path", "target_file"):
        val = args.get(key)
        if isinstance(val, str) and val.strip():
            raw_target = val
            break

    if raw_target is None:
        return allow()

    resolved_target = resolve_target_path(raw_target, payload.get("cwd"))
    if resolved_target is None:
        return allow()

    rel_parts = extract_artifact_rel_parts(
        resolved_target, payload.get("artifactDirectoryPath")
    )
    if rel_parts is None:
        return allow()

    if rel_parts and any(part in ALLOWED_SUBDIRS for part in rel_parts[:-1]):
        return allow()

    return deny()


if __name__ == "__main__":
    raise SystemExit(main())
