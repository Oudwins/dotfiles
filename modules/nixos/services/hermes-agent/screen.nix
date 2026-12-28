# Serves the Bot Screen's Webapp (desktop.nix) at
# https://<subdomain>.<location>.<domain>. The gateway serves it on loopback;
# nginx adds HTTPS, which the screen viewer needs.
{ config, configLib, ... }:

let
  host = "${config.my.services.hermes.subdomain}.${config.my.server.location}.${config.my.domain}";
  inherit (config.services.hermes-agent.settings.webapp) port;
in
{
  imports = [
    ./desktop.nix
    (configLib.relativeToRoot "modules/nixos/services/nginx")
  ];

  services.hermes-agent.settings.webapp.public_url = "https://${host}";

  networking.firewall.allowedTCPPorts = [ 443 ];

  services.nginx.virtualHosts.${host} = {
    useACMEHost = "${config.my.server.location}.${config.my.domain}";
    addSSL = true;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString port}";
      proxyWebsockets = true;
      recommendedProxySettings = true;
      # Make Ctrl/Cmd+V paste into the screen (screen-paste.js). sub_filter
      # needs the page uncompressed; the Webapp's CSP allows 'self' scripts.
      extraConfig = ''
        proxy_set_header Accept-Encoding "";
        sub_filter '</head>' '<script src="/hermes-screen-paste.js"></script></head>';
        sub_filter_once on;
      '';
    };
    locations."= /hermes-screen-paste.js".alias = ./screen-paste.js;
  };

  my.dashboard.services.hermes = {
    label = "Hermes";
    description = "Agent web app and its screen";
    url = "https://${host}";
    category = "agents";
    icon = "mdi-robot-outline";
  };
}
