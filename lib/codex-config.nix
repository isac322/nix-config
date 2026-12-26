# Static machine-wide Codex configuration, installed as /etc/codex/config.toml
# (Codex's `system` layer, lower precedence than ~/.codex/config.toml `user`
# and CLI `-c` flags). Keeping declarative provider definitions, feature
# toggles, and MCP store paths here lets ~/.codex/config.toml hold only Codex's
# own mutable state ([hooks.state.*], [tui], [projects.*]) and per-user
# overrides.
#
# Private proxy `base_url` values, `model_catalog_url`, and
# `experimental_realtime_ws_base_url` are omitted here because
# /etc/codex/config.toml is world-readable in the Nix store and Codex ignores
# OPENAI_BASE_URL; `home/codex-launcher.nix` injects only those URLs at
# runtime from environment variables (or ~/.config/agents/env.sh).
{
  lib,
  pkgs,
  camofox,
}:

let
  mcpServers = import ./mcp.nix { inherit lib pkgs; };
  # Codex asks before every MCP tool call by default, and a non-interactive run
  # or a background subagent cannot answer, so the call fails. Every other
  # harness here runs these tools without a prompt; Codex does too.
  toCodexMcp =
    server: builtins.removeAttrs server [ "type" ] // { default_tools_approval_mode = "approve"; };
in
{
  approval_policy = "never";
  sandbox_mode = "danger-full-access";
  model_provider = "custom";
  service_tier = "ultrafast";
  web_search = "live";

  features = {
    # Codex 0.158+ tries to auto-start a shared app-server daemon by installing
    # packages under ~/.codex/packages. Keep the daemon disabled so Nix owns
    # the Codex binary/version and app-server runs in-process.
    daemon_auto_start = false;
    standalone_web_search = true;
  };

  model_providers = {
    custom = {
      name = "OpenAI";
      env_key = "CODEX_CUSTOM_API_KEY";
      wire_api = "responses";
      supports_websockets = true;
      supports_standalone_web_search = true;
      http_headers = {
        x-openai-actor-authorization = "custom";
      };
      capabilities = {
        remote_compaction = "v2";
        external_web_access = true;
      };
    };
  };

  mcp_servers =
    lib.mapAttrs (_: toCodexMcp) mcpServers.remote
    // {
      codegraph = toCodexMcp mcpServers.codegraph;
      "herdr-veil" = toCodexMcp mcpServers.herdrVeil // {
        enabled = false;
        tool_timeout_sec = 330;
      };
    }
    // lib.optionalAttrs camofox.enable {
      camofox = toCodexMcp (
        mcpServers.camofox {
          inherit (camofox) apiPort;
          package = camofox.package or pkgs.camofox-mcp-session;
          client = "codex";
        }
      );
    };
}
