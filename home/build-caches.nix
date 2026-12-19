# Native cache configuration files for Go and sccache.
#
# Both tools read these files for any setting missing from the process
# environment, so scrubbed environments (launchd agents, bash wrappers,
# `env -i` harnesses, GUI/agent subprocesses) share the same cache paths as
# interactive zsh shells.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.local.buildCaches;
  tomlFormat = pkgs.formats.toml { };

  sccacheConfigTarget =
    if pkgs.stdenv.hostPlatform.isDarwin then
      "Library/Application Support/Mozilla.sccache/config"
    else
      ".config/sccache/config";

  goEnvTarget =
    if pkgs.stdenv.hostPlatform.isDarwin then
      "Library/Application Support/go/env"
    else
      ".config/go/env";

  # In module-aware Go, GOPATH is the root for module and checksum caches.
  # Keep that root under XDG_CACHE_HOME. GOMODCACHE then needs no override:
  # Go derives it as $GOPATH/pkg/mod. `go install` output is durable, so GOBIN
  # stays in the conventional user bin path instead of under the cache root.
  goEnv = {
    GOBIN = "${config.home.homeDirectory}/.local/bin";
    GOPATH = "${config.home.homeDirectory}/.cache/go";
  }
  // lib.optionalAttrs (cfg.goCacheDir != null) {
    GOCACHE = cfg.goCacheDir;
  };

  sccacheConfig = {
    basedirs = [ config.home.homeDirectory ];
    cache.disk = {
      dir = cfg.sccacheDir;
      size = 20 * 1024 * 1024 * 1024;
    };
  };
in
{
  options.local.buildCaches = {
    sccacheDir = lib.mkOption {
      type = lib.types.str;
      default =
        if pkgs.stdenv.hostPlatform.isDarwin then
          "${config.home.homeDirectory}/Library/Caches/Mozilla.sccache"
        else
          "${config.home.homeDirectory}/.cache/sccache";
      description = "Disk cache directory written into sccache's native config file.";
    };

    goCacheDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional GOCACHE directory written into Go's native env file and sessionVariables.";
    };
  };

  config = {
    # The same values are exported for tools that read them without running Go
    # and written to Go's own env file (goEnvTarget) for processes without a
    # shell profile. That file is managed here, so `go env -w` cannot change it.
    home.sessionVariables = goEnv;

    home.file = {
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
    };
  };
}
