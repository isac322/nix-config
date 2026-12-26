# Claude Code plugin carrying the herdr-veil MCP server and skill.
# home/claude-launcher.nix passes it with `--plugin-dir` inside Herdr terminals.
{ lib, pkgs }:

let
  herdrVeilMcpServer = (import ./mcp.nix { inherit lib pkgs; }).herdrVeil;
in
pkgs.linkFarm "herdr-veil-claude-plugin" [
  {
    name = ".claude-plugin/plugin.json";
    path = pkgs.writeText "herdr-veil-claude-plugin.json" (
      builtins.toJSON {
        name = "herdr-veil";
        version = pkgs.herdr-veil.version;
        description = "Blind secret handoff through Herdr.app";
      }
    );
  }
  {
    name = ".mcp.json";
    path = pkgs.writeText "herdr-veil-claude-mcp.json" (
      builtins.toJSON {
        mcpServers = {
          "herdr-veil" = herdrVeilMcpServer;
        };
      }
    );
  }
  {
    name = "skills/herdr-veil/SKILL.md";
    path = "${pkgs.herdr-veil}/share/herdr-veil/agents/SKILL.md";
  }
]
