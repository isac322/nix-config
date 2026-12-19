# Native cache configuration files for Go and sccache.
#
# Both tools read these files for any setting missing from the process
# environment, so scrubbed environments (launchd agents, bash wrappers,
# `env -i` harnesses, GUI/agent subprocesses) share the same cache paths as
# interactive zsh shells.
#
# All hosts place Go and sccache caches under `~/.cache` (matching `GOPATH`
# and already excluded by `home/files/borg-exclude`). On hosts that symlink
# `~/.cache` to an external volume, these caches follow it with no hardcoded
# mount path in Nix.
{
  config,
  lib,
  pkgs,
  ...
}:

let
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

  sccacheCacheDir = "${config.home.homeDirectory}/.cache/sccache";

  # In module-aware Go, GOPATH is the root for module and checksum caches.
  # Keep that root under ~/.cache. GOMODCACHE then needs no override:
  # Go derives it as $GOPATH/pkg/mod. `go install` output is durable, so GOBIN
  # stays in the conventional user bin path instead of under the cache root.
  goEnv = {
    GOBIN = "${config.home.homeDirectory}/.local/bin";
    GOPATH = "${config.home.homeDirectory}/.cache/go";
    GOCACHE = "${config.home.homeDirectory}/.cache/go-build";
  };

  sccacheConfig = {
    basedirs = [ config.home.homeDirectory ];
    cache.disk = {
      dir = sccacheCacheDir;
      size = 20 * 1024 * 1024 * 1024;
    };
  };
in
{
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
}
