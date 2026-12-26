# Shared local stdio and remote HTTP MCP server definitions referenced by both
# system-level Codex configuration (lib/codex-config.nix -> /etc/codex/config.toml)
# and per-user agent registries (home/harness.nix).
{ lib, pkgs }:

{
  # Definition-only remote HTTP endpoints. Each harness discovers OAuth metadata
  # from the endpoint and stores credentials in its own state, so no auth stanza
  # is ever written into a declared file. Vanta publishes one endpoint per data
  # region; the US host is the whole declaration.
  remote = {
    linear = {
      type = "http";
      url = "https://mcp.linear.app/mcp";
    };

    # Vanta exports dozens of tools whose schemas take up substantial context.
    # Keep it disabled by default and activate on-demand.
    vanta = {
      type = "http";
      url = "https://mcp.vanta.com/mcp";
      enabled = false;
    };

    # Woodpecker (cold email) hosts this endpoint with an OAuth login, so it
    # needs no API key or paid add-on. Disabled by default; activate on demand.
    woodpecker = {
      type = "http";
      url = "https://api.woodpecker.co/mcp/v1";
      enabled = false;
    };
  };

  # OMP loads pi-codegraph from ~/.omp/plugins so its session extension can
  # bind omitted projectPath to ctx.cwd and inject workspace status. Claude
  # Code and Codex run the same package's stdio MCP entry point directly; all
  # three share ~/.config/pi-codegraph and one daemon under ~/.cache/pi-codegraph/daemon.
  codegraph = {
    type = "stdio";
    command = "${pkgs.omp-plugins.plugins."@isac322/pi-codegraph"}/dist/bin/codegraph-mcp.js";
  };

  # Ephemeral, zero-storage blind secret handoff through Herdr.app.
  # Auto-discovers HC_TERMINAL_ID and runtime socket dir with zero custom
  # env wrappers, so every harness shares this stdio definition.
  herdrVeil = {
    type = "stdio";
    command = lib.getExe pkgs.herdr-veil;
    args = [ "mcp" ];
  };

  # The adapter is only an HTTP client to the launchd-owned Camofox singleton.
  # Its argument names the calling agent, which is how the wrapper finds that
  # agent's durable session identifier — OMP's per-terminal transcript
  # breadcrumb, Claude Code's `CLAUDE_CODE_SESSION_ID` — so `/resume` keeps the
  # same tab namespace. The user stays `omp` for every agent: that is the
  # shared cookie and profile namespace the URL handler also writes into, and
  # splitting it per agent would split the logins with it.
  camofox =
    {
      apiPort ? 9377,
      package ? pkgs.camofox-mcp-session,
      client,
    }:
    {
      type = "stdio";
      command = lib.getExe package;
      args = [ client ];
      env = {
        CAMOFOX_BASE_URL = "http://127.0.0.1:${toString apiPort}";
        CAMOFOX_USER_ID = "omp";
      };
    };
}
