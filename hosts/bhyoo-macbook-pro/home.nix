# Host-specific Home Manager settings for the MacBook Pro (`bhyoo-macbook-pro`).
# This machine mounts its external SSD at `/data`; set Go and sccache cache
# paths in their native config files so zsh, bash, launchd, and GUI/agent
# subprocesses all use `/data` without relying on `~/.config/agents/env.sh`.
{ ... }:

{
  local.buildCaches = {
    goCacheDir = "/data/caches/Library_Caches/go-build";
    sccacheDir = "/data/caches/Library_Caches/Mozilla.sccache";
  };
}
