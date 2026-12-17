# Canonical instruction segments are classified once, then compiled to each
# harness's strongest supported delivery surface. Harnesses without a native
# surface receive the same body through their session context or skill tree.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  segments = import ./agent-instruction-segments.nix;
  hindsight = import ../lib/hindsight.nix;
  homeDir = config.home.homeDirectory;
  ompAgentDir = "${homeDir}/.omp/agent";
  managedStateDir = "${config.xdg.stateHome}/nix-managed-agent";
  validClasses = [
    "context"
    "persistent"
    "onDemand"
    "critical"
    "personality"
  ];
  validHarnesses = [
    "omp"
    "claude"
    "codex"
    "agy"
  ];
  classRank = {
    context = 10;
    persistent = 20;
    onDemand = 30;
    critical = 40;
    personality = 50;
  };
  segmentList = lib.mapAttrsToList (name: value: value // { inherit name; }) segments;
  sortedSegments = lib.sort (
    left: right:
    let
      leftRank = classRank.${left.class};
      rightRank = classRank.${right.class};
    in
    if leftRank != rightRank then
      leftRank < rightRank
    else if left.order != right.order then
      left.order < right.order
    else
      builtins.lessThan left.name right.name
  ) segmentList;
  selectSegments =
    harness: classes:
    lib.filter (
      segment: lib.elem harness segment.harnesses && lib.elem segment.class classes
    ) sortedSegments;
  compose =
    name: selected:
    pkgs.writeText name (
      lib.concatMapStringsSep "\n\n" (
        segment: lib.removeSuffix "\n" (builtins.readFile segment.source)
      ) selected
      + "\n"
    );
  renderOmpRule =
    segment:
    pkgs.writeText "omp-rule-${segment.name}.md" (
      ''
        ---
        description: ${builtins.toJSON segment.description}
      ''
      + lib.optionalString (segment.class == "critical") "alwaysApply: true\n"
      + ''
        ---

        ${lib.removeSuffix "\n" (builtins.readFile segment.source)}
      ''
    );
  ompRuleSegments = selectSegments "omp" [
    "onDemand"
    "critical"
  ];
  ompRuleSources = builtins.listToAttrs (
    map (segment: {
      name = "${segment.name}.md";
      value = renderOmpRule segment;
    }) ompRuleSegments
  );
  ompRuleNames = builtins.attrNames ompRuleSources;
  ompRulesRegistry = pkgs.writeText "nix-managed-omp-rules" (
    lib.concatMapStrings (name: "${name}\n") ompRuleNames
  );
  preRegistryOmpRulesRegistry = pkgs.writeText "nix-managed-pre-registry-omp-rules" (
    lib.concatMapStrings (name: "${name}\n") [
      "destructive-operations.md"
      "public-api.md"
      "pull-request-creation.md"
      "pull-request-merge.md"
      "pull-request-review-handling.md"
      "verification.md"
    ]
  );

  ompAgentEntries = builtins.readDir ./files/agent-instructions/agents;
  ompAgentNames = builtins.sort builtins.lessThan (
    lib.filter (
      name:
      (ompAgentEntries.${name} == "regular" || ompAgentEntries.${name} == "symlink")
      && lib.hasSuffix ".md" name
    ) (builtins.attrNames ompAgentEntries)
  );
  ompAgentSources = builtins.listToAttrs (
    map (name: {
      inherit name;
      value = pkgs.writeText "omp-agent-${name}" (
        builtins.readFile (./files/agent-instructions/agents + "/${name}")
      );
    }) ompAgentNames
  );
  ompAgentsRegistry = pkgs.writeText "nix-managed-omp-agents" (
    lib.concatMapStrings (name: "${name}\n") ompAgentNames
  );
  preRegistryOmpAgentsRegistry = pkgs.writeText "nix-managed-pre-registry-omp-agents" "browser.md\n";

  claudeRuleSegments = selectSegments "claude" [
    "persistent"
    "critical"
  ];
  claudeRuleFileName =
    segment:
    let
      priority = if segment.class == "persistent" then "10" else "20";
    in
    "${priority}-${toString segment.order}-${segment.name}.md";
  claudeRuleSources = builtins.listToAttrs (
    map (segment: {
      name = claudeRuleFileName segment;
      value = pkgs.writeText "claude-rule-${segment.name}.md" (builtins.readFile segment.source);
    }) claudeRuleSegments
  );
  claudeRuleNames = builtins.attrNames claudeRuleSources;
  claudeRulesRegistry = pkgs.writeText "nix-managed-claude-rules" (
    lib.concatMapStrings (name: "${name}\n") claudeRuleNames
  );

  policySkillNames = map (segment: segment.name) (
    lib.filter (segment: segment.class == "onDemand") sortedSegments
  );
  ompConfigBase = builtins.readFile ./files/omp-agent-config.yml;
  ompConfig = pkgs.writeText "omp-agent-config.yml" (
    lib.removeSuffix "\n" ompConfigBase
    + "\n"
    + ''
      skills:
        ignoredSkills:
    ''
    + lib.concatMapStrings (name: "    - ${builtins.toJSON name}\n") policySkillNames
    + ''
      hindsight:
        apiUrl: ${builtins.toJSON hindsight.apiUrl}
        scoping: ${hindsight.scoping}
        mentalModelMaxTokens: ${toString hindsight.mentalModelMaxTokens}
    ''
  );

  # agy reads plugin rules with a trigger: always_on rules are inlined in every
  # prompt, and model_decision rules show only their description until the
  # model opens the file, as OMP's rule:// on-demand rules do. agy sorts rules
  # by path, so an index prefix keeps the canonical segment order.
  agyRuleBudgetBytes = 24000;
  agyRules = lib.imap0 (
    index: segment:
    let
      trigger =
        if segment.class == "onDemand" then
          "trigger: model_decision\ndescription: ${builtins.toJSON segment.description}\n"
        else
          "trigger: always_on\n";
    in
    {
      inherit (segment) name;
      path = "rules/${lib.fixedWidthNumber 3 index}-${segment.name}.md";
      text = "---\n${trigger}---\n\n${lib.removeSuffix "\n" (builtins.readFile segment.source)}\n";
    }
  ) (selectSegments "agy" validClasses);
  oversizedAgyRules = lib.filter (rule: lib.stringLength rule.text > agyRuleBudgetBytes) agyRules;

  deployedFiles = [
    {
      target = "${ompAgentDir}/AGENTS.md";
      source = compose "omp-AGENTS.md" (selectSegments "omp" [ "context" ]);
    }
    {
      target = "${homeDir}/.claude/CLAUDE.md";
      source = compose "claude-CLAUDE.md" (selectSegments "claude" [ "context" ]);
    }
    {
      target = "${homeDir}/.codex/AGENTS.md";
      source = compose "codex-AGENTS.md" (
        selectSegments "codex" [
          "context"
          "persistent"
          "critical"
        ]
      );
    }
    {
      target = "${ompAgentDir}/PERSONALITY.md";
      source = compose "omp-PERSONALITY.md" (selectSegments "omp" [ "personality" ]);
    }
    {
      target = "${ompAgentDir}/RULES.md";
      source = compose "omp-RULES.md" (selectSegments "omp" [ "persistent" ]);
    }
    {
      target = "${ompAgentDir}/config.yml";
      source = ompConfig;
    }
  ];
  installFile =
    {
      target,
      source,
    }:
    ''
      target=${lib.escapeShellArg target}
      if [ ! -f "$target" ] || [ -L "$target" ] \
        || [ "$(${pkgs.coreutils}/bin/stat -c '%a' "$target" 2>/dev/null || true)" != "644" ] \
        || ! ${pkgs.diffutils}/bin/cmp -s ${lib.escapeShellArg source} "$target"; then
        if [ -L "$target" ] || [ -d "$target" ]; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/rm -rf "$target"
        fi
        if [ ! -d "$(${pkgs.coreutils}/bin/dirname "$target")" ]; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$target")"
        fi
        $DRY_RUN_CMD ${pkgs.coreutils}/bin/install -m 0644 ${lib.escapeShellArg source} "$target"
      fi
    '';
  syncManagedRulesDir =
    {
      targetDir,
      registryPath,
      registrySource,
      registryName,
      ruleSources,
      defaultCleanupRegistry ? null,
    }:
    let
      names = builtins.attrNames ruleSources;
      syncRule = name: source: ''
        syncManagedRule ${lib.escapeShellArg name} ${lib.escapeShellArg "${source}"}
      '';
    in
    ''
      (
        rulesTarget=${lib.escapeShellArg targetDir}
        rulesRegistry=${lib.escapeShellArg registryPath}
        rulesSources=${lib.escapeShellArg "${registryPath}.sources"}
        rulesChanged=0
        if [ -L "$rulesTarget" ] || { [ -e "$rulesTarget" ] && [ ! -d "$rulesTarget" ]; }; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/rm -f "$rulesTarget"
        fi
        if [ ! -d "$rulesTarget" ]; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/mkdir -p "$rulesTarget"
          rulesChanged=1
        fi
        legacyRulesRegistry="$rulesTarget/.nix-managed-rules"
        cleanupRulesRegistry=
        if [ -r "$rulesRegistry" ]; then
          cleanupRulesRegistry="$rulesRegistry"
        elif [ -f "$legacyRulesRegistry" ] && [ ! -L "$legacyRulesRegistry" ]; then
          cleanupRulesRegistry="$legacyRulesRegistry"
        ${lib.optionalString (defaultCleanupRegistry != null) ''
          else
            # Before registry support, rsync --delete owned these known rule names.
            cleanupRulesRegistry=${lib.escapeShellArg defaultCleanupRegistry}
        ''}
        fi
        declare -A desiredRule=(
          ${lib.concatStringsSep "\n" (map (name: "[${lib.escapeShellArg name}]=1") names)}
        )
        if [ -n "$cleanupRulesRegistry" ]; then
          while IFS= read -r managedName; do
            case "$managedName" in
              ""|.*|*/*) continue ;;
            esac
            if [ -z "''${desiredRule[$managedName]:-}" ]; then
              $DRY_RUN_CMD ${pkgs.coreutils}/bin/rm -rf "$rulesTarget/$managedName"
              rulesChanged=1
            fi
          done < "$cleanupRulesRegistry"
        fi
        if [ -L "$legacyRulesRegistry" ] || [ -f "$legacyRulesRegistry" ]; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/rm -f "$legacyRulesRegistry"
        fi
        syncManagedRule() {
          local name="$1"
          local src="$2"
          local target="$rulesTarget/$name"
          if [ -f "$target" ] && [ ! -L "$target" ] \
            && [ "$(${pkgs.coreutils}/bin/stat -c '%a' "$target" 2>/dev/null || true)" = "644" ] \
            && ${pkgs.diffutils}/bin/cmp -s "$src" "$target"; then
            return 0
          fi
          if [ -L "$target" ] || [ -e "$target" ]; then
            $DRY_RUN_CMD ${pkgs.coreutils}/bin/rm -rf "$target"
          fi
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/install -m 0644 "$src" "$target"
          rulesChanged=1
        }
        ${lib.concatStringsSep "\n" (lib.mapAttrsToList syncRule ruleSources)}
        if [ ! -f "$rulesRegistry" ] || ! ${pkgs.diffutils}/bin/cmp -s ${lib.escapeShellArg registrySource} "$rulesRegistry"; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/install -m 0600 ${lib.escapeShellArg registrySource} "$rulesRegistry"
        fi
        if [ -e "$rulesSources" ] || [ -L "$rulesSources" ]; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/rm -f "$rulesSources"
        fi
        if [ "$rulesChanged" -eq 1 ]; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/chmod -R u+rwX,go+rX,go-w "$rulesTarget"
        fi
      )
    '';

  segmentSources = map (segment: toString segment.source) segmentList;
  invalidSegments = lib.filter (
    segment:
    !lib.elem segment.class validClasses
    || segment.harnesses == [ ]
    || !lib.all (harness: lib.elem harness validHarnesses) segment.harnesses
    || !builtins.isInt segment.order
    || segment.order < 100
    || segment.order > 999
    || builtins.match "[a-z0-9][a-z0-9-]*" segment.name == null
    || !builtins.pathExists segment.source
    || lib.hasPrefix "---\n" (builtins.readFile segment.source)
    || (
      lib.elem segment.class [
        "onDemand"
        "critical"
      ]
      && (!(segment ? description) || segment.description == "" || lib.hasInfix "\n" segment.description)
    )
    # Claude Code and Codex have no persona surface; OMP and agy do.
    || (
      segment.class == "personality"
      && !lib.all (
        harness:
        lib.elem harness [
          "omp"
          "agy"
        ]
      ) segment.harnesses
    )
  ) segmentList;
in
{
  assertions = [
    {
      assertion = invalidSegments == [ ];
      message = "Invalid agent instruction segments: ${
        lib.concatStringsSep ", " (map (segment: segment.name) invalidSegments)
      }";
    }
    {
      assertion = builtins.length segmentSources == builtins.length (lib.unique segmentSources);
      message = "Agent instruction segments must not share a canonical body file.";
    }
    {
      assertion = !(lib.hasInfix "\nskills:" ompConfigBase || lib.hasPrefix "skills:" ompConfigBase);
      message = "OMP skill routing is generated by home/agent-instructions.nix; remove the static skills section from omp-agent-config.yml.";
    }
    {
      assertion =
        !(lib.hasInfix "\nhindsight:" ompConfigBase || lib.hasPrefix "hindsight:" ompConfigBase);
      message = "OMP's Hindsight scope is generated from lib/hindsight.nix; remove the static hindsight section from omp-agent-config.yml.";
    }
    {
      assertion = oversizedAgyRules == [ ];
      message = "agy truncates rule files over ${toString agyRuleBudgetBytes} bytes: ${
        lib.concatMapStringsSep ", " (rule: rule.name) oversizedAgyRules
      }";
    }
  ];

  local.agy.pluginFiles = builtins.listToAttrs (
    map (rule: {
      name = rule.path;
      value = pkgs.writeText "agy-rule-${rule.name}.md" rule.text;
    }) agyRules
  );

  home.file.".omp/agent/extensions/background-mode.ts" = {
    source = ./files/omp-background-mode.ts;
    force = true;
  };

  # OMP reads this dotenv itself, so the Vertex settings reach OMP without
  # entering every shell. Vertex serves only the Gemini models the GCP project
  # holds Provisioned Throughput for (`google-vertex/...` in the config above);
  # every other Gemini model stays on the Gemini API. Vertex authenticates through
  # the user's Application Default Credentials (`gcloud auth application-default
  # login`); no service-account key is placed on the machine.
  home.file.".omp/agent/.env" = {
    text = ''
      GOOGLE_CLOUD_PROJECT=runbear
      GOOGLE_VERTEX_LOCATION=global
    '';
    force = true;
  };

  home.activation.installNixManagedAgentInstructions = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    ${lib.concatMapStringsSep "\n" installFile deployedFiles}
    managedStateDir=${lib.escapeShellArg managedStateDir}
    if [ ! -d "$managedStateDir" ]; then
      $DRY_RUN_CMD ${pkgs.coreutils}/bin/install -d -m 0700 "$managedStateDir"
    fi
    ${syncManagedRulesDir {
      targetDir = "${ompAgentDir}/rules";
      registryPath = "${managedStateDir}/omp-rules";
      registrySource = ompRulesRegistry;
      registryName = "nix-managed-omp-rules";
      ruleSources = ompRuleSources;
      defaultCleanupRegistry = preRegistryOmpRulesRegistry;
    }}
    ${syncManagedRulesDir {
      targetDir = "${ompAgentDir}/agents";
      registryPath = "${managedStateDir}/omp-agents";
      registrySource = ompAgentsRegistry;
      registryName = "nix-managed-omp-agents";
      ruleSources = ompAgentSources;
      defaultCleanupRegistry = preRegistryOmpAgentsRegistry;
    }}
    ${syncManagedRulesDir {
      targetDir = "${homeDir}/.claude/rules";
      registryPath = "${managedStateDir}/claude-rules";
      registrySource = claudeRulesRegistry;
      registryName = "nix-managed-claude-rules";
      ruleSources = claudeRuleSources;
    }}
  '';
}
