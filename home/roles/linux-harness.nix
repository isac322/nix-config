# A Linux desktop that is not NixOS and only takes the coding-agent harness.
#
# The distribution keeps owning the OS, the shell and the applications,
# including the agents themselves and Camofox (all under /usr/bin). This role
# adds the shared harness, the launchers that start those binaries the way every
# other host does, and the small tools the shared instructions call.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  camofoxCfg = config.local.harness.camofox;
  codexConfig = (pkgs.formats.toml { }).generate "codex-config.toml" (
    import ../../lib/codex-config.nix {
      inherit lib pkgs;
      camofox = camofoxCfg;
    }
  );
  codexConfigPath = "${config.xdg.configHome}/codex-system/config.toml";
in
{
  imports = [ ../harness.nix ];

  home.stateVersion = "26.05";
  programs.home-manager.enable = true;

  local.harness = {
    secretService = true;
    camofox = {
      enable = true;
      # The session wrapper runs `<camofox-browser>/bin/camofox-browser-mcp`;
      # here that is the distribution's copy. pkgs/camofox-browser is arm64-only.
      package = pkgs.camofox-mcp-session.override { camofox-browser = "/usr"; };
    };
  };
  local.herdrVeil.uiHost = true;

  home.packages = [
    (import ../claude-launcher.nix { inherit (pkgs) writeTextFile; } {
      target = "/usr/bin/claude";
      herdrVeilPluginDir = import ../../lib/herdr-veil-claude-plugin.nix { inherit lib pkgs; };
    })
    (import ../codex-launcher.nix { inherit (pkgs) writeTextFile; } "/usr/bin/codex")
    (import ../omp-launcher.nix {
      inherit (pkgs) writeText writeTextFile;
      isDarwin = false;
      sops = lib.getExe pkgs.sops;
      secretTool = lib.getExe' pkgs.libsecret "secret-tool";
    } "/usr/bin/omp")

    pkgs.cleanup-ledger
    pkgs.github-pr-wait
    pkgs.jevify-writing
  ];
  programs.antigravity-cli.package = import ../agy-launcher.nix {
    inherit (pkgs) writeTextFile;
    jq = lib.getExe pkgs.jq;
  } "/usr/bin/agy";

  # Codex reads its system layer only from /etc/codex, which Home Manager cannot
  # write. A root-owned symlink made once (README.md) points there, so
  # later switches need no root and ~/.codex/config.toml stays Codex's own.
  xdg.configFile."codex-system/config.toml".source = codexConfig;
  home.activation.checkCodexSystemConfig = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    if [ "$(${pkgs.coreutils}/bin/readlink /etc/codex/config.toml 2>/dev/null)" != ${lib.escapeShellArg codexConfigPath} ]; then
      warnEcho "Codex does not see the shared settings and MCP servers: link /etc/codex/config.toml to ${codexConfigPath} (see README.md)."
    fi
  '';

  # The MCP bridge is only a client of this API. A visible window lets the user
  # complete logins by hand: the distribution's build lacks the `textFile` patch
  # that keeps passwords out of transcripts.
  systemd.user.services.camofox-browser = {
    Unit = {
      Description = "Camofox browser automation server";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = "/usr/bin/camofox-browser";
      Environment = [
        "CAMOFOX_BIND_HOST=127.0.0.1"
        "CAMOFOX_PORT=${toString camofoxCfg.apiPort}"
        "CAMOFOX_INTERACTIVE=desktop"
        "CAMOFOX_CRASH_REPORT_ENABLED=false"
      ];
      Restart = "on-failure";
      RestartSec = 5;
      UMask = "0077";
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
}
