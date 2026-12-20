# Reviewed skills and generated on-demand policy skills are copied into each
# harness's native personal skill tree. Per-target registries remove stale
# Nix-owned names without touching mutable user skills.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:

let
  homeDir = config.home.homeDirectory;
  sharedSkillsDir = "${homeDir}/.agents/skills";
  claudeSkillsDir = "${homeDir}/.claude/skills";
  managedStateDir = "${config.xdg.stateHome}/nix-managed-agent";
  segments = import ./agent-instruction-segments.nix;
  segmentList = lib.mapAttrsToList (name: value: value // { inherit name; }) segments;

  localSkillsDir = ./skills;
  localSkillSources = lib.mapAttrs (name: _: localSkillsDir + "/${name}") (
    lib.filterAttrs (_: type: type == "directory") (builtins.readDir localSkillsDir)
  );
  externalSkillSources = {
    comment-writer = "${inputs.gentle-ai}/skills/comment-writer";
    herdr-core = pkgs.callPackage ./herdr-core-skill.nix {
      src = "${inputs.herdr-core}/skills/herdr-core";
    };
    humanizer = inputs.humanizer;
    i-have-adhd = "${inputs.i-have-adhd}/skills/i-have-adhd";
    remotion-best-practices = "${inputs.remotion-skills}/skills/remotion-best-practices";
    writing-clearly-and-concisely = "${inputs.agent-toolkit}/skills/writing-clearly-and-concisely";
  };
  regularSkillSources = externalSkillSources // localSkillSources;

  # Impeccable generates harness-specific builds of one skill. The .agents
  # build is upstream's target for ~/.agents/skills; the .claude build uses
  # Claude Code's slash-command and question-tool wording.
  # Shared harness skills live under ~/.agents/skills for OMP and Codex.
  # `herdr-veil` stays in sharedHarnessSkillSources only: Claude Code receives
  # it exclusively via `--plugin-dir` inside Herdr sessions (home/claude-launcher.nix).
  sharedHarnessSkillSources = {
    herdr-veil = "${pkgs.herdr-veil}/share/herdr-veil/agents";
    impeccable = "${inputs.impeccable}/.agents/skills/impeccable";
  };
  claudeHarnessSkillSources = {
    impeccable = "${inputs.impeccable}/.claude/skills/impeccable";
  };
  sharedRegularSkillSources = regularSkillSources // sharedHarnessSkillSources;
  claudeRegularSkillSources = regularSkillSources // claudeHarnessSkillSources;

  policySkillSource =
    segment:
    pkgs.writeTextDir "SKILL.md" ''
      ---
      name: ${segment.name}
      description: ${builtins.toJSON segment.description}
      ---

      ${lib.removeSuffix "\n" (builtins.readFile segment.source)}
    '';
  policySkillSourcesFor =
    harness:
    builtins.listToAttrs (
      map
        (segment: {
          name = segment.name;
          value = policySkillSource segment;
        })
        (
          lib.filter (segment: segment.class == "onDemand" && lib.elem harness segment.harnesses) segmentList
        )
    );
  sharedPolicySkillSources = policySkillSourcesFor "codex";
  claudePolicySkillSources = policySkillSourcesFor "claude";
  sharedSkillSources = sharedRegularSkillSources // sharedPolicySkillSources;
  claudeSkillSources = claudeRegularSkillSources // claudePolicySkillSources;

  regularSkillNameCollisions = lib.intersectLists (builtins.attrNames externalSkillSources) (
    builtins.attrNames localSkillSources
  );
  harnessSkillNameCollisions = lib.intersectLists (
    builtins.attrNames sharedHarnessSkillSources ++ builtins.attrNames claudeHarnessSkillSources
  ) (builtins.attrNames regularSkillSources);
  sharedPolicyNameCollisions = lib.intersectLists (builtins.attrNames sharedRegularSkillSources) (
    builtins.attrNames sharedPolicySkillSources
  );
  claudePolicyNameCollisions = lib.intersectLists (builtins.attrNames claudeRegularSkillSources) (
    builtins.attrNames claudePolicySkillSources
  );

  hasDrvOutput =
    source:
    lib.any (entry: entry ? outputs && entry.outputs != [ ]) (
      builtins.attrValues (builtins.getContext "${source}")
    );

  syncManagedSkillsScript = pkgs.writeScript "sync-managed-skills.py" ''
    #!${pkgs.python3}/bin/python3
    from concurrent.futures import ThreadPoolExecutor
    import json
    import os
    import shutil
    import stat
    import subprocess
    import sys


    def remove_path(path, dry_run):
        if dry_run:
            print(f"rm -rf {path}")
            return
        if os.path.islink(path) or not os.path.isdir(path):
            os.unlink(path)
        else:
            shutil.rmtree(path)


    def tree_matches(src_root, dst_root):
        if not os.path.isfile(os.path.join(src_root, "SKILL.md")):
            raise FileNotFoundError(f"Agent skill source is missing SKILL.md: {src_root}")
        if os.path.islink(dst_root) or not os.path.isdir(dst_root):
            return False
        if stat.S_IMODE(os.lstat(dst_root).st_mode) != 0o755:
            return False

        for cur, dirs, files in os.walk(src_root, followlinks=True):
            rel = os.path.relpath(cur, src_root)
            dcur = dst_root if rel == "." else os.path.join(dst_root, rel)
            if os.path.islink(dcur) or not os.path.isdir(dcur):
                return False
            if set(os.listdir(dcur)) != (set(dirs) | set(files)):
                return False
            for d in dirs:
                dp = os.path.join(dcur, d)
                if os.path.islink(dp) or not os.path.isdir(dp):
                    return False
                if stat.S_IMODE(os.lstat(dp).st_mode) != 0o755:
                    return False
            for fn in files:
                sp = os.path.join(cur, fn)
                dp = os.path.join(dcur, fn)
                if os.path.islink(dp) or not os.path.isfile(dp):
                    return False
                sst = os.stat(sp)
                dst = os.lstat(dp)
                expected_mode = 0o755 if (sst.st_mode & 0o111) else 0o644
                if stat.S_IMODE(dst.st_mode) != expected_mode or sst.st_size != dst.st_size:
                    return False
                with open(sp, "rb") as f1, open(dp, "rb") as f2:
                    if f1.read() != f2.read():
                        return False
        return True


    def sync_skill(item):
        name, src, target_dir, rsync_bin, dry_run = item
        dst = os.path.join(target_dir, name)
        if tree_matches(src, dst):
            return None
        if dry_run:
            print(f"{rsync_bin} --archive --copy-links --delete --checksum --chmod=u+rwX,go+rX,go-w {src}/ {dst}/")
            return name
        if os.path.islink(dst) or (os.path.lexists(dst) and not os.path.isdir(dst)):
            remove_path(dst, False)
        os.makedirs(dst, exist_ok=True)
        subprocess.run(
            [
                rsync_bin,
                "--archive",
                "--copy-links",
                "--delete",
                "--checksum",
                "--chmod=u+rwX,go+rX,go-w",
                f"{src}/",
                f"{dst}/",
            ],
            check=True,
        )
        return name


    def main():
        if len(sys.argv) != 8:
            print("usage: sync-managed-skills.py <target_dir> <registry_path> <registry_source> <trust_legacy> <spec.json> <rsync_bin> <dry_run>", file=sys.stderr)
            return 2

        target_dir, registry_path, registry_source, trust_legacy_arg, spec_path, rsync_bin, dry_run_arg = sys.argv[1:]
        trust_legacy = trust_legacy_arg == "1"
        dry_run = dry_run_arg != ""

        with open(spec_path, "r", encoding="utf-8") as f:
            desired = json.load(f)

        if os.path.islink(target_dir) or (os.path.lexists(target_dir) and not os.path.isdir(target_dir)):
            remove_path(target_dir, dry_run)
        if not os.path.isdir(target_dir):
            if dry_run:
                print(f"mkdir -p {target_dir}")
            else:
                os.makedirs(target_dir, exist_ok=True)

        legacy_registry = os.path.join(target_dir, ".nix-managed-skills")
        cleanup_registry = None
        if os.access(registry_path, os.R_OK):
            cleanup_registry = registry_path
        elif trust_legacy and os.path.isfile(legacy_registry) and not os.path.islink(legacy_registry):
            cleanup_registry = legacy_registry

        if cleanup_registry is not None:
            with open(cleanup_registry, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    managed = line.rstrip("\r\n")
                    if not managed or managed.startswith(".") or "/" in managed:
                        continue
                    if managed not in desired:
                        stale = os.path.join(target_dir, managed)
                        if os.path.lexists(stale):
                            remove_path(stale, dry_run)

        if os.path.islink(legacy_registry) or os.path.isfile(legacy_registry):
            if dry_run:
                print(f"rm -f {legacy_registry}")
            else:
                os.unlink(legacy_registry)

        tasks = [(name, src, target_dir, rsync_bin, dry_run) for name, src in desired.items()]
        with ThreadPoolExecutor(max_workers=8) as pool:
            for _ in pool.map(sync_skill, tasks):
                pass

        with open(registry_source, "rb") as f:
            expected_reg = f.read()
        reg_matches = False
        if os.path.isfile(registry_path) and not os.path.islink(registry_path):
            with open(registry_path, "rb") as f:
                reg_matches = f.read() == expected_reg
        if not reg_matches:
            if dry_run:
                print(f"install -m 0600 {registry_source} {registry_path}")
            else:
                tmp = f"{registry_path}.tmp.{os.getpid()}"
                fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(fd, "wb") as f:
                    f.write(expected_reg)
                os.chmod(tmp, 0o600)
                os.replace(tmp, registry_path)

        stale_sources = f"{registry_path}.sources"
        if os.path.lexists(stale_sources):
            if dry_run:
                print(f"rm -f {stale_sources}")
            else:
                os.unlink(stale_sources)
        return 0


    if __name__ == "__main__":
        sys.exit(main())
  '';

  installManagedSkills =
    targetDir: registryPath: registryName: trustLegacyRegistry: sources:
    let
      names = builtins.attrNames sources;
      registrySource = pkgs.writeText registryName (lib.concatMapStrings (name: "${name}\n") names);
      specFile = pkgs.writeText "${registryName}-spec.json" (
        builtins.toJSON (lib.mapAttrs (_: source: "${source}") sources)
      );
    in
    ''
      ${syncManagedSkillsScript} \
        ${lib.escapeShellArg targetDir} \
        ${lib.escapeShellArg registryPath} \
        ${lib.escapeShellArg registrySource} \
        ${if trustLegacyRegistry then "1" else "0"} \
        ${lib.escapeShellArg specFile} \
        ${lib.escapeShellArg (lib.getExe pkgs.rsync)} \
        "''${DRY_RUN_CMD:-}"
    '';
in
{
  assertions = [
    {
      assertion = regularSkillNameCollisions == [ ];
      message = "Repository-owned agent skills collide with pinned external skills: ${lib.concatStringsSep ", " regularSkillNameCollisions}";
    }
    {
      assertion = harnessSkillNameCollisions == [ ];
      message = "Harness-specific agent skills collide with regular global skills: ${lib.concatStringsSep ", " harnessSkillNameCollisions}";
    }
    {
      assertion = sharedPolicyNameCollisions == [ ];
      message = "Generated Codex policy skills collide with regular global skills: ${lib.concatStringsSep ", " sharedPolicyNameCollisions}";
    }
    {
      assertion = claudePolicyNameCollisions == [ ];
      message = "Generated Claude policy skills collide with regular global skills: ${lib.concatStringsSep ", " claudePolicyNameCollisions}";
    }
  ]
  ++ lib.mapAttrsToList (name: source: {
    assertion = hasDrvOutput source || builtins.pathExists "${source}/SKILL.md";
    message = "Agent skill '${name}' does not contain SKILL.md";
  }) regularSkillSources
  ++
    lib.mapAttrsToList
      (name: source: {
        assertion = hasDrvOutput source || builtins.pathExists "${source}/SKILL.md";
        message = "Harness-specific agent skill '${name}' at ${source} does not contain SKILL.md";
      })
      (
        lib.mapAttrs' (name: lib.nameValuePair "shared/${name}") sharedHarnessSkillSources
        // lib.mapAttrs' (name: lib.nameValuePair "claude/${name}") claudeHarnessSkillSources
      );

  # agy reads the live shared tree, as OMP does. Its on-demand policies already
  # arrive as plugin rules (home/agent-instructions.nix), so their generated
  # skill copies are skipped.
  home.file.".gemini/config/skills.json" = {
    force = true;
    text = builtins.toJSON {
      entries = [
        {
          path = sharedSkillsDir;
          exclude = builtins.attrNames sharedPolicySkillSources;
        }
      ];
    };
  };

  home.activation.installNixManagedAgentSkills = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    managedStateDir=${lib.escapeShellArg managedStateDir}
    if [ ! -d "$managedStateDir" ]; then
      $DRY_RUN_CMD ${pkgs.coreutils}/bin/install -d -m 0700 "$managedStateDir"
    fi
    ${installManagedSkills sharedSkillsDir "${managedStateDir}/shared-skills"
      "nix-managed-shared-skills"
      false
      sharedSkillSources
    }
    ${installManagedSkills claudeSkillsDir "${managedStateDir}/claude-skills"
      "nix-managed-claude-skills"
      true
      claudeSkillSources
    }
  '';
}
