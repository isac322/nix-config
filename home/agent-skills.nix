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
    herdr-core = "${inputs.herdr-core}/skills/herdr-core";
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

  installManagedSkills =
    targetDir: registryPath: registryName: trustLegacyRegistry: sources:
    let
      names = builtins.attrNames sources;
      registrySource = pkgs.writeText registryName (lib.concatMapStrings (name: "${name}\n") names);
      sourcesIndex = pkgs.writeText "${registryName}-sources" (
        lib.concatStringsSep "" (lib.mapAttrsToList (name: source: "${name}\t${source}\n") sources)
      );
      syncSkill = name: source: ''
        syncManagedSkill ${lib.escapeShellArg name} ${lib.escapeShellArg "${source}"}
      '';
    in
    ''
      (
        skillsTarget=${lib.escapeShellArg targetDir}
        skillsRegistry=${lib.escapeShellArg registryPath}
        skillsSources=${lib.escapeShellArg "${registryPath}.sources"}
        if [ -L "$skillsTarget" ] || { [ -e "$skillsTarget" ] && [ ! -d "$skillsTarget" ]; }; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/rm -f "$skillsTarget"
        fi
        if [ ! -d "$skillsTarget" ]; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/mkdir -p "$skillsTarget"
        fi
        legacySkillsRegistry="$skillsTarget/.nix-managed-skills"
        cleanupSkillsRegistry=
        if [ -r "$skillsRegistry" ]; then
          cleanupSkillsRegistry="$skillsRegistry"
        fi
        ${lib.optionalString trustLegacyRegistry ''
          if [ -z "$cleanupSkillsRegistry" ] && [ -f "$legacySkillsRegistry" ] && [ ! -L "$legacySkillsRegistry" ]; then
            cleanupSkillsRegistry="$legacySkillsRegistry"
          fi
        ''}
        declare -A desiredSkill=(
          ${lib.concatStringsSep "\n" (map (name: "[${lib.escapeShellArg name}]=1") names)}
        )
        declare -A prevSkillSource=()
        if [ -r "$skillsSources" ]; then
          while IFS=$'\t' read -r sName sPath; do
            if [ -n "$sName" ]; then
              prevSkillSource["$sName"]="$sPath"
            fi
          done < "$skillsSources"
        fi
        if [ -n "$cleanupSkillsRegistry" ]; then
          while IFS= read -r managedName; do
            case "$managedName" in
              ""|.*|*/*) continue ;;
            esac
            if [ -z "''${desiredSkill[$managedName]:-}" ]; then
              $DRY_RUN_CMD ${pkgs.coreutils}/bin/rm -rf "$skillsTarget/$managedName"
            fi
          done < "$cleanupSkillsRegistry"
        fi
        if [ -L "$legacySkillsRegistry" ] || [ -f "$legacySkillsRegistry" ]; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/rm -f "$legacySkillsRegistry"
        fi
        syncManagedSkill() {
          local name="$1"
          local src="$2"
          local target="$skillsTarget/$name"
          if [ -d "$target" ] && [ ! -L "$target" ] && [ -f "$target/SKILL.md" ] && [ "''${prevSkillSource[$name]:-}" = "$src" ]; then
            return 0
          fi
          if [ -L "$target" ] || { [ -e "$target" ] && [ ! -d "$target" ]; }; then
            $DRY_RUN_CMD ${pkgs.coreutils}/bin/rm -rf "$target"
          fi
          if [ ! -d "$target" ]; then
            $DRY_RUN_CMD ${pkgs.coreutils}/bin/mkdir -p "$target"
          fi
          $DRY_RUN_CMD ${lib.getExe pkgs.rsync} --archive --copy-links --delete --checksum \
            --chmod=u+rwX,go+rX,go-w "$src/" "$target/"
        }
        ${lib.concatStringsSep "\n" (lib.mapAttrsToList syncSkill sources)}
        if [ ! -f "$skillsRegistry" ] || ! ${pkgs.diffutils}/bin/cmp -s ${lib.escapeShellArg registrySource} "$skillsRegistry"; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/install -m 0600 ${lib.escapeShellArg registrySource} "$skillsRegistry"
        fi
        if [ ! -f "$skillsSources" ] || ! ${pkgs.diffutils}/bin/cmp -s ${lib.escapeShellArg sourcesIndex} "$skillsSources"; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/install -m 0600 ${lib.escapeShellArg sourcesIndex} "$skillsSources"
        fi
      )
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
    assertion = builtins.pathExists "${source}/SKILL.md";
    message = "Agent skill '${name}' does not contain SKILL.md";
  }) regularSkillSources
  ++
    lib.mapAttrsToList
      (name: source: {
        assertion = builtins.pathExists "${source}/SKILL.md";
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
