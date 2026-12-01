# WhatsApp for Hermes: whatsapp-mcp keeps linked accounts and their messages and
# serves them over MCP on localhost. mcp-task-proxy adds wait_for_message, which
# Hermes gets as a background task. Accounts are linked at the nginx host below.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  mcpPort = 8770;
  uiPort = 8771;
  host = "${config.my.services.whatsapp.subdomain}.${config.my.server.location}.${config.my.domain}";
in
{
  imports = [
    (configLib.relativeToRoot "modules/nixos/services/nginx")
    ../mcp-task-proxy
  ];

  systemd.services.whatsapp-mcp = {
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment.TZ = config.time.timeZone;
    serviceConfig = {
      ExecStart = "${lib.getExe pkgs.whatsapp-mcp} -mcp 127.0.0.1:${toString mcpPort} -ui 127.0.0.1:${toString uiPort}";
      DynamicUser = true;
      StateDirectory = "whatsapp-mcp";
      Restart = "always";
    };
  };

  services.mcp-task-proxy.instances.whatsapp = {
    port = 8772;
    upstream.url = "http://127.0.0.1:${toString mcpPort}/mcp";
    tasks.wait_for_message = {
      poll = "new_messages";
      until = "messages";
      cursor = {
        arg = "after";
        from = "cursor";
      };
      every_s = 2;
      description = "Wait for the next WhatsApp messages from others, optionally only in one chat or account.";
    };
  };

  services.nginx.virtualHosts.${host} = {
    useACMEHost = "${config.my.server.location}.${config.my.domain}";
    addSSL = true;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString uiPort}";
      recommendedProxySettings = true;
    };
  };

  my.dashboard.services.whatsapp = {
    label = "WhatsApp";
    description = "Link WhatsApp accounts for Hermes";
    url = "https://${host}";
    category = "apis & mcps";
    icon = "whatsapp";
  };
}
