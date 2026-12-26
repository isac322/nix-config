#!/usr/bin/env python3
"""Test the launcher with synthetic credentials; retain fixtures in a supplied scratch directory."""
import argparse
import json
import os
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser()
parser.add_argument("--scratch-dir", type=Path, required=True)
args = parser.parse_args()
root = args.scratch_dir.resolve()
root.mkdir(parents=True, exist_ok=True)
source = Path(__file__).with_name("omp-launcher.nix").resolve()
target = root / "target"
target.write_text('#!/bin/sh\nprintf "token=%s\\n" "${HINDSIGHT_API_TOKEN:-unset}"\nprintf "arg=%s\\n" "$@"\n')
target.chmod(0o700)
sops = root / "sops"
sops.write_text('#!/bin/sh\ncase "${QA_SOPS_MODE:-valid}" in valid) printf synthetic-qa-token;; empty) :;; fail) exit 1;; esac\n')
sops.chmod(0o700)


secret_tool = root / "secret-tool"
secret_tool.write_text('''#!/bin/sh
[ "$*" = "lookup service hindsight-api.bhyoo.com account $USER" ] || exit 2
case "${QA_WALLET_MODE:-valid}" in valid) printf synthetic-wallet-token;; empty) :;; missing) exit 1;; esac
''')
secret_tool.chmod(0o700)


def render(darwin, wallet=False):
    expression = f'''import {source} {{
      writeText = name: text: "{root}/" + name;
      writeTextFile = attrs: attrs.text;
      isDarwin = {str(darwin).lower()};
      sops = {json.dumps(str(sops))}; secretTool = {json.dumps(str(secret_tool)) if wallet else "null"};
    }} {json.dumps(str(target))}'''
    result = subprocess.run(["nix", "eval", "--impure", "--raw", "--expr", expression],
                            text=True, capture_output=True, check=True)
    launcher = root / ("darwin-launcher" if darwin else "wallet-launcher" if wallet else "linux-launcher")
    launcher.write_text(result.stdout)
    subprocess.run(["/bin/sh", "-n", str(launcher)], check=True)
    return launcher


def run(launcher, overrides):
    env = {k: v for k, v in os.environ.items()
           if k not in {"PI_SESSION_FILE", "ANTIGRAVITY_AGENT", "OMP_NESTED_MEMORY", "HINDSIGHT_API_TOKEN", "HC_TERMINAL_ID"}}
    env.update(overrides)
    return subprocess.run(["/bin/sh", str(launcher), "--version"], env=env,
                          text=True, capture_output=True)


linux = render(False)
darwin = render(True)
wallet = render(False, wallet=True)
result = run(wallet, {"USER": "qa"})
assert result.returncode == 0 and "token=synthetic-wallet-token" in result.stdout
for mode in ("empty", "missing"):
    result = run(wallet, {"USER": "qa", "QA_WALLET_MODE": mode})
    assert result.returncode == 1 and not result.stdout
    assert "token is missing or inaccessible" in result.stderr
for launcher in (linux, darwin):
    # Outside Herdr, non-nested: token loaded + no-herdr-veil overlay injected
    result = run(launcher, {"HINDSIGHT_API_TOKEN": "explicit-qa-token"})
    assert result.returncode == 0 and "token=explicit-qa-token" in result.stdout
    assert "omp-no-herdr-veil.yml" in result.stdout and "omp-nested-no-memory.yml" not in result.stdout

    # Inside Herdr, non-nested: token loaded + no-herdr-veil overlay omitted
    result = run(launcher, {"HINDSIGHT_API_TOKEN": "explicit-qa-token", "HC_TERMINAL_ID": "t42"})
    assert result.returncode == 0 and "token=explicit-qa-token" in result.stdout
    assert "omp-no-herdr-veil.yml" not in result.stdout and "omp-nested-no-memory.yml" not in result.stdout

    # Outside Herdr, nested: token skipped + both overlays injected
    result = run(launcher, {"PI_SESSION_FILE": "nested", "QA_SOPS_MODE": "fail"})
    assert result.returncode == 0 and "token=unset" in result.stdout
    assert "omp-nested-no-memory.yml" in result.stdout and "omp-no-herdr-veil.yml" in result.stdout

    # Inside Herdr, nested: token skipped + only no-memory overlay injected
    result = run(launcher, {"PI_SESSION_FILE": "nested", "QA_SOPS_MODE": "fail", "HC_TERMINAL_ID": "t42"})
    assert result.returncode == 0 and "token=unset" in result.stdout
    assert "omp-nested-no-memory.yml" in result.stdout and "omp-no-herdr-veil.yml" not in result.stdout
result = run(linux, {})
assert result.returncode == 0 and "token=synthetic-qa-token" in result.stdout
for mode in ("empty", "fail"):
    result = run(linux, {"QA_SOPS_MODE": mode})
    assert result.returncode == 1 and not result.stdout
    assert "token is missing or inaccessible" in result.stderr
result = run(linux, {"PI_SESSION_FILE": "nested", "OMP_NESTED_MEMORY": "1"})
assert result.returncode == 0 and "token=synthetic-qa-token" in result.stdout
assert "omp-nested-no-memory.yml" not in result.stdout and "omp-no-herdr-veil.yml" in result.stdout
print("PASS: env override, SOPS load/failure/empty, nested no-memory, Herdr veil gating, and opt-in; Darwin syntax/env/nested paths.")
