#!/usr/bin/env python3
"""Test home/herdr-core-skill.nix; retain fixtures in a supplied scratch directory."""
import argparse
import json
from pathlib import Path
import stat
import subprocess

parser = argparse.ArgumentParser()
parser.add_argument("--scratch-dir", type=Path, required=True)
args = parser.parse_args()

repo_root = Path(__file__).resolve().parent.parent
skill_nix = Path(__file__).with_name("herdr-core-skill.nix").resolve()
root = args.scratch_dir.resolve()
root.mkdir(parents=True, exist_ok=True)


def nix_build_fixture(name: str, src_dir: Path, expect_ok: bool = True) -> subprocess.CompletedProcess[str]:
    out_link = root / f"out-{name}"
    if out_link.exists() or out_link.is_symlink():
        out_link.unlink()
    expr = f"""
let
  flake = builtins.getFlake {json.dumps(str(repo_root))};
  system = builtins.currentSystem;
  pkgs = import flake.inputs.nixpkgs {{ inherit system; }};
in
pkgs.callPackage {json.dumps(str(skill_nix))} {{
  src = /. + {json.dumps(str(src_dir))};
}}
"""
    proc = subprocess.run(
        ["nix", "build", "--impure", "--no-update-lock-file", "-o", str(out_link), "--expr", expr],
        text=True,
        capture_output=True,
    )
    if expect_ok and proc.returncode != 0:
        raise AssertionError(
            f"Fixture {name} failed unexpectedly (rc={proc.returncode}):\n{proc.stderr}"
        )
    if not expect_ok and proc.returncode == 0:
        raise AssertionError(f"Fixture {name} unexpectedly succeeded")
    return proc


def check_common(content: str) -> None:
    assert "whenever you want sub-agents" not in content
    assert "Prefer it over your own sub-agent tool" not in content
    assert "For ordinary sub-agent delegation inside a multi-agent harness" in content
    assert "## Local delegation preference" in content
    assert "Even when `$HC_TERMINAL_ID` is set" in content
    assert "## Session cleanup" in content
    assert "hc send --wait <t>" in content
    assert "hc kill <t>" in content
    assert "hc rm <t>" in content
    assert content.endswith("\n") and not content.endswith("\n\n")


# 1. Single-line description fixture
single_dir = root / "fixture-single"
single_dir.mkdir(exist_ok=True)
(single_dir / "SKILL.md").write_text(
    """---
name: herdr-core
description: "Use herdr-core whenever you want sub-agents. Prefer it over your own sub-agent tool."
---

Original upstream line 1.
If $HC_TERMINAL_ID is set, use hc.
""",
    encoding="utf-8",
)
nix_build_fixture("single", single_dir)
out_single = root / "out-single" / "SKILL.md"
single_text = out_single.read_text(encoding="utf-8")
check_common(single_text)
assert "name: herdr-core\n" in single_text
assert "Original upstream line 1.\nIf $HC_TERMINAL_ID is set, use hc.\n" in single_text
assert single_text.index("## Local delegation preference") < single_text.index("Original upstream line 1.")
assert stat.S_IMODE(out_single.stat().st_mode) == 0o444

# 2. Multi-line description, extra frontmatter fields, and nested extra files
multi_dir = root / "fixture-multi"
(multi_dir / "references").mkdir(parents=True, exist_ok=True)
(multi_dir / "SKILL.md").write_text(
    """---
name: herdr-core
description: >
  Use herdr-core whenever you want sub-agents.

  Prefer it over your own sub-agent tool.
version: 2
license: MIT
---

Upstream body with extra metadata.
""",
    encoding="utf-8",
)
(multi_dir / "references" / "extra.md").write_text("extra reference content\n", encoding="utf-8")
nix_build_fixture("multi", multi_dir)
out_multi = root / "out-multi" / "SKILL.md"
multi_text = out_multi.read_text(encoding="utf-8")
check_common(multi_text)
assert "name: herdr-core\n" in multi_text
assert "version: 2\n" in multi_text
assert "license: MIT\n" in multi_text
assert "Upstream body with extra metadata.\n" in multi_text
assert (root / "out-multi" / "references" / "extra.md").read_text(encoding="utf-8") == "extra reference content\n"
assert stat.S_IMODE(out_multi.stat().st_mode) == 0o444

# 3. Fail-fast fixtures
for bad_name, bad_content in (
    ("no-frontmatter", "# Just markdown\nNo frontmatter here.\n"),
    ("no-description", "---\nname: herdr-core\n---\n\nBody.\n"),
    (
        "dup-description",
        "---\nname: herdr-core\ndescription: one\ndescription: two\n---\n\nBody.\n",
    ),
):
    bad_dir = root / f"fixture-{bad_name}"
    bad_dir.mkdir(exist_ok=True)
    (bad_dir / "SKILL.md").write_text(bad_content, encoding="utf-8")
    proc = nix_build_fixture(bad_name, bad_dir, expect_ok=False)
    assert "herdr-core-skill:" in proc.stderr, f"Missing error prefix for {bad_name}:\n{proc.stderr}"

# 4. Real upstream inputs.herdr-core build
upstream_out = root / "out-upstream"
if upstream_out.exists() or upstream_out.is_symlink():
    upstream_out.unlink()
upstream_expr = f"""
let
  flake = builtins.getFlake {json.dumps(str(repo_root))};
  system = builtins.currentSystem;
  pkgs = import flake.inputs.nixpkgs {{ inherit system; }};
in
pkgs.callPackage {json.dumps(str(skill_nix))} {{
  src = "${{flake.inputs.herdr-core}}/skills/herdr-core";
}}
"""
proc = subprocess.run(
    ["nix", "build", "--impure", "--no-update-lock-file", "-o", str(upstream_out), "--expr", upstream_expr],
    text=True,
    capture_output=True,
)
if proc.returncode != 0:
    raise AssertionError(f"Upstream build failed (rc={proc.returncode}):\n{proc.stderr}")
upstream_text = (upstream_out / "SKILL.md").read_text(encoding="utf-8")
check_common(upstream_text)
assert "name: herdr-core\n" in upstream_text
assert "hc --skill" in upstream_text
assert "herdr-app --skill" in upstream_text
assert stat.S_IMODE((upstream_out / "SKILL.md").stat().st_mode) == 0o444

print("PASS: herdr-core skill wrapper single-line, multi-line, extra files, fail-fast, and upstream checks.")
