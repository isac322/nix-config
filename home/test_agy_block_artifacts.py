#!/usr/bin/env python3
"""Regression tests for agy PreToolUse artifact-blocking hook."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent

parser = argparse.ArgumentParser()
parser.add_argument("--bin", type=Path, default=ROOT / "agy" / "block-artifacts.py")
parser.add_argument(
    "--empty-path",
    action="store_true",
    help="Clear PATH when executing the binary (for Nix store build verification).",
)
args = parser.parse_args()


def run_hook(payload: dict | str, *, home: str) -> dict:
    env = {} if args.empty_path else dict(os.environ)
    if args.empty_path:
        env["PATH"] = ""
    env["HOME"] = home
    raw = payload if isinstance(payload, str) else json.dumps(payload)
    res = subprocess.run(
        [str(args.bin)],
        input=raw,
        env=env,
        text=True,
        capture_output=True,
        check=True,
    )
    assert res.stderr == "", f"unexpected stderr: {res.stderr!r}"
    out = json.loads(res.stdout)
    assert isinstance(out, dict), out
    assert set(out.keys()) <= {"decision", "reason"}, f"unexpected keys: {out}"
    return out


def make_payload(
    *,
    tool_name: str = "write_file",
    tool_args: dict | None = None,
    artifact_dir: str = "",
    cwd: str = "/tmp/ws",
) -> dict:
    return {
        "conversationId": "conv-123",
        "workspacePaths": [cwd],
        "artifactDirectoryPath": artifact_dir,
        "cwd": cwd,
        "hookEventName": "PreToolUse",
        "toolCall": {
            "id": "toolu_01",
            "name": tool_name,
            "args": tool_args if tool_args is not None else {},
        },
    }


with tempfile.TemporaryDirectory() as td:
    tmp = Path(td)
    home = tmp / "home"
    ws = tmp / "workspace"
    ws.mkdir(parents=True)

    art_dir = home / ".gemini" / "antigravity-cli" / "brain" / "conv-123"
    (art_dir / "scratch" / "nested").mkdir(parents=True)
    custom_art_dir = tmp / "custom-artifacts"
    custom_art_dir.mkdir(parents=True)
    custom_sibling = tmp / "custom-artifacts-other"
    custom_sibling.mkdir(parents=True)

    # 1. Normal workspace file writes/edits are allowed
    for tool_name, tool_args in (
        ("write_file", {"Path": str(ws / "main.py"), "Content": "print(1)\n"}),
        ("edit_file", {"Path": str(ws / "main.py"), "Target": "1", "Replacement": "2"}),
    ):
        out = run_hook(
            make_payload(
                tool_name=tool_name,
                tool_args=tool_args,
                artifact_dir=str(art_dir),
                cwd=str(ws),
            ),
            home=str(home),
        )
        assert out == {"decision": "allow"}, (tool_name, out)

    # 2. Direct writes/edits inside artifactDirectoryPath are denied (with or without ArtifactMetadata)
    for tool_name, tool_args in (
        ("write_file", {"Path": str(art_dir / "plan.md"), "Content": "# Plan"}),
        (
            "write_file",
            {
                "Path": str(art_dir / "report.md"),
                "Content": "# Report",
                "ArtifactMetadata": {"UserFacing": True, "RequestFeedback": False},
            },
        ),
        (
            "edit_file",
            {"Path": str(art_dir / "plan.md"), "Target": "a", "Replacement": "b"},
        ),
        (
            "write_file",
            {"Path": str(art_dir / "notes" / "summary.md"), "Content": "hi"},
        ),
    ):
        out = run_hook(
            make_payload(
                tool_name=tool_name,
                tool_args=tool_args,
                artifact_dir=str(art_dir),
                cwd=str(ws),
            ),
            home=str(home),
        )
        assert out["decision"] == "deny" and out.get("reason"), (tool_name, tool_args, out)

    # 3. ArtifactMetadata / IsArtifact is always denied even in workspace or scratch/
    for extra in (
        {"ArtifactMetadata": {"Summary": "x", "UserFacing": True, "RequestFeedback": False}},
        {"artifactMetadata": {"userFacing": True}},
        {"IsArtifact": True},
        {"isArtifact": True},
    ):
        out = run_hook(
            make_payload(
                tool_args={"Path": str(art_dir / "scratch" / "ok.md"), **extra},
                artifact_dir=str(art_dir),
                cwd=str(ws),
            ),
            home=str(home),
        )
        assert out["decision"] == "deny", (extra, out)

    # 4. scratch/ and nested scratch/ files without ArtifactMetadata are allowed
    for rel in (
        "scratch/helper.py",
        "scratch/nested/out.json",
        "browser_sandbox/shot.png",
        "computer_sandbox/refs/guide.md",
    ):
        out = run_hook(
            make_payload(
                tool_args={"Path": str(art_dir / rel), "Content": "ok"},
                artifact_dir=str(art_dir),
                cwd=str(ws),
            ),
            home=str(home),
        )
        assert out == {"decision": "allow"}, (rel, out)

    # 5. Path traversal, file:// URI, relative cwd path, and symlink bypasses are all denied
    link_to_art = tmp / "art_symlink"
    link_to_art.symlink_to(art_dir)
    for bypass_args, bypass_cwd in (
        ({"Path": str(art_dir / "scratch" / ".." / "plan.md")}, str(ws)),
        ({"Path": (art_dir / "plan.md").as_uri()}, str(ws)),
        ({"Path": "plan.md"}, str(art_dir)),
        ({"Path": str(link_to_art / "via_link.md")}, str(ws)),
        ({"TargetFile": str(art_dir / "legacy.md")}, str(ws)),
    ):
        out = run_hook(
            make_payload(
                tool_args=bypass_args,
                artifact_dir=str(art_dir),
                cwd=bypass_cwd,
            ),
            home=str(home),
        )
        assert out["decision"] == "deny", (bypass_args, bypass_cwd, out)

    # 6. Sibling directory with matching string prefix must NOT be falsely denied
    out = run_hook(
        make_payload(
            tool_args={"Path": str(custom_sibling / "report.md")},
            artifact_dir=str(custom_art_dir),
            cwd=str(ws),
        ),
        home=str(home),
    )
    assert out == {"decision": "allow"}, out

    # 7. Fallback when artifactDirectoryPath is missing
    for app_name in ("antigravity-cli", "antigravity", "antigravity-ide"):
        fb_dir = home / ".gemini" / app_name / "brain" / "other-conv"
        assert (
            run_hook(
                make_payload(tool_args={"Path": str(fb_dir / "report.md")}, artifact_dir=""),
                home=str(home),
            )["decision"]
            == "deny"
        )
        assert (
            run_hook(
                make_payload(
                    tool_args={"Path": str(fb_dir / "scratch" / "tmp.py")},
                    artifact_dir="",
                ),
                home=str(home),
            )
            == {"decision": "allow"}
        )

    # 8. Malformed / non-object / empty inputs fail open with exit 0 and empty stderr
    for bad in ("", "{broken", "null", "[]", "{}"):
        out = run_hook(bad, home=str(home))
        assert out == {"decision": "allow"}, (bad, out)

print(f"PASS: agy block-artifacts ({args.bin})" + (" [empty PATH]" if args.empty_path else ""))
