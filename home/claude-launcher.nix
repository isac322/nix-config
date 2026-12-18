# The `claude` on PATH: runs the real binary, injecting `--plugin-dir` for
# `herdr-veil` only when invoked inside a Herdr terminal (`$HC_TERMINAL_ID`
# set), so sessions outside Herdr neither spawn `herdr-veil mcp` nor see its
# skill or tool.
#
# Callers that never ran `.zshenv` (`hc run claude` inherits herdr-core's saved
# environment, launchd services) lack the proxy credentials, so fall back to
# `~/.config/agents/env.sh` only when ANTHROPIC_BASE_URL is absent from the
# process environment; an explicitly set (even empty) value wins.
#
# The script runs under /bin/sh and execs the real binary directly so on macOS
# no non-platform executable sits in front of `claude` and TCC still charges
# `claude`'s own grant.
{
  writeTextFile,
}:
{
  target,
  herdrVeilPluginDir,
}:
writeTextFile {
  name = "claude-launcher";
  destination = "/bin/claude";
  executable = true;
  text = ''
    #!/bin/sh
    if [ -z "''${ANTHROPIC_BASE_URL+set}" ] \
      && [ -n "''${HOME:-}" ] && [ -r "$HOME/.config/agents/env.sh" ]; then
      . "$HOME/.config/agents/env.sh"
    fi

    if [ -z "''${HC_TERMINAL_ID:-}" ]; then
      exec "${target}" "$@"
    fi

    if [ $# -gt 0 ]; then
      case "$1" in
        -h|--help|-v|-V|--version|agents|attach|auth|auto-mode|doctor|gateway|import|install|logs|plugin|plugins|purge|respawn|rm|setup-token|stop|kill|ultrareview|update|upgrade)
          exec "${target}" "$@"
          ;;
        mcp)
          if [ "''${2:-}" != "list" ]; then
            exec "${target}" "$@"
          fi
          ;;
      esac
    fi

    exec "${target}" --plugin-dir "${herdrVeilPluginDir}" "$@"
  '';
  checkPhase = ''
    /bin/sh -n "$target"
  '';
  meta.mainProgram = "claude";
}
