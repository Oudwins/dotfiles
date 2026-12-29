# Runs Executor on a server (service.nix) and serves it at
# <subdomain>.<location>.<domain>. The token gates the API, /mcp and the UI;
# open the UI once at https://<host>/?_token=<token>.
{
  config,
  configLib,
  lib,
  ...
}:

let
  cfg = config.services.executor;
  user = "executor";
  host = "${config.my.services.executor.subdomain}.${config.my.server.location}.${config.my.domain}";
in
{
  imports = [
    ./service.nix
    (configLib.relativeToRoot "modules/nixos/services/nginx")
    ./himalaya.nix
    ./bitwarden.nix
    ./caldav.nix
  ];

  config = lib.mkIf cfg.enable {
    # Home-manager activation talks to the Nix daemon, which servers limit to @wheel.
    nix.settings.allowed-users = [ user ];

    # Approval and OAuth links point at nginx, not the loopback port.
    home-manager.users.${user}.services.executor.environment.EXECUTOR_WEB_BASE_URL = "https://${host}";

    networking.firewall.allowedTCPPorts = [
      80
      443
    ];

    services.nginx.virtualHosts.${host} = {
      useACMEHost = "${config.my.server.location}.${config.my.domain}";
      addSSL = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString config.home-manager.users.${user}.services.executor.port}";
        proxyWebsockets = true;
        recommendedProxySettings = true;
      };
    };

    my.dashboard.services.executor = {
      label = "Executor";
      description = "MCP gateway";
      url = "https://${host}";
      category = "agents";
      icon = "mdi-hub";
    };
  };
}
