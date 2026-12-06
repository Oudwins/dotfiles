# A second, userspace tailscaled that joins the tailnet as its own node and
# offers an HTTP proxy. Whatever is pointed at the proxy leaves through that
# node's exit node, which exit-node-control switches from a web page and over
# MCP. The host's own tailscaled keeps advertising itself as an exit node, which
# Tailscale forbids together with using one.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.exit-node-control;
  host = "${config.my.services.exitNode.subdomain}.${config.my.server.location}.${config.my.domain}";
  tailscale = lib.getExe config.services.tailscale.package;
  user = "exit-node-control";
  socket = "/run/${user}/tailscaled.sock";
  serviceConfig = {
    User = user;
    Group = user;
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
  };
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/services/nginx") ];

  options.services.exit-node-control = {
    enable = lib.mkEnableOption "a proxy whose tailnet exit node can be switched remotely";
    port = lib.mkOption {
      type = lib.types.port;
      default = 8795;
      description = "Loopback port of the page, its API and /mcp.";
    };
    proxyPort = lib.mkOption {
      type = lib.types.port;
      default = 1056;
      description = "Port of the HTTP proxy, on every interface; the firewall decides who reaches it.";
    };
    tailscalePort = lib.mkOption {
      type = lib.types.port;
      default = 41642;
      description = "UDP port of the second tailscaled, opened for direct connections to exit nodes.";
    };
    hostname = lib.mkOption {
      type = lib.types.str;
      default = "${config.networking.hostName}-egress";
      description = "The node's name in the tailnet.";
    };
    authKeyFile = lib.mkOption {
      type = lib.types.path;
      default = config.services.tailscale.authKeyFile;
      defaultText = lib.literalExpression "config.services.tailscale.authKeyFile";
      description = "Tailscale auth key the node first logs in with.";
    };
    proxy = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "http://127.0.0.1:${toString cfg.proxyPort}";
      description = "The proxy as host processes reach it.";
    };
    mcpUrl = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "http://127.0.0.1:${toString cfg.port}/mcp";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${user} = { };
    users.users.${user} = {
      isSystemUser = true;
      group = user;
    };

    # Both run as the same user: a non-root tailscaled grants that user write access.
    # Unprivileged, its startup DNS cleanup (resolvconf -d tailscale) also cannot
    # remove the host tailscaled's DNS settings.
    systemd.services.exit-node-tailscaled = {
      description = "Tailscale node for exit-node-control's proxy";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = serviceConfig // {
        ExecStart = lib.escapeShellArgs [
          "${config.services.tailscale.package}/bin/tailscaled"
          "--tun=userspace-networking"
          "--statedir=/var/lib/${user}"
          "--socket=${socket}"
          "--port=${toString cfg.tailscalePort}"
          "--outbound-http-proxy-listen=0.0.0.0:${toString cfg.proxyPort}"
        ];
        StateDirectory = user;
        StateDirectoryMode = "0700";
        RuntimeDirectory = user;
        Restart = "on-failure";
      };
    };

    systemd.services.exit-node-tailscaled-login = {
      description = "Log exit-node-control's Tailscale node in";
      wantedBy = [ "multi-user.target" ];
      requires = [ "exit-node-tailscaled.service" ];
      after = [ "exit-node-tailscaled.service" ];
      path = [ pkgs.jq ];
      serviceConfig = serviceConfig // {
        Type = "oneshot";
        RemainAfterExit = true;
        LoadCredential = "auth-key:${cfg.authKeyFile}";
        TimeoutStartSec = 120;
      };
      script = ''
        while true; do
          state="$(${tailscale} --socket=${socket} status --json --peers=false 2>/dev/null | jq -r '.BackendState // empty' || true)"
          case "$state" in
            Running) exit 0 ;;
            NeedsLogin)
              ${tailscale} --socket=${socket} up \
                --auth-key="file:$CREDENTIALS_DIRECTORY/auth-key" --hostname=${lib.escapeShellArg cfg.hostname}
              ;;
          esac
          sleep 1
        done
      '';
    };

    systemd.services.exit-node-control = {
      description = "Exit node switcher page, API and MCP";
      wantedBy = [ "multi-user.target" ];
      wants = [ "exit-node-tailscaled-login.service" ];
      after = [ "exit-node-tailscaled-login.service" ];
      serviceConfig = serviceConfig // {
        ExecStart = lib.escapeShellArgs [
          (lib.getExe pkgs.exit-node-control)
          "--listen=127.0.0.1:${toString cfg.port}"
          "--socket=${socket}"
          "--tailscale=${tailscale}"
          "--public-url=https://${host}"
        ];
        Restart = "on-failure";
      };
    };

    networking.firewall.allowedUDPPorts = [ cfg.tailscalePort ];

    services.nginx.virtualHosts.${host} = {
      useACMEHost = "${config.my.server.location}.${config.my.domain}";
      forceSSL = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString cfg.port}";
        recommendedProxySettings = true;
      };
    };

    my.dashboard.services.exit-node = {
      label = "Exit node";
      description = "Where Hermes's web traffic leaves the tailnet";
      url = "https://${host}";
      category = "management";
      icon = "mdi-earth";
    };
  };
}
