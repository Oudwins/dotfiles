# A second, userspace tailscaled that joins the tailnet as its own node and
# offers an HTTP proxy. Whatever is pointed at the proxy leaves through that
# node's exit node, which exit-node-control switches from a web page and over
# MCP. The host's own tailscaled keeps advertising itself as an exit node, which
# Tailscale forbids together with using one.
#
# The node logs in with the host's auth key, so the tailnet ACL must let that
# key's tags use exit nodes (autogroup:internet); otherwise no node is listed.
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
  tailscalePort = 41642;
  allowedNetworks = [
    "127.0.0.1"
    "::1"
    "192.168.1.0/24"
    "100.64.0.0/10"
    "fd7a:115c:a1e0::/48"
  ];
  serviceConfig = {
    User = user;
    Group = user;
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    Restart = "on-failure";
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
      path = [ pkgs.jq ];
      # Logs the node in when the unit starts and it needs to; a failed login
      # restarts the unit.
      # --reset, because `up` refuses to run while a chosen exit node goes unmentioned.
      postStart = ''
        while true; do
          state="$(${tailscale} --socket=${socket} status --json --peers=false 2>/dev/null | jq -r '.BackendState // empty' || true)"
          case "$state" in
            Running) exit 0 ;;
            NeedsLogin)
              ${tailscale} --socket=${socket} up --reset \
                --auth-key="file:$CREDENTIALS_DIRECTORY/auth-key" --hostname=${config.networking.hostName}-egress
              ;;
          esac
          sleep 1
        done
      '';
      serviceConfig = serviceConfig // {
        ExecStart = lib.escapeShellArgs [
          "${config.services.tailscale.package}/bin/tailscaled"
          "--tun=userspace-networking"
          "--statedir=/var/lib/${user}"
          "--socket=${socket}"
          "--port=${toString tailscalePort}"
          "--outbound-http-proxy-listen=0.0.0.0:${toString cfg.proxyPort}"
        ];
        LoadCredential = "auth-key:${config.services.tailscale.authKeyFile}";
        TimeoutStartSec = 120;
        RestartSec = 10;
        StateDirectory = user;
        StateDirectoryMode = "0700";
        RuntimeDirectory = user;
      };
    };

    systemd.services.exit-node-control = {
      description = "Exit node switcher page, API and MCP";
      wantedBy = [ "multi-user.target" ];
      # Not requires: a failed first login would cancel this start for good,
      # while the daemon retries and recovers.
      wants = [ "exit-node-tailscaled.service" ];
      after = [ "exit-node-tailscaled.service" ];
      serviceConfig = serviceConfig // {
        ExecStart = lib.escapeShellArgs [
          (lib.getExe pkgs.exit-node-control)
          "--listen=127.0.0.1:${toString cfg.port}"
          "--socket=${socket}"
          "--tailscale=${tailscale}"
          "--public-url=https://${host}"
        ];
      };
    };

    networking.firewall.allowedUDPPorts = [ tailscalePort ];

    services.nginx.virtualHosts.${host} = {
      useACMEHost = "${config.my.server.location}.${config.my.domain}";
      forceSSL = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString cfg.port}";
        recommendedProxySettings = true;
        extraConfig = ''
          ${lib.concatMapStrings (network: "allow ${network};\n") allowedNetworks}
          deny all;
        '';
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
