# The network of the hermes-heike VM: a bridge of its own, with NAT to the
# internet. On this machine the VM reaches only SearXNG's search and
# Firecrawl's scrape, through nginx on the bridge; the rest of this machine,
# the LAN and the tailnet are dropped. Firecrawl can't be used to get around
# that: its fetches go through the egress filter (services.egress-filter).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  bridge = "br-heike";
  hostIp = "10.233.1.1";
  # One path of a loopback service each. Neither service has logins, and
  # Firecrawl's other endpoints list every client's crawls.
  listeners = {
    searxng = {
      inherit (config.services.searxng) port;
      path = "/search";
    };
    firecrawl = {
      inherit (config.services.firecrawl) port;
      path = "/v2/scrape";
    };
  };
  ports = lib.mapAttrsToList (_: listener: listener.port) listeners;
in
{
  networking.bridges.${bridge}.interfaces = [ ];
  networking.interfaces.${bridge}.ipv4.addresses = [
    {
      address = hostIp;
      prefixLength = 30;
    }
  ];
  networking.nat = {
    enable = true;
    internalInterfaces = [ bridge ];
  };

  services.nginx.virtualHosts = lib.mapAttrs' (
    name: listener:
    lib.nameValuePair "hermes-heike-${name}" {
      listen = [
        {
          addr = hostIp;
          inherit (listener) port;
        }
      ];
      locations."/".return = "404";
      locations."= ${listener.path}" = {
        proxyPass = "http://127.0.0.1:${toString listener.port}";
        extraConfig = "proxy_read_timeout 300s;";
      };
    }
  ) listeners;
  # nginx can't listen on an address the bridge doesn't have yet.
  systemd.services.nginx = {
    wants = [ "network-addresses-${bridge}.service" ];
    after = [ "network-addresses-${bridge}.service" ];
  };

  # The only things the VM may reach: replies, the two ports above, and the
  # internet ("unicast" leaves out this machine's own addresses). A table of its
  # own, because a drop in nftables is final: Docker's and Tailscale's rules
  # can't undo it. `ip` matches only IPv4, so IPv6 is dropped too.
  networking.firewall.interfaces.${bridge}.allowedTCPPorts = ports;
  networking.firewall.extraCommands = "${lib.getExe pkgs.nftables} -f ${pkgs.writeText "hermes-vms.nft" ''
    table inet hermes-vms
    delete table inet hermes-vms
    table inet hermes-vms {
      chain prerouting {
        type filter hook prerouting priority filter;
        iifname != "${bridge}" accept
        ct state established,related accept
        ip daddr ${hostIp} tcp dport { ${lib.concatMapStringsSep ", " toString ports} } accept
        fib daddr type unicast ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } accept
        drop
      }
    }
  ''}";
}
