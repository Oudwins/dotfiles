# Bot Screen: an Xfce desktop inside Hermes's container that its browser and
# computer_use act on. Watch it, and take over for logins, 2FA or CAPTCHAs,
# from the Webapp at https://<subdomain>.<location>.<domain> (Bots → Screen).
# The gateway serves the Webapp on loopback; nginx adds HTTPS, which the
# screen viewer needs. Sign-in is username/password: set
# HERMES_DASHBOARD_BASIC_AUTH_{USERNAME,PASSWORD,SECRET} in the hermes-env
# secret. Without them the gateway keeps the Webapp off and runs as before.
{ config, configLib, ... }:

let
  host = "${config.my.services.hermes.subdomain}.${config.my.server.location}.${config.my.domain}";
  port = 9120;
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/services/nginx") ];

  services.hermes-agent = {
    # Hermes's sandbox image: Debian with TigerVNC, Xfce and cua-driver. Tag
    # `desktop`; bump the digest to update. The browser stays Nix's Chromium
    # (browser.executable_path), which also draws on the screen.
    container.image = "docker.io/nousresearch/hermes-sandbox@sha256:71355676daf1efc82dfa6b6afe819aec40b5363b97351112c9d0fc3f25fafe4d";
    # The image's XDG_RUNTIME_DIR belongs to its own user, not hermes, so the
    # screen can't start; empty, Hermes falls back to ~/.cache. Hermes only
    # finds a cua-driver it installed itself unless told where one is.
    container.extraOptions = [
      "--env=XDG_RUNTIME_DIR="
      "--env=HERMES_CUA_DRIVER_CMD=/usr/local/bin/cua-driver"
    ];
    settings = {
      # Bring the screen up on the first browser or computer_use call, and
      # open the browser on it so it can be watched and taken over.
      bot_desktop.auto_start = true;
      browser.headed = true;
      webapp = {
        enabled = true;
        host = "127.0.0.1";
        inherit port;
        public_url = "https://${host}";
      };
    };
  };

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
