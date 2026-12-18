#!/usr/bin/env python3
"""Test home/claude-launcher.nix; retain fixtures in a supplied scratch directory."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

parser = argparse.ArgumentParser()
parser.add_argument("--scratch-dir", type=Path, required=True)
args = parser.parse_args()

root = args.scratch_dir.resolve()
root.mkdir(parents=True, exist_ok=True)
source = Path(__file__).with_name("claude-launcher.nix").resolve()

target = root / "target"
target.write_text(
    f"#!{sys.executable}\nimport json, sys\nprint(json.dumps(sys.argv[1:]))\n"
)
target.chmod(0o700)
plugin_dir = root / "herdr-veil-plugin"
plugin_dir.mkdir(exist_ok=True)

expression = f'''import {source} {{
  writeTextFile = attrs: attrs.text;
}} {{
  target = {json.dumps(str(target))};
  herdrVeilPluginDir = {json.dumps(str(plugin_dir))};
}}'''
rendered = subprocess.run(
    ["nix", "eval", "--impure", "--raw", "--expr", expression],
    text=True,
    capture_output=True,
    check=True,
)
launcher = root / "claude"
launcher.write_text(rendered.stdout)
launcher.chmod(0o755)
subprocess.run(["/bin/sh", "-n", str(launcher)], check=True)


def run(argv, extra_env=None):
    env = {k: v for k, v in os.environ.items() if k != "HC_TERMINAL_ID"}
    if extra_env:
        env.update(extra_env)
    res = subprocess.run(
        ["/bin/sh", str(launcher), *argv],
        env=env,
        text=True,
        capture_output=True,
        check=True,
    )
    return json.loads(res.stdout)


# 1. Outside Herdr (HC_TERMINAL_ID unset or empty) -> always pass through
for extra in ({}, {"HC_TERMINAL_ID": ""}):
    for argv in ([], ["-p", "hi"], ["--resume", "abc"], ["mcp", "list"], ["--help"]):
        assert run(argv, extra_env=extra) == argv, (extra, argv)

# 2. Inside Herdr -> inject --plugin-dir for session invocations and `mcp list`
for argv in (
    [],
    ["hello world"],
    ["-p", "hi"],
    ["--resume", "abc"],
    ["mcp", "list"],
    ["--", "-h"],
):
    got = run(argv, extra_env={"HC_TERMINAL_ID": "t42"})
    assert got == ["--plugin-dir", str(plugin_dir), *argv], (argv, got)

# 3. Inside Herdr -> pass through non-session flags and subcommands without --plugin-dir
for argv in (
    ["-h"],
    ["--help"],
    ["-v"],
    ["-V"],
    ["--version"],
    ["auth", "status"],
    ["doctor"],
    ["plugin", "list"],
    ["plugins", "list"],
    ["mcp"],
    ["mcp", "add", "foo", "bar"],
    ["mcp", "--help"],
    ["update"],
):
    got = run(argv, extra_env={"HC_TERMINAL_ID": "t42"})
    assert got == argv, (argv, got)

print("PASS: claude launcher syntax, HC_TERMINAL_ID gating, and subcommand pass-through.")
