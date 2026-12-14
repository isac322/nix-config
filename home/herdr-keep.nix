# Manages herdr-keep across all hosts: every machine installs `herdr-keepd`
# and wires agent session hooks into `~/.config/herdr-app` (shared by local
# sessions and the hub on client machines). Interactive desktop hosts enable
# `local.herdrKeep.guiClient` to deploy the layout, themes, keys, programs,
# and UI mods, and default `local.herdrKeep.alwaysOnDaemon` to `false` so
# `Herdr.app` manages `herdr-keepd serve --daemon --managed-by-app` instead of
# keeping a background daemon polling across laptop sleep. Server hosts keep
# `alwaysOnDaemon = true` for unattended launchd / systemd supervision.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.local.herdrKeep;
  appHome = "${config.home.homeDirectory}/.config/herdr-app";
  herdrKeepdCmd =
    if pkgs.stdenv.hostPlatform.isDarwin then
      "${config.home.homeDirectory}/.local/libexec/herdr-keepd/herdr-keepd"
    else
      lib.getExe pkgs.herdr-keepd;

  # Claude Code receives herdr-keep's SessionStart hook directly against the
  # stable binary path (on Darwin) or Nix package path (on Linux); keep the
  # plugin definition in sync with `home.activation.herdrKeepClient`.
  herdrKeepClaudeHooks = pkgs.writeText "herdr-keep-claude-hooks.json" (
    builtins.toJSON {
      description = "Record Claude session ID into Herdr terminal labels";
      hooks.SessionStart = [
        {
          hooks = [
            {
              type = "command";
              command = "${herdrKeepdCmd} hook claude";
              timeout = 10;
            }
          ];
        }
      ];
    }
  );

  installArgs = lib.escapeShellArgs (
    [
      "--app-home"
      appHome
    ]
    ++ lib.optionals (!cfg.guiClient) [ "--daemon-only" ]
    ++ [
      "--use-path-daemon"
      "--verify-daemon-bin"
      "--no-check"
    ]
  );

  herdrKeepStampDir = "${config.xdg.stateHome}/nix-managed-agent";
  herdrKeepStampValue = "${pkgs.herdr-keep-client}:${pkgs.herdr-keepd}:${herdrKeepClaudeHooks}:${
    if cfg.guiClient then "gui" else "daemon-only"
  }";

  herdrKeepClientInstall = pkgs.writeShellScript "herdr-keep-client-install" ''
    set -eu
    export USER=${lib.escapeShellArg config.home.username}
    export HERDR_KEEP_NO_RESTART_DAEMON=1
    export PATH="/etc/profiles/per-user/${config.home.username}/bin:${pkgs.herdr-keepd}/bin:$PATH"

    app_home=${lib.escapeShellArg appHome}
    ledger="$app_home/.herdr-keep-install.json"
    hooks_file="$app_home/agent-hooks/claude-plugin/hooks/hooks.json"
    stamp_dir=${lib.escapeShellArg herdrKeepStampDir}
    stamp="$stamp_dir/herdr-keep-client.stamp"
    expected=${lib.escapeShellArg herdrKeepStampValue}

    if [ -f "$ledger" ] && [ -f "$hooks_file" ] && [ -r "$stamp" ] && [ "$(<"$stamp")" = "$expected" ]; then
      exit 0
    fi

    ${lib.optionalString (!cfg.guiClient) ''
      if [ -f "$ledger" ] && ${lib.getExe pkgs.jq} -e '((.mods // []) | length) > 0' "$ledger" >/dev/null 2>&1; then
        ${pkgs.python3}/bin/python3 \
          ${pkgs.herdr-keep-client}/share/herdr-keep/scripts/uninstall.py \
          --app-home "$app_home" \
          --no-restart-daemon
      fi
    ''}
    ${pkgs.python3}/bin/python3 \
      ${pkgs.herdr-keep-client}/share/herdr-keep/scripts/install.py \
      ${installArgs}
    ${pkgs.coreutils}/bin/install -m 0644 \
      ${herdrKeepClaudeHooks} \
      "$hooks_file"
    ${pkgs.coreutils}/bin/mkdir -p "$stamp_dir"
    printf '%s\n' "$expected" > "$stamp"
  '';
in
{
  options.local.herdrKeep.guiClient = lib.mkEnableOption "herdr-keep GUI mods, layout, themes, keys, and programs in ~/.config/herdr-app";

  options.local.herdrKeep.alwaysOnDaemon = lib.mkOption {
    type = lib.types.bool;
    default = !cfg.guiClient;
    description = ''
      Run herdr-keepd as an always-on background service (LaunchAgent on macOS,
      systemd user unit on Linux). Defaults to false when `guiClient` is true
      so Herdr.app starts and stops a managed local daemon on laptop hosts.
    '';
  };

  config = {
    home.packages = lib.optionals (!pkgs.stdenv.hostPlatform.isDarwin) [
      # Stateful workspace daemon, SQLite store, and SSH hub for herdr-keep.
      pkgs.herdr-keepd
    ];

    home.activation.herdrKeepClient =
      lib.hm.dag.entryAfter
        (
          [ "writeBoundary" ] ++ lib.optionals pkgs.stdenv.hostPlatform.isDarwin [ "herdrKeepdStableBinary" ]
        )
        ''
          run ${herdrKeepClientInstall}
        '';
  };
}
