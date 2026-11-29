# Manages herdr-keep across all hosts: every machine installs `herdr-keepd`
# and wires agent session hooks into `~/.config/herdr-app` (shared by local
# sessions and the hub on client machines), while only interactive desktop
# hosts enable `local.herdrKeep.guiClient` to deploy the layout, themes, keys,
# programs, and 17 UI mods.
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
      "--no-check"
    ]
  );

  herdrKeepClientInstall = pkgs.writeShellScript "herdr-keep-client-install" ''
    set -eu
    export USER=${lib.escapeShellArg config.home.username}
    export HERDR_KEEP_NO_RESTART_DAEMON=1
    export PATH="/etc/profiles/per-user/${config.home.username}/bin:${pkgs.herdr-keepd}/bin:$PATH"

    app_home=${lib.escapeShellArg appHome}
    ${lib.optionalString (!cfg.guiClient) ''
      ledger="$app_home/.herdr-keep-install.json"
      if [ -f "$ledger" ] && ${lib.getExe pkgs.jq} -e '((.mods // []) | length) > 0' "$ledger" >/dev/null 2>&1; then
        ${pkgs.python3}/bin/python3 \
          ${pkgs.herdr-keep-client}/share/herdr-keep/scripts/uninstall.py \
          --app-home "$app_home"
      fi
    ''}
    ${pkgs.python3}/bin/python3 \
      ${pkgs.herdr-keep-client}/share/herdr-keep/scripts/install.py \
      ${installArgs}
    ${pkgs.coreutils}/bin/install -m 0644 \
      ${herdrKeepClaudeHooks} \
      ${lib.escapeShellArg "${appHome}/agent-hooks/claude-plugin/hooks/hooks.json"}
  '';
in
{
  options.local.herdrKeep.guiClient =
    lib.mkEnableOption "herdr-keep GUI mods, layout, themes, keys, and programs in ~/.config/herdr-app";

  config = {
    home.packages = lib.optionals (!pkgs.stdenv.hostPlatform.isDarwin) [
      # Stateful workspace daemon, SQLite store, and SSH hub for herdr-keep.
      pkgs.herdr-keepd
    ];

    home.activation.herdrKeepClient =
      lib.hm.dag.entryAfter
        (
          [ "writeBoundary" ]
          ++ lib.optionals pkgs.stdenv.hostPlatform.isDarwin [ "herdrKeepdStableBinary" ]
        )
        ''
          run ${herdrKeepClientInstall}
        '';
  };
}
