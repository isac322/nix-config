# home-manager configuration shared by every host, macOS and NixOS alike.
# This is the bulk of the setup; the per-platform files add only what genuinely
# cannot be expressed the same way on both.
{
  config,
  lib,
  pkgs,
  inputs,
  osConfig,
  ...
}:

let
  # llm-agents' own package set is used for Claude Code and Codex because its
  # cached outputs track upstream faster than nixpkgs without rebuilding their
  # Rust dependency graphs against this flake's nixpkgs revision. OMP is
  # different: upstream publishes self-contained release binaries selected by
  # the version-controlled package release snapshot.
  agents = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system};

  # Runtime dependencies for the shared Zinit/Oh My Zsh configuration.
  # These names are kept here so the package list and shell initialization use
  # the same derivations rather than independently reconstructing them.
  googleCloudSdk = pkgs.google-cloud-sdk.withExtraComponents [
    pkgs.google-cloud-sdk.components.gke-gcloud-auth-plugin
  ];
  # nixpkgs also installs `_gcloud` under share/zsh/site-functions, which Home
  # Manager adds to fpath. The OMZ gcloud plugin is intentionally absent: it
  # only searches mutable SDK layouts and misses this packaged completion.
  python = pkgs.python3.withPackages (pythonPackages: [
    pythonPackages.pip
    pythonPackages.virtualenv
  ]);

  # Cargo reads this user-level configuration after project-local files, so
  # repositories can override any choice that does not fit their build. Store
  # paths keep GUI applications, daemons, and shells on the same toolchain.
  tomlFormat = pkgs.formats.toml { };
  rustTarget = pkgs.stdenv.hostPlatform.rust.rustcTarget;
  rustLinker =
    if pkgs.stdenv.hostPlatform.isDarwin then "${pkgs.lld}/bin/ld64.lld" else lib.getExe pkgs.mold;
  isDarwinServer =
    pkgs.stdenv.hostPlatform.isDarwin && lib.attrByPath [ "local" "orca" "enable" ] false osConfig;
  # sccache starts its local compiler daemon on demand and spawns rustc/clippy
  # from that daemon rather than from the cargo client. Wrap sccache itself on
  # the unattended Darwin server so the daemon and all compiler misses inherit
  # nice +10 and Utility QoS too.
  sccachePackage =
    if isDarwinServer then
      pkgs.writeShellScriptBin "sccache" ''
        exec /usr/bin/nice -n 10 /usr/sbin/taskpolicy -c utility ${lib.getExe pkgs.sccache} "$@"
      ''
    else
      pkgs.sccache;
  cargoConfig = {
    build."rustc-wrapper" = lib.getExe sccachePackage;
    target.${rustTarget} = {
      linker = lib.getExe pkgs.clang;
      rustflags = [
        "-C"
        "link-arg=-fuse-ld=${rustLinker}"
      ];
    };
    profile = {
      dev = {
        debug = "line-tables-only";
        package."*".debug = false;
      };
      test = {
        debug = "line-tables-only";
        package."*".debug = false;
      };
      debugging = {
        inherits = "dev";
        debug = true;
      };
    };
  };

  # sccache starts its local server on demand. The cache stays outside the Nix
  # store, while basedirs makes equivalent worktrees share compiler results.
  sccacheConfigTarget =
    if pkgs.stdenv.hostPlatform.isDarwin then
      "Library/Application Support/Mozilla.sccache/config"
    else
      ".config/sccache/config";
  sccacheCacheDir =
    if pkgs.stdenv.hostPlatform.isDarwin then
      "${config.home.homeDirectory}/Library/Caches/Mozilla.sccache"
    else
      "${config.home.homeDirectory}/.cache/sccache";
  # Go reads this file for any variable missing from the environment, so it
  # also covers processes started with a scrubbed environment (launchd agents,
  # `env -i` test harnesses). Those otherwise fell back to ~/go and kept a
  # second module cache on the internal disk.
  goEnvTarget =
    if pkgs.stdenv.hostPlatform.isDarwin then
      "Library/Application Support/go/env"
    else
      ".config/go/env";
  goEnv = {
    GOBIN = "${config.home.homeDirectory}/.local/bin";
    GOPATH = "${config.home.homeDirectory}/.cache/go";
  };
  sccacheConfig = {
    basedirs = [ config.home.homeDirectory ];
    cache.disk = {
      dir = sccacheCacheDir;
      size = 20 * 1024 * 1024 * 1024;
    };
  };

  # Zinit remains the loader, but every plugin it loads comes from the
  # flake-pinned nixpkgs closure. Absolute Nix store paths are treated as local
  # plugins, so opening a shell never clones, fetches, updates or writes plugin
  # state. The unpackaged forgit, pnpm-alias and better-npm-completion plugins
  # are intentionally omitted: lazygit already covers forgit's workflow,
  # pnpm has no official Oh My Zsh plugin and its Nix package supplies `_pnpm`,
  # and zsh already ships npm completion.
  zinitPluginInit = ''
    zinit ice depth=1
    zinit light ${pkgs.zsh-powerlevel10k}/share/zsh/themes/powerlevel10k

    zinit ice wait lucid atload"_zsh_autosuggest_start"
    zinit light ${pkgs.zsh-autosuggestions}/share/zsh/plugins/zsh-autosuggestions

    # Upstream otherwise downloads this secondary theme on the first shell
    # startup. Seed its writable cache from the same pinned source as the Nix
    # package before the plugin loads, preserving theme behavior without
    # runtime network access.
    typeset -g FAST_WORK_DIR="''${XDG_CACHE_HOME:-$HOME/.cache}/fast-syntax-highlighting"
    command mkdir -p "$FAST_WORK_DIR"
    if [[ ! -e "$FAST_WORK_DIR/secondary_theme.zsh" ]]; then
      command rm -f "$FAST_WORK_DIR/secondary_theme.zsh"
      command ln -s ${pkgs.zsh-fast-syntax-highlighting.src}/share/free_theme.zsh \
        "$FAST_WORK_DIR/secondary_theme.zsh"
    fi

    zinit ice wait"0c" lucid
    zinit light ${pkgs.zsh-fast-syntax-highlighting}/share/zsh/plugins/fast-syntax-highlighting

    zinit ice wait lucid
    zinit light ${pkgs.zsh-history-substring-search}/share/zsh/plugins/zsh-history-substring-search

    zinit ice wait lucid
    zinit light ${pkgs.zsh-fzf-tab}/share/fzf-tab

    zinit ice wait lucid
    zinit light ${pkgs.zsh-autopair}/share/zsh/zsh-autopair

    zinit ice wait lucid
    zinit light ${pkgs.zsh-you-should-use}/share/zsh/plugins/you-should-use

    zinit ice wait lucid
    zinit light ${pkgs.zsh-history-search-multi-word}/share/zsh/zsh-history-search-multi-word
  '';

  # The deferred compinit barrier needs a plugin-shaped no-op, not another
  # mutable Git checkout.
  zinitNull = pkgs.writeTextDir "null.plugin.zsh" "";

  # Platform plugins are injected before the shared compinit barrier. Keeping
  # the selection at evaluation time means each generated ~/.zshrc contains
  # only plugins valid for its target OS, with no runtime OSTYPE branches.
  platformZshInit =
    if pkgs.stdenv.hostPlatform.isDarwin then
      ''
        # Clipboard integration is useful on the interactive Macs and has a
        # native pbcopy/pbpaste backend. The headless NixOS server has no
        # display or clipboard provider, so do not install functions there that
        # can only fail.
        source ${pkgs.oh-my-zsh}/share/oh-my-zsh/lib/clipboard.zsh
        source ${pkgs.oh-my-zsh}/share/oh-my-zsh/plugins/copybuffer/copybuffer.plugin.zsh
        source ${pkgs.oh-my-zsh}/share/oh-my-zsh/plugins/copypath/copypath.plugin.zsh
        source ${pkgs.oh-my-zsh}/share/oh-my-zsh/plugins/copyfile/copyfile.plugin.zsh

        # Bun and uv are installed only on the Macs. Their official Oh My Zsh
        # plugins are command-guarded, add generated completion, and uv also
        # supplies its maintained alias set.
        source ${pkgs.oh-my-zsh}/share/oh-my-zsh/plugins/bun/bun.plugin.zsh
        source ${pkgs.oh-my-zsh}/share/oh-my-zsh/plugins/uv/uv.plugin.zsh

        # No additional plugin checkout is needed on Darwin. zsh's packaged
        # completion set already includes launchctl and the standard macOS
        # command definitions.
      ''
    else if pkgs.stdenv.hostPlatform.isLinux then
      ''
        # Keep systemd aliases on the platform that actually provides systemd.
        # The command-not-found plugin is intentionally omitted: this flake has
        # no package-search database, so loading a handler would only turn a
        # normal missing-command error into a broken database lookup.
        source ${pkgs.oh-my-zsh}/share/oh-my-zsh/plugins/systemd/systemd.plugin.zsh
      ''
    else
      "";

  # Keep the readable source independent of store hashes while making the
  # generated ~/.zshrc source the exact zinit package pinned by flake.lock.
  zshInit =
    builtins.replaceStrings
      [
        "@zinit@"
        "@oh-my-zsh@"
        "# @zinit-plugins@"
        "@zsh-completions@"
        "@zinit-null@"
        "# @platform-zsh@"
      ]
      [
        "${pkgs.zinit}"
        "${pkgs.oh-my-zsh}/share/oh-my-zsh"
        zinitPluginInit
        "${pkgs.zsh-completions}"
        "${zinitNull}"
        platformZshInit
      ]
      (builtins.readFile ./zsh/init.zsh);

  camofoxCfg = lib.attrByPath [ "local" "camofox" ] {
    enable = false;
    apiPort = 9377;
  } osConfig;

  # The MCP services every agent on this machine should see. OMP and Claude
  # Code accept the same server objects directly; the Codex activation below
  # derives its CLI-managed stdio entries from the same definitions.
  #
  # These are definition-only remote entries. Each agent discovers OAuth
  # metadata from the endpoint and stores the resulting credential in its own
  # state, so no auth stanza is ever written back into a declared file. Vanta
  # publishes one endpoint per data region; the US host is the whole
  # declaration.
  remoteMcpServers = {
    linear = {
      type = "http";
      url = "https://mcp.linear.app/mcp";
    };

    # Vanta exports dozens of tools whose schemas take up substantial context.
    # Keep it disabled by default and activate on-demand via `/mcp enable vanta`.
    vanta = {
      type = "http";
      url = "https://mcp.vanta.com/mcp";
      enabled = false;
    };

    # Woodpecker (cold email) hosts this endpoint with an OAuth login, so it
    # needs no API key or paid add-on. Disabled by default; activate on demand
    # via `/mcp enable woodpecker`.
    woodpecker = {
      type = "http";
      url = "https://api.woodpecker.co/mcp/v1";
      enabled = false;
    };
  };

  # The adapter is only an HTTP client to the launchd-owned Camofox singleton.
  # Shared stdio MCP definitions live in `lib/mcp.nix` so modules/common.nix
  # (/etc/codex/config.toml) and Home Manager (OMP, Claude Code, agy) keep one
  # definition per server.
  mcpServers = import ../lib/mcp.nix { inherit lib pkgs; };
  camofoxMcpServer =
    client:
    mcpServers.camofox {
      inherit (camofoxCfg) apiPort;
      inherit client;
    };
  codegraphMcpServer = mcpServers.codegraph;
  herdrVeilMcpServer = mcpServers.herdrVeil;

  # OMP reads one user-level MCP registry on every host. Remote services stay
  # here beside plugin-backed stdio servers so a switch produces the complete
  # registry and removes entries that are no longer declared.
  #
  # `timeout` is OMP's own field; Claude Code has no equivalent in a server
  # entry and takes its budget from `MCP_TIMEOUT` instead, so it is applied
  # here rather than in the shared definitions.
  ompMcpServers = lib.mapAttrs (_: server: { timeout = 120000; } // server) (
    {
      # Granola is OMP-only and stays disabled by default; activate it
      # on demand via `/mcp enable granola`.
      granola = {
        type = "http";
        url = "https://mcp.granola.ai/mcp";
        enabled = false;
      };
      "herdr-veil" = herdrVeilMcpServer // {
        timeout = 330000;
      };
    }
    // remoteMcpServers
    // lib.optionalAttrs camofoxCfg.enable { camofox = camofoxMcpServer "omp"; }
  );

  ompMcpConfig = {
    "$schema" =
      "https://raw.githubusercontent.com/can1357/oh-my-pi/main/packages/coding-agent/src/config/mcp-schema.json";
    mcpServers = ompMcpServers;
  };

  # Claude Code's user-scope registry. Unlike OMP it has no declarative file to
  # own: server definitions live only in ~/.claude.json, next to onboarding
  # state, per-project history and cached account data, so the activation below
  # merges this set into that file instead of replacing it. The alternative,
  # a system-wide managed-mcp.json, takes exclusive control of MCP and would
  # suppress the claude.ai connectors and every plugin-provided server.
  #
  # `herdr-veil` is omitted here and injected per-session via `--plugin-dir`
  # in `claude-launcher.nix` only when `$HC_TERMINAL_ID` is set.
  claudeMcpServers =
    remoteMcpServers
    // {
      codegraph = codegraphMcpServer;
    }
    // lib.optionalAttrs camofoxCfg.enable { camofox = camofoxMcpServer "claude"; };

  herdrVeilClaudePlugin = pkgs.linkFarm "herdr-veil-claude-plugin" [
    {
      name = ".claude-plugin/plugin.json";
      path = pkgs.writeText "herdr-veil-claude-plugin.json" (
        builtins.toJSON {
          name = "herdr-veil";
          version = pkgs.herdr-veil.version;
          description = "Blind secret handoff through Herdr.app";
        }
      );
    }
    {
      name = ".mcp.json";
      path = pkgs.writeText "herdr-veil-claude-mcp.json" (
        builtins.toJSON {
          mcpServers = {
            "herdr-veil" = herdrVeilMcpServer;
          };
        }
      );
    }
    {
      name = "skills/herdr-veil/SKILL.md";
      path = "${pkgs.herdr-veil}/share/herdr-veil/agents/SKILL.md";
    }
  ];

  claudeLauncher =
    import ./claude-launcher.nix
      {
        inherit (pkgs) writeTextFile;
      }
      {
        target = lib.getExe agents.claude-code;
        herdrVeilPluginDir = herdrVeilClaudePlugin;
      };

  claudePackage =
    pkgs.runCommand "claude-code-wrapped-${agents.claude-code.version or "0"}"
      {
        meta.mainProgram = "claude";
      }
      ''
        shopt -s nullglob dotglob
        mkdir -p "$out/bin"
        for entry in ${agents.claude-code}/*; do
          name=$(basename "$entry")
          if [ "$name" != "bin" ]; then
            ln -s "$entry" "$out/$name"
          fi
        done
        for bin in ${agents.claude-code}/bin/*; do
          name=$(basename "$bin")
          if [ "$name" != "claude" ]; then
            ln -s "$bin" "$out/bin/$name"
          fi
        done
        ln -s ${lib.escapeShellArg (lib.getExe claudeLauncher)} "$out/bin/claude"
      '';

  # Static Codex settings, provider definitions, features, and MCP servers live
  # in `/etc/codex/config.toml` (modules/common.nix). `codex-launcher.nix`
  # injects only runtime proxy origin URLs (`base_url` and
  # `experimental_realtime_ws_base_url`) from environment variables (or
  # ~/.config/agents/env.sh). Activation hooks below continue invoking the
  # unwrapped `agents.codex` binary directly.
  codexLauncher = import ./codex-launcher.nix {
    inherit (pkgs) writeTextFile;
  } (lib.getExe agents.codex);

  # Expose the wrapped `codex` alongside all sibling binaries (`logs_client`,
  # `codex-code-mode-host`), `libexec`, and shell completions from
  # `agents.codex`, avoiding `symlinkJoin`'s single-input directory symlink pitfall.
  codexPackage =
    pkgs.runCommand "codex-wrapped-${agents.codex.version or "0"}"
      {
        meta.mainProgram = "codex";
      }
      ''
        shopt -s nullglob
        mkdir -p "$out/bin"
        for entry in ${agents.codex}/*; do
          name=$(basename "$entry")
          if [ "$name" != "bin" ]; then
            ln -s "$entry" "$out/$name"
          fi
        done
        for bin in ${agents.codex}/bin/*; do
          name=$(basename "$bin")
          if [ "$name" != "codex" ]; then
            ln -s "$bin" "$out/bin/$name"
          fi
        done
        ln -s ${lib.escapeShellArg (lib.getExe codexLauncher)} "$out/bin/codex"
      '';

  # Claude Code reads one user-level settings file on every host. Keep only the
  # explicitly shared UI and safety controls here: machine-local hooks,
  # credentials, marketplaces and model selection remain outside this file.
  claudeSettings = {
    "$schema" = "https://json.schemastore.org/claude-code-settings.json";
    statusLine = {
      type = "command";
      command = "PATH=${
        lib.makeBinPath [
          pkgs.bash
          pkgs.jq
          pkgs.coreutils
        ]
      } ${lib.getExe pkgs.bash} \"$HOME/.claude/statusline-command.sh\"";
    };
    language = "한국어";
    alwaysThinkingEnabled = true;
    tui = "fullscreen";
    skipDangerousModePermissionPrompt = true;
    permissions.defaultMode = "bypassPermissions";
  };

  # The package exposes versions from each flake-locked upstream manifest, so
  # updating a plugin source also updates OMP's registry without a second pin.
  ompPlugins = pkgs.omp-plugins.pluginVersions;

  # omp keeps its own register of which plugins exist, and a package under
  # node_modules is invisible without an entry here. Found by watching what
  # `omp plugin link` writes: the symlink alone left `omp plugin list` empty,
  # and `~/.omp/plugins/package.json` stayed `{"dependencies": {}}` throughout —
  # this file is the whole registry.
  ompPluginsLock = {
    plugins = lib.mapAttrs (_: version: {
      inherit version;
      enabledFeatures = null;
      enabled = true;
    }) ompPlugins;
    settings = { };
  };

  browserAgentSource = import ../lib/browser-agent.nix { inherit lib; };

  # The marker line lets a switch with Camofox disabled remove only the copy it made.
  codexBrowserAgentMarker = "# Generated by /etc/nix-darwin (home/common.nix); a switch replaces this file.";
  codexBrowserAgent =
    pkgs.runCommand "codex-browser-agent.toml"
      {
        marker = codexBrowserAgentMarker;
        body = tomlFormat.generate "codex-browser-agent-body.toml" {
          name = "browser";
          inherit (browserAgentSource) description;
          # Terra is the Codex model built for visual understanding and computer use.
          model = "gpt-6.1-terra";
          model_reasoning_effort = "low";
          developer_instructions = browserAgentSource.procedure {
            camofoxPrefix = "camofox_";
            shell = "the shell";
            channel = "resume";
          };
        };
      }
      ''
        { printf '%s\n' "$marker"; cat "$body"; } > "$out"
      '';

in
{
  imports = [
    ./agent-instructions.nix
    ./agent-skills.nix
    ./agy.nix
    ./cloud-sql-proxy.nix
    ./github-nix-access-token.nix
    ./herdr-keep.nix
    ./herdr-veil.nix
  ];

  # agy's main agent sees the same services as Claude Code. Camofox belongs to
  # its browser subagent alone, so the main agent never holds a browser tool.
  local.agy = {
    mcpServers = remoteMcpServers // {
      codegraph = codegraphMcpServer;
      "herdr-veil" = herdrVeilMcpServer;
    };
    camofoxMcpServer = if camofoxCfg.enable then camofoxMcpServer "agy" else null;
  };
  programs.antigravity-cli.package = import ./agy-launcher.nix {
    inherit (pkgs) writeTextFile;
    jq = lib.getExe pkgs.jq;
  } "${agents.antigravity-cli}/bin/agy";

  # Clear what would otherwise make the plugin links below fail on a machine
  # that has run omp before, or that carries an older generation of this
  # configuration. Both cases cost a second switch to notice and a third to fix.
  #
  # `node_modules` has to be a real directory, because each plugin is linked
  # *inside* it. An earlier version of this pointed the directory itself at the
  # store, and a symlink left there makes every per-plugin link fail silently.
  #
  # The register is written by omp on its first run, and home-manager never
  # overwrites a file it did not create — so a machine that has already run omp
  # keeps omp's copy, and every plugin declared here stays invisible. Removing
  # it first is what makes this work from an untouched machine in one switch.
  home.activation.ompPluginsPrepare = lib.hm.dag.entryBefore [ "checkLinkTargets" ] ''
    plugins="$HOME/.omp/plugins"

    if [ -L "$plugins/node_modules" ]; then
      $DRY_RUN_CMD rm -f "$plugins/node_modules"
    fi

    if [ -e "$plugins/omp-plugins.lock.json" ] && [ ! -L "$plugins/omp-plugins.lock.json" ]; then
      $DRY_RUN_CMD rm -f "$plugins/omp-plugins.lock.json"
    fi
  '';

  # Claude Code keeps its user-scope MCP servers in ~/.claude.json, a file it
  # rewrites itself, so this is a merge rather than a home.file link: the
  # `mcpServers` key is replaced wholesale and every sibling key — onboarding
  # state, per-project history, cached account data — is carried through
  # untouched. Replacing the key rather than merging into it is what makes the
  # declaration authoritative, the same way the OMP registry is: a server
  # dropped from Nix leaves Claude Code on the next switch, and a server added
  # by hand with `claude mcp add --scope user` does not survive one.
  #
  # An unchanged registry is left alone rather than rewritten, so a switch
  # while Claude Code is running does not race it for the file.
  home.activation.claudeMcpRegistry = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    config="$HOME/.claude.json"
    servers=${lib.escapeShellArg (builtins.toJSON claudeMcpServers)}
    jq=${lib.getExe pkgs.jq}

    if [ -f "$config" ] && "$jq" -e --argjson servers "$servers" \
      '(.mcpServers // {}) == $servers' "$config" > /dev/null; then
      :
    elif [ -n "$DRY_RUN_CMD" ]; then
      echo "claude-mcp-registry: would write mcpServers into $config." >&2
    else
      # 0600, matching what Claude Code creates itself: the file holds an
      # OAuth account record even before any MCP server is declared.
      umask 077
      [ -f "$config" ] || echo '{}' > "$config"

      # The rename only happens once jq has produced the whole document, so a
      # corrupt or unreadable ~/.claude.json fails the switch instead of being
      # replaced by a truncated one.
      tmp=$(${pkgs.coreutils}/bin/mktemp "$config.hm-XXXXXX")

      if "$jq" --argjson servers "$servers" '.mcpServers = $servers' "$config" > "$tmp"; then
        ${pkgs.coreutils}/bin/mv -f "$tmp" "$config"
      else
        ${pkgs.coreutils}/bin/rm -f "$tmp"
        echo "claude-mcp-registry: could not rewrite $config; left unchanged." >&2
        exit 1
      fi
    fi
  '';

  # Codex's static defaults, provider definitions, features, and Nix-packaged
  # MCP servers live in `/etc/codex/config.toml` (modules/common.nix). Because
  # ~/.codex/config.toml outranks the system layer, any legacy `codegraph` or
  # `camofox` table left behind in ~/.codex/config.toml pointing into /nix/store/
  # would shadow future package updates; remove only those legacy store-path
  # entries while keeping user-defined MCPs and Codex state intact.
  #
  # The tables are deleted in place rather than with `codex mcp remove`: that
  # command rewrites the user layer from the merged configuration, so removing
  # one legacy entry copied the other system-layer server back in, and every
  # switch traded `camofox` for `codegraph` and back.
  home.activation.codexMigrateLegacyUserMcp = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        config="$HOME/.codex/config.toml"

        if [ -r "$config" ] && ${pkgs.gnugrep}/bin/grep -q '/nix/store/' "$config"; then
          ${pkgs.python3.withPackages (ps: [ ps.tomlkit ])}/bin/python3 -c '
    import os, sys, tempfile
    from collections.abc import MutableMapping
    import tomlkit

    path, dry_run = sys.argv[1], sys.argv[2] != ""
    try:
        with open(path, encoding="utf-8") as f:
            doc = tomlkit.parse(f.read())
    except Exception as exc:
        print(f"codex-migrate-legacy-mcp: skipping unparseable {path}: {exc}", file=sys.stderr)
        sys.exit(0)
    servers = doc.get("mcp_servers")
    if not isinstance(servers, MutableMapping):
        sys.exit(0)
    legacy = [
        name for name in ("codegraph", "camofox", "herdr-veil")
        if isinstance(servers.get(name), MutableMapping)
        and str(servers[name].get("command", "")).startswith("/nix/store/")
    ]
    if not legacy:
        sys.exit(0)
    if dry_run:
        print(f"codex-migrate-legacy-mcp: would remove legacy /nix/store MCP entries {legacy} from {path}.", file=sys.stderr)
        sys.exit(0)
    for name in legacy:
        del servers[name]
    if not servers:
        del doc["mcp_servers"]
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".config.toml.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(tomlkit.dumps(doc))
        os.chmod(tmp, os.stat(path).st_mode & 0o777)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise
    print(f"codex-migrate-legacy-mcp: removed legacy /nix/store MCP entries {legacy} from {path}.", file=sys.stderr)
    ' "$config" "$DRY_RUN_CMD"
        fi
  '';

  # Codex opens agent files with O_NOFOLLOW and reports a symlinked one as "agent
  # type is currently not available", so its browser agent is copied, not linked.
  home.activation.codexBrowserAgent = lib.hm.dag.entryAfter [ "linkGeneration" ] (
    ''
      target="$HOME/.codex/agents/browser.toml"
      if [ -L "$target" ]; then
        run ${pkgs.coreutils}/bin/rm -f "$target"
      fi
    ''
    + (
      if camofoxCfg.enable then
        ''
          if [ ! -f "$target" ] || [ -L "$target" ] || ! ${pkgs.diffutils}/bin/cmp -s ${codexBrowserAgent} "$target"; then
            run ${pkgs.coreutils}/bin/install -D -m 0644 ${codexBrowserAgent} "$target"
          fi
        ''
      else
        ''
          if [ -f "$target" ] && ${pkgs.gnugrep}/bin/grep -qxF ${lib.escapeShellArg codexBrowserAgentMarker} "$target"; then
            run ${pkgs.coreutils}/bin/rm -f "$target"
          fi
        ''
    )
  );

  home.stateVersion = "26.05";

  # In module-aware Go, GOPATH is the root for module and checksum caches.
  # Keep that root under XDG_CACHE_HOME. GOMODCACHE then needs no override:
  # Go derives it as $GOPATH/pkg/mod. `go install` output is durable, so GOBIN
  # stays in the conventional user bin path instead of under the cache root.
  # The same values are exported for tools that read them without running Go
  # and written to Go's own env file (goEnvTarget) for processes without a
  # shell profile. That file is managed here, so `go env -w` cannot change it.
  home.sessionPath = [ "${config.home.homeDirectory}/.local/bin" ];
  home.sessionVariables = goEnv;

  home.packages = [
    # Every command invoked directly by the managed zshrc. Keeping this set
    # beside the configuration makes a fresh machine usable on its first shell
    # rather than after a second round of "command not found" fixes.
    pkgs.bat
    pkgs.bottom
    pkgs.doggo
    pkgs.duf
    pkgs.dust
    pkgs.eza
    pkgs.fd
    pkgs.fzf
    pkgs.htop
    pkgs.lazygit
    pkgs.navi
    pkgs.procs
    pkgs.ripgrep
    pkgs.tealdeer
    pkgs.zinit
    pkgs.zoxide

    # External commands used by the shared Zinit and Oh My Zsh plugins. A
    # plugin that only defines aliases is still broken if its target command is
    # absent, so these travel with the shell configuration on every host.
    pkgs.awscli2
    pkgs.azure-cli
    pkgs.curl
    pkgs.docker-client
    pkgs.docker-compose
    pkgs.gh
    pkgs.git-crypt
    pkgs.go
    # These packages install `_gcloud`, `_gsutil`, and `_pnpm` into the profile
    # completion path; the deferred compinit below loads them without an OMZ
    # wrapper.
    googleCloudSdk
    pkgs.kubernetes-helm
    # The Current release line, not the LTS alias: user-facing Node tracks the
    # newest stable nixpkgs ships rather than a named major.
    pkgs.nodejs_latest
    pkgs.pnpm
    python
    pkgs.rsync
    pkgs.terraform

    # Backends advertised by OMZ's `extract` function. macOS and NixOS already
    # provide tar and bzip2; these make the remaining archive formats and
    # accelerated paths explicit. gzip also supplies the `uncompress` command
    # used for legacy .Z files; nixpkgs' ncompress renames that binary.
    pkgs.binutils
    pkgs.cabextract
    pkgs.cpio
    pkgs.gzip
    pkgs.lzip
    pkgs.lz4
    pkgs.lrzip
    pkgs.p7zip
    pkgs.pbzip2
    pkgs.pigz
    pkgs.pixz
    pkgs.qpdf
    pkgs.rpm
    pkgs.unar
    pkgs.unzip
    pkgs.xz
    pkgs.zpaq
    pkgs.zstd

    # Keep these runtimes available in interactive profiles. The statusLine
    # command above also embeds their store paths, so Dock/Spotlight launches
    # do not depend on a Home Manager PATH or fall back to macOS /bin/bash 3.2.
    pkgs.bash
    pkgs.jq

    # llm-agents tracks these upstreams daily and supplies matching cached
    # outputs for every platform this configuration manages.
    # `antigravity-cli` is installed via `programs.antigravity-cli.package` above;
    # `claudePackage` wraps `agents.claude-code` with Herdr-only plugin injection;
    # `codexPackage` wraps `agents.codex` with runtime proxy-origin and Herdr MCP injection.
    claudePackage
    codexPackage

    # Official OMP and herdr-core standalone binaries. `nix run .#update-packages`
    # refreshes their versions, platform assets, and sha256 digests in one
    # snapshot. On macOS, both are installed at fixed paths under ~/.local so
    # their Developer ID signatures keep one TCC identity across updates
    # (home/darwin.nix).
  ]
  ++ lib.optionals (!pkgs.stdenv.hostPlatform.isDarwin) [
    (import ./omp-launcher.nix {
      inherit (pkgs) writeText writeTextFile;
      inherit (pkgs.stdenv.hostPlatform) isDarwin;
      sops = lib.getExe pkgs.sops;
    } (lib.getExe pkgs.omp-bin))
    pkgs.herdr-core
  ]
  ++ [
    # OmO Native (`omo`), the standalone OmO agent harness, from its official
    # release binaries rather than the `bun add -g omo-ai` install path.
    pkgs.omo

    # Deterministic destination routing and artifact validation for coding-agent
    # writing drafts. It never initializes or synchronizes external destinations.
    pkgs.jevify-writing

    # Read-only, deadline-bounded GitHub PR waits shared by all agent harnesses.
    pkgs.github-pr-wait

    # Append-only cleanup-resource ledger CLI and fail-closed sweeper shared by all agent harnesses.
    pkgs.cleanup-ledger

    # BearDrive's CLI is useful on every node, but joining a project is mutable
    # per-user state: `bdrive init` selects a folder and hub, authenticates, and
    # installs the upstream login item. Nix supplies the pinned executable only
    # and never guesses which local directory a machine should synchronize.
    pkgs.beardrive

    # Observability CLIs, for the coding agents above to query telemetry with
    # rather than being handed screenshots of dashboards. They go on every
    # machine for the same reason claude-code does: the agent runs wherever
    # the work is.
    #
    # Two are not the obvious attribute. `promtool` is in prometheus's `cli`
    # output, so plain `pkgs.prometheus` would install the server and no tool
    # at all; `tempo-cli` is a local trim of the Tempo package — see
    # pkgs/overlay.nix. Sentry's current `sentry` CLI, posthog-cli, axiom-cli
    # and langfuse-cli are absent from nixpkgs and packaged in pkgs/.
    pkgs.tempo-cli
    pkgs.prometheus.cli
    pkgs.sentry
    pkgs.posthog-cli
    pkgs.axiom-cli
    pkgs.langfuse-cli

    # Runbear's internal endpoints (tempo, thanos-query, grafana, argocd) sit
    # behind Cloudflare Access with WARP-only admission disabled, so the CLIs
    # above need a per-user Access JWT: `cloudflared access login <url>` caches
    # it in ~/.cloudflared, and `cloudflared access token -app=<url>` supplies
    # the `cf-access-token` header.
    pkgs.cloudflared

    # The services those same agents have to act on rather than just read.
    # `gws` is Google's Workspace CLI — @googleworkspace/cli upstream — and
    # `stripe-cli` installs `stripe`. The overlay makes `pkgs.slack-cli` the
    # Slack app CLI rather than nixpkgs's unrelated webhook script, and adds
    # Notion's `ntn`, which nixpkgs does not have. `supabase-cli` comes from
    # upstream release binaries because nixpkgs trails the current major.
    pkgs.slack-cli
    pkgs.ntn
    pkgs.cf
    pkgs.wrangler
    pkgs.stripe-cli
    pkgs.gws
    pkgs.supabase-cli

    # Every machine, because a cluster is reached from wherever someone happens
    # to be — including the NixOS server, which is a machine that runs services
    # and therefore a machine where something goes wrong.
    #
    # It carries no cluster configuration and none belongs here. The same
    # shared package set includes gcloud with gke-gcloud-auth-plugin, so a
    # kubeconfig generated by `gcloud container clusters get-credentials`
    # remains usable by k9s and kubectl on every host.
    pkgs.k9s

    # And the client itself, which until now was not declared anywhere. On the
    # Macs `kubectl` was /usr/local/bin/kubectl, a symlink OrbStack installs into
    # its own app bundle — so the version moved when OrbStack did, and the NixOS
    # server had none at all. That is the same objection this repository makes to
    # rustup and to `omp plugin install`: the tool on a machine was whatever
    # something else last put there rather than what flake.lock pins.
    #
    # This changes which binary answers on the Macs. Nix profiles come before
    # /usr/local/bin on the PATH nix-darwin installs, so `kubectl` becomes the
    # pinned one — 1.36.3 here against OrbStack's 1.33.9. kubectl supports one
    # minor version of skew in either direction against the API server, and
    # OrbStack's own cluster tracks its bundled version, so the gap is worth
    # watching if that cluster is the one being used.
    pkgs.kubectl

    # Argo CD's client, for the same reason k9s and kubectl are everywhere.
    # nixpkgs trails upstream by a minor release, so pkgs/overlay.nix installs
    # the official release binary instead.
    pkgs.argocd

    # Workflow files are edited from whichever machine the work is on, and a
    # broken one is only found by pushing it. actionlint reads them statically —
    # it parses the workflow schema, checks `runs-on` labels and `${{ }}`
    # expressions, and runs shellcheck over `run:` blocks — so the mistake is
    # caught before a commit rather than by a red run afterwards.
    #
    # It needs no configuration and no repository state, which is why it belongs
    # next to the other tools here rather than in a devshell. hadolint is the
    # same shape of tool for Dockerfiles and is still Mac-only in
    # home/darwin.nix; nobody has asked for it away from a Mac.
    pkgs.actionlint

    # The 1Password CLI is on every machine, including headless servers. `op` is
    # a standalone binary and can use a service-account token without the desktop
    # app.
    pkgs._1password-cli

    # Shared native-build tools, configured below as Cargo defaults. Native
    # Darwin builds use LLD's Mach-O linker; mold-unwrapped remains available
    # there for ELF work because nixpkgs' Darwin wrapper injects rejected ld64
    # flags. Linux Cargo builds use the normal mold wrapper.
    sccachePackage
    pkgs.lld
    (if pkgs.stdenv.hostPlatform.isDarwin then pkgs.mold-unwrapped else pkgs.mold)
  ];

  programs.git = {
    enable = true;
    lfs = {
      enable = true;
      skipSmudge = true;
    };
    settings.user = {
      name = "Byeonghoon Yoo";
      email = "bhyoo@bhyoo.com";
    };
  };

  # zinit and every command this initialization invokes are installed above.
  # The plugins themselves remain ordinary user-writable zinit state, while
  # the initialization and prompt configuration are immutable Home Manager
  # inputs. Completion is initialized by zicompinit in the managed file; an
  # eager Home Manager compinit would do the same work twice and race turbo
  # plugins that contribute completion functions.
  programs.zsh = {
    enable = true;
    enableCompletion = false;

    # The escape hatch for values this repository must not carry. Everything
    # Nix writes ends up in the world-readable store and in this repository's
    # history, so an LLM gateway token — or a proxy URL with basic auth —
    # belongs in a file Nix only agrees to read. Nix owns the source lines
    # below; the file itself is created and edited by hand and is never linked,
    # generated or deleted by a switch, so there is nothing for one to conflict
    # with.
    #
    # The environment is the one place every agent here already looks. Claude
    # Code takes `ANTHROPIC_BASE_URL` and its token from it directly; `codex`
    # keeps static defaults and provider definitions in `/etc/codex/config.toml`,
    # resolves keys via `env_key`, and reads `CODEX_CUSTOM_ORIGIN` through
    # `home/codex-launcher.nix` (which also falls back to sourcing this file
    # in scrubbed launchd environments) to pass only the proxy `base_url` and
    # `experimental_realtime_ws_base_url` with `-c`.
    # `grok` reads `GROK_XAI_API_BASE_URL` and `XAI_API_KEY` directly; the Mac
    # wrapper in `home/darwin.nix` sources this file when a scrubbed parent
    # did not. Its absence is the normal state on a host that talks to the
    # vendors directly.

    #
    # `.zshenv` rather than `.zshrc`: an agent started from a script or an
    # editor gets no interactive shell, and Home Manager appends `envExtra`
    # outside the `[[ ! -o login ]]` guard around its own body, so a login
    # shell reads it too.
    envExtra = ''
      if [ -r "$HOME/.config/agents/env.sh" ]; then
        . "$HOME/.config/agents/env.sh"
      fi
    '';

    initContent = lib.mkAfter zshInit;
  };

  # On macOS this shadows Apple's /usr/bin/vim, which cannot be touched: it
  # lives on the sealed read-only system volume. Nix profiles come first on the
  # PATH nix-darwin installs, so this wins. On NixOS there is nothing to shadow.
  programs.vim = {
    enable = true;
    defaultEditor = true;

    # vim-sensible is not listed. home-manager's module sets it in its own
    # `config`, not merely as the option's default, and `plugins` is a list —
    # so definitions concatenate instead of overriding, and naming it here only
    # loads it twice. It supplies the uncontroversial baseline (backspace,
    # smarttab, complete-=i, incsearch, ruler, laststatus, wildmenu, autoread,
    # tabpagemax, formatoptions+=j, matchit ...) so none of that is repeated
    # below. Where the settings here overlap, they win: nixpkgs patches
    # sensible's `s:MaySet` to skip any option already set from /nix/store.
    #
    # Vim ships syntax files for most languages but not for Nix, and this
    # configuration is the thing most often edited here.
    plugins = [ pkgs.vimPlugins.vim-nix ];

    # Only the options home-manager knows about; everything else is extraConfig.
    settings = {
      background = "dark";
      number = true;
      expandtab = true;
      shiftwidth = 2;
      tabstop = 2;
      ignorecase = true;
      smartcase = true;
      hidden = true;
      # Not left to vim-sensible: `set nocompatible` on line 2 of the generated
      # vimrc already moves 'history' to its non-vi default of 200, and because
      # that line lives under /nix/store, sensible's `s:MaySet` treats it as
      # user-set and skips its own history=1000.
      history = 1000;
      undofile = true;
      # Keep scratch files out of the directory being edited. The trailing `//`
      # makes Vim encode the full path into the file name, so same-named files in
      # different directories do not collide.
      undodir = [ "~/.vim/undo//" ];
      directory = [ "~/.vim/swap//" ];
      backupdir = [ "~/.vim/backup//" ];
    };

    extraConfig = ''
      " First: 'encoding' must be set before any option holding multi-byte text
      " (listchars below), otherwise those values are reinterpreted.
      set encoding=utf-8
      set fileformats=unix,dos,mac

      " Keep mouse events in the terminal so dragging selects terminal text.
      set mouse=

      syntax enable
      filetype plugin indent on

      " Colours. `silent!` so a Vim without this scheme still starts cleanly.
      if has('termguicolors') && $COLORTERM =~# 'truecolor\|24bit'
        set termguicolors
      endif
      silent! colorscheme habamax

      " Search. sensible gives incsearch and a <C-L> mapping to clear highlight;
      " hlsearch itself is deliberately not part of its baseline.
      set hlsearch
      nnoremap <silent> <Esc><Esc> :nohlsearch<CR>

      " Indenting
      set autoindent
      set smartindent
      set softtabstop=2
      set shiftround

      " Display. scrolloff/sidescrolloff/listchars override sensible's more
      " conservative values (1, 2, and an ASCII-only listchars).
      set showcmd
      set cursorline
      set scrolloff=3
      set sidescrolloff=5
      set linebreak
      set list
      set listchars=tab:»·,trail:·,nbsp:␣,extends:›,precedes:‹

      " Completion in : and insert mode (sensible enables wildmenu itself).
      set wildmode=longest:full,full
      set completeopt=menuone,longest

      set updatetime=300

      " Share the system clipboard where this Vim was built with support for it.
      " Guarded rather than assumed: a headless server build has -clipboard.
      if has('clipboard')
        set clipboard=unnamed
      endif

      " Reopen a file at the line it was left on.
      autocmd BufReadPost *
        \ if line("'\"") >= 1 && line("'\"") <= line("$") && &filetype !~# 'commit'
        \ |   execute "normal! g`\""
        \ | endif
    '';
  };

  # omp's plugins, decided here rather than by `omp plugin install`.
  #
  # One symlink per plugin, not one for the whole directory, and the difference
  # is not stylistic. omp counts an entry under ~/.omp/plugins/node_modules only
  # when it is a symlink — the shape `omp plugin link` leaves behind. Pointing
  # the directory itself at a store tree put all 144 packages in place and
  # `omp plugin list` reported none of them, because they were then ordinary
  # directories.
  #
  # Their dependencies still resolve: Node walks up from the *real* path of the
  # importing file, which is inside each plugin's own store derivation where its
  # lockfile-pinned node_modules live. Linking each plugin derivation directly
  # avoids copying unchanged plugins into a combined store tree on every update.
  #
  # The trade, unchanged: these entries are store paths, so `omp plugin install`
  # cannot replace them. Adding a plugin is a single package entry in
  # pkgs/omp-plugins/default.nix.
  home.file = {
    # Generated once by p10k's wizard, then shared unchanged by every host.
    # `force` migrates an existing mutable ~/.p10k.zsh to the declarative copy.
    ".p10k.zsh" = {
      source = ./zsh/p10k.zsh;
      force = true;
    };

    # Shared Claude Code UI behavior. `force` replaces mutable settings written
    # by previous Claude/Orca runs, leaving exactly the selected keys above.
    ".claude/settings.json" = {
      text = builtins.toJSON claudeSettings;
      force = true;
    };

    ".claude/statusline-command.sh" = {
      source = ./claude/statusline-command.sh;
      executable = true;
      force = true;
    };

    # Global Rust defaults. Project-local Cargo configuration takes precedence,
    # and `cargo build --profile debugging` restores full dev debug information.
    ".cargo/config.toml" = {
      source = tomlFormat.generate "cargo-config.toml" cargoConfig;
      force = true;
    };

    # Upstream's native config location differs by OS. A bounded persistent
    # cache makes clean worktrees and branch changes reusable without a daemon.
    "${sccacheConfigTarget}" = {
      source = tomlFormat.generate "sccache-config.toml" sccacheConfig;
      force = true;
    };

    "${goEnvTarget}" = {
      text = lib.concatStrings (lib.mapAttrsToList (name: value: "${name}=${value}\n") goEnv);
      force = true;
    };

    # Vim does not create these itself; without them undo/swap/backup silently
    # fail.
    ".vim/undo/.keep".text = "";
    ".vim/swap/.keep".text = "";
    ".vim/backup/.keep".text = "";

    # pi-codegraph indexes whatever directory an agent session starts in. A
    # session opened in a temp or home root would index all of it (a /tmp
    # index once reached 25 GB). Exact roots only: Git worktrees created below
    # /tmp are still indexed. /data/tmp is the server Mac's TMPDIR; entries
    # that do not exist on a host are ignored.
    ".config/pi-codegraph/config.json".text = builtins.toJSON {
      excludedProjectRoots = [
        "/tmp"
        "/var/tmp"
        "/data/tmp"
        "~"
      ];
    };

  }
  // {
    # The complete user-level MCP registry. `force` replaces any mutable file
    # left behind by manual edits so the Nix declaration stays authoritative.
    # OAuth credentials are stored separately, so remote authentication never
    # puts secrets in this world-readable Nix store file.
    ".omp/agent/mcp.json" = {
      text = builtins.toJSON ompMcpConfig;
      force = true;
    };

    # Agent instruction routing generates the OMP configuration in
    # home/agent-instructions.nix so ignored policy-skill names cannot drift
    # from the canonical segment manifest.

    # The register, next to the links it describes. Written whole, so it also
    # decides what is *not* installed — a plugin dropped from the set above
    # leaves omp on the next switch rather than lingering.
    ".omp/plugins/omp-plugins.lock.json".text = builtins.toJSON ompPluginsLock;
  }
  # Claude Code and Codex reach Camofox from the main agent too, but delegate
  # browser workflows to these subagents on a faster model, the way OMP and agy
  # do. Both carry the OMP procedure with its tool names translated; the Codex
  # copy is installed by the codexBrowserAgent activation above.
  // lib.optionalAttrs camofoxCfg.enable {
    ".claude/agents/browser.md" = {
      text = ''
        ---
        name: browser
        description: ${browserAgentSource.description}
        model: sonnet
        effort: medium
        tools: ${
          lib.concatStringsSep ", " (
            [ "Bash" ] ++ map (tool: "mcp__camofox__${tool}") browserAgentSource.camofoxTools
          )
        }
        ---
        ${browserAgentSource.procedure {
          camofoxPrefix = "mcp__camofox__camofox_";
          shell = "`Bash`";
          channel = "resume";
        }}'';
      force = true;
    };
  }
  // builtins.listToAttrs (
    map (name: {
      name = ".omp/plugins/node_modules/${name}";
      value.source = pkgs.omp-plugins.plugins.${name};
    }) (builtins.attrNames ompPlugins)
  );
}
