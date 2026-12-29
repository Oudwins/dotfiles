# Hermes's web traffic (search, page extraction, its browser and shell) leaves
# through the exit node picked at https://exitnode.<location>.<domain> or by
# Hermes over MCP, so results match where the user is. The LLM, speech, model
# metadata, Matrix, Executor, Honcho and the rest of the host stay direct.
# SearXNG and Firecrawl reach the proxy through the egress filter, which keeps
# their fetches off this machine, the LAN and the tailnet.
{
  config,
  configLib,
  lib,
  ...
}:

let
  cfg = config.services.exit-node-control;
  proxy = "http://127.0.0.1:${toString cfg.proxyPort}";
  llmHost = lib.head (
    lib.splitString "/" (
      lib.removePrefix "https://" config.services.hermes-agent.settings.model.base_url
    )
  );
  noProxy = lib.concatStringsSep "," [
    "127.0.0.1"
    "localhost"
    "::1"
    llmHost
    "models.dev"
    "elevenlabs.io"
    config.my.domain
    "ts.net"
    "100.64.0.0/10"
  ];
  proxyEnvironment =
    lib.genAttrs [ "HTTP_PROXY" "HTTPS_PROXY" "http_proxy" "https_proxy" ] (_: proxy)
    // lib.genAttrs [ "NO_PROXY" "no_proxy" ] (_: noProxy);
in
{
  imports = [
    (configLib.relativeToRoot "modules/nixos/services/exit-node-control")
    (configLib.relativeToRoot "modules/nixos/services/egress-filter")
  ];

  services.exit-node-control.enable = true;

  services.hermes-agent = {
    environment = proxyEnvironment;
    mcpServers.exit-node.url = "http://127.0.0.1:${toString cfg.port}/mcp";
    settings = {
      # Matrix ignores NO_PROXY, so the gateway must not read the proxy variables.
      gateway.trust_env = false;
      # execute_code drops environment variables not listed here.
      terminal.env_passthrough = builtins.attrNames proxyEnvironment;
      browser.chromium_args = [
        "--proxy-server=${proxy}"
        "--proxy-bypass-list=${config.my.domain};*.${config.my.domain};*.ts.net;100.64.0.0/10"
      ];
    };
  };

  services.egress-filter.parent = {
    host = "127.0.0.1";
    port = cfg.proxyPort;
  };
}
