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

  claudeLauncher =
    import ./claude-launcher.nix
      {
        inherit (pkgs) writeTextFile;
      }
      {
        target = lib.getExe agents.claude-code;
        herdrVeilPluginDir = import ../lib/herdr-veil-claude-plugin.nix { inherit lib pkgs; };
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
  # in `/etc/codex/config.toml` (lib/codex-config.nix). `codex-launcher.nix`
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

in
{
  imports = [
    ./build-caches.nix
    ./cloud-sql-proxy.nix
    ./github-nix-access-token.nix
    ./herdr-keep.nix
    ./harness.nix
  ];

  local.harness.camofox = { inherit (camofoxCfg) enable apiPort; };

  programs.antigravity-cli.package = import ./agy-launcher.nix {
    inherit (pkgs) writeTextFile;
    jq = lib.getExe pkgs.jq;
  } "${agents.antigravity-cli}/bin/agy";

  home.stateVersion = "26.05";

  home.sessionPath = [ "${config.home.homeDirectory}/.local/bin" ];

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

    # Interactive disk-usage analyzer alongside `dust` and `duf`.
    pkgs.dua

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

  home.file = {
    # Generated once by p10k's wizard, then shared unchanged by every host.
    # `force` migrates an existing mutable ~/.p10k.zsh to the declarative copy.
    ".p10k.zsh" = {
      source = ./zsh/p10k.zsh;
      force = true;
    };

    # Global Rust defaults. Project-local Cargo configuration takes precedence,
    # and `cargo build --profile debugging` restores full dev debug information.
    ".cargo/config.toml" = {
      source = tomlFormat.generate "cargo-config.toml" cargoConfig;
      force = true;
    };

    # Vim does not create these itself; without them undo/swap/backup silently
    # fail.
    ".vim/undo/.keep".text = "";
    ".vim/swap/.keep".text = "";
    ".vim/backup/.keep".text = "";
  };
}
