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
    f"#!{sys.executable}\n"
    "import json, os, sys\n"
    "print(json.dumps({\n"
    "    'argv': sys.argv[1:],\n"
    "    'keys': {k: os.environ.get(k) for k in ('ANTHROPIC_BASE_URL', 'ANTHROPIC_AUTH_TOKEN')},\n"
    "}))\n"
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


home_empty = root / "home-empty"
home_empty.mkdir(exist_ok=True)


def run_full(argv, extra_env=None, home=home_empty):
    env = {
        k: v
        for k, v in os.environ.items()
        if k not in {"HC_TERMINAL_ID", "HOME", "ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN"}
    }
    if home is not None:
        env["HOME"] = str(home)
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


def run(argv, extra_env=None):
    return run_full(argv, extra_env)["argv"]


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

# 4. Scrubbed env (hc run / launchd) with ~/.config/agents/env.sh -> credentials
#    loaded for sessions and pass-through subcommands, inside and outside Herdr.
home_envsh = root / "home-envsh"
(home_envsh / ".config" / "agents").mkdir(parents=True, exist_ok=True)
(home_envsh / ".config" / "agents" / "env.sh").write_text(
    'export ANTHROPIC_BASE_URL="https://envsh.example.invalid"\n'
    'export ANTHROPIC_AUTH_TOKEN="synthetic-token"\n'
)
envsh_keys = {
    "ANTHROPIC_BASE_URL": "https://envsh.example.invalid",
    "ANTHROPIC_AUTH_TOKEN": "synthetic-token",
}
for extra in ({}, {"HC_TERMINAL_ID": "t42"}):
    for argv in (["-p", "hi"], ["auth", "status"]):
        got = run_full(argv, extra_env=extra, home=home_envsh)
        assert got["keys"] == envsh_keys, (extra, argv, got)
got = run_full(["hello"], extra_env={"HC_TERMINAL_ID": "t42"}, home=home_envsh)
assert got["argv"] == ["--plugin-dir", str(plugin_dir), "hello"], got

# 5. Caller-provided ANTHROPIC_BASE_URL (even empty) suppresses the env.sh fallback.
for base in ("https://caller.example.invalid", ""):
    got = run_full(["-p", "hi"], extra_env={"ANTHROPIC_BASE_URL": base}, home=home_envsh)
    assert got["keys"] == {"ANTHROPIC_BASE_URL": base, "ANTHROPIC_AUTH_TOKEN": None}, (base, got)

# 6. Missing env.sh or unset HOME -> plain pass-through without credentials.
for home in (home_empty, None):
    got = run_full(["-p", "hi"], home=home)
    assert got == {
        "argv": ["-p", "hi"],
        "keys": {"ANTHROPIC_BASE_URL": None, "ANTHROPIC_AUTH_TOKEN": None},
    }, (home, got)

print("PASS: claude launcher syntax, HC_TERMINAL_ID gating, subcommand pass-through, and env.sh fallback.")
