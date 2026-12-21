# Keep private Runbear PAM tooling (`pam-req` CLI and `pam-access` skill) updated on
# switch using the host's authenticated `gh` session, without putting internal
# release digests or binaries into this public repository or Cachix.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  homeDir = config.home.homeDirectory;
  assetBySystem = {
    "aarch64-darwin" = "pam-req_darwin_arm64";
    "x86_64-darwin" = "pam-req_darwin_amd64";
    "aarch64-linux" = "pam-req_linux_arm64";
    "x86_64-linux" = "pam-req_linux_amd64";
  };
  pamReqAsset =
    assetBySystem.${pkgs.stdenv.hostPlatform.system}
      or (throw "runbear-pam: unsupported hostPlatform ${pkgs.stdenv.hostPlatform.system}");

  ghBin = lib.getExe pkgs.gh;
  keychainUnlockedBin =
    if pkgs.stdenv.hostPlatform.isDarwin then lib.getExe pkgs.keychain-unlocked else "";

  syncRunbearPamScript = pkgs.writeScript "sync-runbear-pam.py" ''
    #!${pkgs.python3}/bin/python3
    import hashlib
    import json
    import os
    import re
    import subprocess
    import sys
    import tempfile

    GH_BIN = ${builtins.toJSON ghBin}
    KEYCHAIN_UNLOCKED_BIN = ${builtins.toJSON keychainUnlockedBin}
    IS_DARWIN = ${if pkgs.stdenv.hostPlatform.isDarwin then "True" else "False"}
    ASSET_NAME = ${builtins.toJSON pamReqAsset}
    PAM_CLI_REPO = "runbear-io/pam-cli"
    SKILL_API_PATH = "repos/runbear-io/internal-skills/contents/plugins/dev-toolkit/skills/pam-access/SKILL.md?ref=main"
    SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")


    def sha256_file(path):
        h = hashlib.sha256()
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(65536), b""):
                h.update(chunk)
        return h.hexdigest().lower()


    def sha256_bytes(data):
        return hashlib.sha256(data).hexdigest().lower()


    def run_gh(args, timeout=20):
        return subprocess.run(
            [GH_BIN] + args,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=timeout,
        )


    def check_preconditions(home_dir):
        if IS_DARWIN and KEYCHAIN_UNLOCKED_BIN and not (
            os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
        ):
            login_kc = os.path.join(home_dir, "Library", "Keychains", "login.keychain-db")
            if os.path.exists(login_kc):
                res = subprocess.run(
                    [KEYCHAIN_UNLOCKED_BIN, login_kc],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    timeout=10,
                )
                if res.returncode != 0:
                    return False

        try:
            auth = run_gh(["auth", "status"], timeout=15)
        except (OSError, subprocess.TimeoutExpired):
            return False
        return auth.returncode == 0


    def resolve_expected_sha256(tag, assets):
        for asset in assets:
            if asset.get("name") == ASSET_NAME:
                digest = asset.get("digest") or ""
                if digest.startswith("sha256:"):
                    cand = digest[7:].strip()
                    if SHA256_RE.fullmatch(cand):
                        return cand.lower()

        has_checksums = any(a.get("name") == "checksums.txt" for a in assets)
        if not has_checksums:
            return None

        with tempfile.TemporaryDirectory() as tmp:
            res = run_gh(
                ["release", "download", tag, "--repo", PAM_CLI_REPO, "--pattern", "checksums.txt", "--dir", tmp],
                timeout=30,
            )
            if res.returncode != 0:
                return None
            chk_path = os.path.join(tmp, "checksums.txt")
            if not os.path.isfile(chk_path):
                return None
            with open(chk_path, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    parts = line.strip().split(None, 1)
                    if len(parts) != 2:
                        continue
                    digest, fname = parts[0], parts[1].lstrip("*")
                    if fname == ASSET_NAME and SHA256_RE.fullmatch(digest):
                        return digest.lower()
        return None


    def atomic_write(dst, data, mode):
        parent = os.path.dirname(dst)
        os.makedirs(parent, exist_ok=True)
        if os.path.islink(dst):
            os.unlink(dst)
        fd, tmp = tempfile.mkstemp(prefix=f".{os.path.basename(dst)}.", dir=parent)
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(data)
            os.chmod(tmp, mode)
            os.replace(tmp, dst)
        except Exception:
            if os.path.lexists(tmp):
                os.unlink(tmp)
            raise


    def sync_pam_req(home_dir, dry_run):
        try:
            rel_proc = run_gh(["api", f"repos/{PAM_CLI_REPO}/releases/latest"], timeout=20)
        except (OSError, subprocess.TimeoutExpired):
            return
        if rel_proc.returncode != 0:
            return

        try:
            release = json.loads(rel_proc.stdout.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return

        tag = release.get("tag_name") or ""
        assets = release.get("assets") or []
        if not tag or not any(a.get("name") == ASSET_NAME for a in assets):
            return

        expected = resolve_expected_sha256(tag, assets)
        if not expected:
            print(
                f"runbear-pam: skipping pam-req ({tag}) because SHA-256 digest is missing",
                file=sys.stderr,
            )
            return

        dst = os.path.join(home_dir, ".local", "bin", "pam-req")
        if os.path.isfile(dst) and not os.path.islink(dst):
            try:
                if sha256_file(dst) == expected:
                    if not dry_run and (os.stat(dst).st_mode & 0o777) != 0o755:
                        os.chmod(dst, 0o755)
                    return
            except OSError:
                pass

        if dry_run:
            print(f"[dry-run] install pam-req {tag} ({ASSET_NAME}) -> {dst}")
            return

        with tempfile.TemporaryDirectory() as tmp:
            dl = run_gh(
                ["release", "download", tag, "--repo", PAM_CLI_REPO, "--pattern", ASSET_NAME, "--dir", tmp],
                timeout=60,
            )
            if dl.returncode != 0:
                return
            src = os.path.join(tmp, ASSET_NAME)
            if not os.path.isfile(src):
                return
            with open(src, "rb") as f:
                payload = f.read()
            actual = sha256_bytes(payload)
            if actual != expected:
                print(
                    f"runbear-pam: SHA-256 mismatch for {ASSET_NAME} ({tag}): got {actual}, want {expected}",
                    file=sys.stderr,
                )
                return
            atomic_write(dst, payload, 0o755)


    def render_nix_skill(raw_bytes):
        try:
            text = raw_bytes.decode("utf-8").replace("\r\n", "\n")
        except UnicodeDecodeError:
            return None

        text, n1 = re.subn(
            r"\nIf this skill isn't loaded yet, install or update the plugin first:\n.*?\n(?=## 1\. Check prerequisites\n)",
            "\n",
            text,
            count=1,
            flags=re.DOTALL,
        )
        text, n2 = re.subn(
            r"- For T3/T4/T5, install \[GitHub CLI\][^\n]*\n(?:  [^\n]*\n)*",
            "",
            text,
            count=1,
        )
        text, n3 = re.subn(
            r"### Install or update pam-req \(T3/T4/T5\)\n.*?(?=\n## 2\. Discover and create a grant\b)",
            "### `pam-req` binary (Nix-managed)\n\n"
            "`\"$HOME/.local/bin/pam-req\"` and this skill are installed and updated exclusively by Nix "
            "(`darwin-rebuild switch` / `nixos-rebuild switch`). Never install, download, or update "
            "`pam-req` or plugins at runtime; if `\"$HOME/.local/bin/pam-req\"` is missing, stop and "
            "ask the user to run a Nix switch.\n",
            text,
            count=1,
            flags=re.DOTALL,
        )
        text, n4 = re.subn(
            r"- \*\*HTTP 426 / upgrade required:\*\*[^\n]*\n(?:  [^\n]*\n)*",
            "- **HTTP 426 / upgrade required:** stop and ask the user to run a Nix switch "
            "(`darwin-rebuild switch` / `nixos-rebuild switch`) so Nix updates "
            "`\"$HOME/.local/bin/pam-req\"`. Never download or install `pam-req` dynamically, and "
            "never try an older approval endpoint as a workaround.\n",
            text,
            count=1,
        )

        if (n1, n2, n3, n4) != (1, 1, 1, 1):
            print(
                f"runbear-pam: unexpected pam-access SKILL.md structure (counts={(n1, n2, n3, n4)}); skipping local skill sync",
                file=sys.stderr,
            )
            return None

        forbidden = (
            "gh release download",
            "/plugin install",
            "codex plugin",
            "Install or update pam-req",
            "repeat the install procedure",
            "gh api",
        )
        for marker in forbidden:
            if marker in text:
                print(
                    f"runbear-pam: rendered SKILL.md still contains forbidden marker {marker!r}; skipping",
                    file=sys.stderr,
                )
                return None

        text = text.replace(
            "## 4. Run the authorized operation and withdraw immediately",
            "## 4. Run the authorized operation and withdraw when it ends\n\n"
            "Before treating a failed step as the end of the operation, follow the PAM grant "
            "lifecycle in the credential and production safety guard.",
            1,
        )
        return text.encode("utf-8")


    def sync_pam_access_skill(home_dir, dry_run):
        try:
            proc = run_gh(
                ["api", "-H", "Accept: application/vnd.github.raw", SKILL_API_PATH],
                timeout=20,
            )
        except (OSError, subprocess.TimeoutExpired):
            return
        if proc.returncode != 0 or not proc.stdout:
            return

        if not re.match(rb"^---\r?\n.*?^name:\s*pam-access\b", proc.stdout, re.MULTILINE | re.DOTALL):
            return

        content = render_nix_skill(proc.stdout)
        if content is None:
            return

        targets = [
            os.path.join(home_dir, ".agents", "skills", "pam-access", "SKILL.md"),
            os.path.join(home_dir, ".claude", "skills", "pam-access", "SKILL.md"),
        ]

        for dst in targets:
            matches = False
            if os.path.isfile(dst) and not os.path.islink(dst):
                try:
                    with open(dst, "rb") as f:
                        matches = f.read() == content
                except OSError:
                    matches = False
            if matches:
                continue
            if dry_run:
                print(f"[dry-run] sync pam-access SKILL.md -> {dst}")
                continue
            atomic_write(dst, content, 0o644)


    def main():
        if len(sys.argv) != 3:
            print("usage: sync-runbear-pam.py <home_dir> <dry_run>", file=sys.stderr)
            return 2
        home_dir, dry_run_arg = sys.argv[1], sys.argv[2]
        dry_run = dry_run_arg != ""

        if not check_preconditions(home_dir):
            return 0

        sync_pam_req(home_dir, dry_run)
        sync_pam_access_skill(home_dir, dry_run)
        return 0


    if __name__ == "__main__":
        sys.exit(main())
  '';
in
{
  home.activation.syncRunbearPam = lib.hm.dag.entryAfter [ "installNixManagedAgentSkills" ] ''
    ${syncRunbearPamScript} ${lib.escapeShellArg homeDir} "''${DRY_RUN_CMD:-}"
  '';
}
