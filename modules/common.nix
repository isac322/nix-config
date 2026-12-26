# System-level settings that apply to every host, macOS and NixOS alike.
#
# Anything whose option type or meaning differs between the two platforms must
# NOT live here. `system.stateVersion` is the trap: nix-darwin types it as an
# integer and NixOS as a string, so it is set in modules/darwin.nix and
# modules/nixos.nix separately.
{
  config,
  lib,
  pkgs,
  packageOverlay,
  ...
}:

let
  tomlFormat = pkgs.formats.toml { };
  camofoxCfg = lib.attrByPath [ "local" "camofox" ] {
    enable = false;
    apiPort = 9377;
  } config;
  codexSystemConfig = import ../lib/codex-config.nix {
    inherit lib pkgs;
    camofox = camofoxCfg;
  };
in
{
  # llm-agents' `overlays.shared-nixpkgs` used to be here and is deliberately
  # gone: it builds that whole set against our nixpkgs, and its binary cache
  # only answers for the revision they pinned. home/common.nix takes
  # `packages.<system>` instead, which is the build they actually uploaded.
  # The Firefox overlay is deliberately not here either — see modules/darwin.nix
  # for why it must stay off Linux.
  nixpkgs.overlays = [ packageOverlay ];

  nixpkgs.config.allowUnfreePredicate =
    pkg:
    builtins.elem (lib.getName pkg) [
      "1password-cli"
      "claude-code"
      # getsentry/cli uses FSL-1.1-Apache-2.0. It permits internal use and
      # converts to Apache-2.0 after two years, but nixpkgs correctly classifies
      # the current release as unfree until that conversion.
      "sentry"
      # xAI's Grok Build CLI is published without an OSI license.
      "grok-cli"
      # HashiCorp relicensed Terraform from MPL-2.0 to the Business Source
      # License at 1.5.x, so nixpkgs has marked it unfree ever since. Nothing
      # about the binary changed and the BUSL permits this use; it only forbids
      # offering a competing Terraform service. opentofu is the MPL fork that
      # came out of the relicensing and needs no entry here, if the licence
      # rather than the tool is what matters later.
      "terraform"
    ];

  environment.systemPackages = [
    pkgs.git
    pkgs.joern
    pkgs.jdk21
  ];

  # Expose JOERN_HOME and JDK 21 across every host (macOS and NixOS) for
  # Codicta and interactive CPG analysis.
  environment.variables = {
    JOERN_HOME = "${pkgs.joern}/share/joern-cli";
    JAVA_HOME = "${pkgs.jdk21}";
  };

  environment.etc."codex/config.toml".source =
    tomlFormat.generate "codex-config.toml" codexSystemConfig;
}
