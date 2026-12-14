# Manages herdr-veil across all hosts: every machine installs `herdr-veil`
# and `herdr-veil-askpass` on PATH with zero background daemons on agent hosts.
# Interactive desktop hosts enable `local.herdrVeil.uiHost` to deploy the
# `herdr-veil` Herdr.app dialog mod and run the UI-host `herdr-veil watch`
# bridge service (`launchd` on macOS, `systemd --user` on Linux).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.local.herdrVeil;
  appHome = "${config.home.homeDirectory}/.config/herdr-app";
  modTarget = "${appHome}/mods/herdr-veil";
  modSource = "${pkgs.herdr-veil}/share/herdr-veil/mods/herdr-veil";

  herdrVeilModInstall = pkgs.writeShellScript "herdr-veil-mod-install" ''
    set -eu
    target=${lib.escapeShellArg modTarget}
    stamp_dir=${lib.escapeShellArg "${config.xdg.stateHome}/nix-managed-agent"}
    stamp="$stamp_dir/herdr-veil-mod.stamp"
    expected=${lib.escapeShellArg "${modSource}"}
    if [ -d "$target" ] && [ ! -L "$target" ] \
      && { [ ! -f ${lib.escapeShellArg "${modSource}/custom_skins.js"} ] || [ -e "$target/custom_skins.js" ]; } \
      && [ -r "$stamp" ] && [ "$(<"$stamp")" = "$expected" ]; then
      exit 0
    fi
    if [ -L "$target" ] || { [ -e "$target" ] && [ ! -d "$target" ]; }; then
      ${pkgs.coreutils}/bin/rm -f "$target"
    fi
    ${pkgs.coreutils}/bin/mkdir -p "$target"
    ${lib.getExe pkgs.rsync} --archive --copy-links --delete --checksum \
      --exclude=custom_skins.js \
      --chmod=Du=rwx,Dgo=rx,Fu=rw,Fgo=r \
      ${lib.escapeShellArg "${modSource}/"} "$target/"
    if [ ! -e "$target/custom_skins.js" ] && [ -f ${lib.escapeShellArg "${modSource}/custom_skins.js"} ]; then
      ${pkgs.coreutils}/bin/install -m 0644 ${lib.escapeShellArg "${modSource}/custom_skins.js"} "$target/custom_skins.js"
    fi
    ${pkgs.coreutils}/bin/mkdir -p "$stamp_dir"
    printf '%s\n' "$expected" > "$stamp"
  '';

  watchPath =
    if pkgs.stdenv.hostPlatform.isDarwin then
      "/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    else
      "${config.home.profileDirectory}/bin:/run/current-system/sw/bin:/usr/bin:/bin";

  herdrVeilWatch = pkgs.writeShellScript "herdr-veil-watch" ''
    set -eu
    export PATH=${lib.escapeShellArg watchPath}
    unset SSH_CONNECTION SSH_CLIENT SSH_TTY
    exec ${lib.escapeShellArg (lib.getExe pkgs.herdr-veil)} watch
  '';
in
{
  options.local.herdrVeil.uiHost = lib.mkEnableOption "herdr-veil Herdr.app dialog mod and local watch bridge service";

  config = {
    home.packages = [ pkgs.herdr-veil ];

    home.activation.herdrVeilMod = lib.mkIf cfg.uiHost (
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        run ${herdrVeilModInstall}
      ''
    );

    launchd.agents.herdr-veil-watch = lib.mkIf (pkgs.stdenv.hostPlatform.isDarwin && cfg.uiHost) {
      enable = true;
      config = {
        ProgramArguments = [ "${herdrVeilWatch}" ];
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 5;
        ProcessType = "Background";
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/herdr-veil-watch.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/herdr-veil-watch.log";
      };
    };

    systemd.user.services.herdr-veil-watch = lib.mkIf (pkgs.stdenv.hostPlatform.isLinux && cfg.uiHost) {
      Unit = {
        Description = "herdr-veil UI-host secret dialog watcher";
        After = [ "herdr-core.service" ];
      };
      Service = {
        Type = "simple";
        ExecStart = "${herdrVeilWatch}";
        Restart = "on-failure";
        RestartSec = 5;
      };
      Install.WantedBy = [ "default.target" ];
    };
  };
}
