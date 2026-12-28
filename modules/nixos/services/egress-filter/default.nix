# An HTTP proxy that only reaches public addresses, for Docker networks whose
# containers fetch URLs someone else picks (Firecrawl, SearXNG). Squid resolves
# each destination and refuses private, tailnet, link-local and loopback ones,
# this machine's own addresses and the networks it reaches directly (its LAN,
# global IPv6 prefix included), and names it can't resolve, so a URL can't
# reach this machine, the LAN or the tailnet through it. The networks in
# `sources` reach nothing on this machine but the proxy, and no private address
# directly.
#
# What stays open: Squid hands allowed requests to the parent by name, and the
# parent resolves it again, so a name that changes to a private address between
# the two lookups (DNS rebinding) gets through. A network this machine joins is
# refused within a minute, not at once.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.egress-filter;
  # Where the sources may not connect, directly or through the proxy.
  private = [
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "100.64.0.0/10"
    "169.254.0.0/16"
  ];
  # What Squid refuses outright.
  denied = private ++ [
    "127.0.0.0/8"
    "0.0.0.0/8"
    "::1/128"
    "fc00::/7"
    "fe80::/10"
  ];
  localNetworks = "/run/egress-filter/local-networks";
  # This machine's addresses and every network it reaches without a gateway,
  # from the routing tables, so prefixes from DHCP or router advertisements
  # count too. Whatever `denied` or a wider entry already covers is left out,
  # so Docker's bridges and veths and rotating IPv6 addresses don't change the
  # list, which reloads Squid.
  listLocalNetworks =
    pkgs.writers.writePython3Bin "egress-filter-local-networks"
      {
        # The store path of ip is longer than flake8 allows.
        flakeIgnore = [ "E501" ];
      }
      ''
        import ipaddress
        import json
        import subprocess
        import sys


        def routes(*args):
            output = subprocess.check_output(["${pkgs.iproute2}/bin/ip", "-j", *args])
            return json.loads(output)


        def covered(network, others):
            for other in others:
                if other != network and other.version == network.version:
                    if network.subnet_of(other):
                        return True
            return False


        denied = [ipaddress.ip_network(n) for n in sys.argv[1:]]
        networks = set()
        for family in ["-4", "-6"]:
            local = routes(family, "route", "show", "table", "local", "type", "local")
            main = routes(family, "route", "show", "table", "main")
            for route in local + main:
                if route["dst"] != "default" and "gateway" not in route:
                    networks.add(ipaddress.ip_network(route["dst"], strict=False))
        networks = {n for n in networks if not covered(n, denied) and n not in denied}
        networks = {n for n in networks if not covered(n, networks)}
        for network in sorted(networks, key=lambda n: (n.version, n)):
            print(network)
      '';
in
{
  options.services.egress-filter = {
    enable = lib.mkEnableOption "an HTTP proxy that only reaches public addresses";

    port = lib.mkOption {
      type = lib.types.port;
      default = 3128;
      description = "Port of the proxy, on every interface; only the sources may use it.";
    };

    sources = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Docker networks (CIDRs) that fetch through the proxy, and are kept off this machine and private addresses.";
    };

    parent = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            host = lib.mkOption { type = lib.types.str; };
            port = lib.mkOption { type = lib.types.port; };
          };
        }
      );
      default = null;
      description = "HTTP proxy that allowed requests leave through, as this machine reaches it. Null connects directly.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.squid = {
      enable = true;
      # The local networks file only exists at runtime.
      validateConfig = false;
      configText = ''
        pid_filename /run/squid.pid
        cache_effective_user squid squid
        coredump_dir /var/cache/squid
        cache_log stdio:/var/log/squid/cache.log
        http_port ${toString cfg.port}
        access_log none
        cache deny all
        cache_mem 0 MB
        # Sites see a plain client, not the container's address.
        forwarded_for delete
        via off

        acl sources src ${lib.concatStringsSep " " cfg.sources}
        acl private dst ${lib.concatStringsSep " " denied}
        acl local dst "${localNetworks}"
        # Every address (IPv4 ones too, as ::ffff:a.b.c.d), but not written as
        # ::/0, which Squid turns into `all` without a lookup: a name that
        # doesn't resolve fails it.
        acl resolved dst ::/1 8000::/1
        http_access deny !sources
        http_access deny !resolved
        http_access deny private
        http_access deny local
        http_access allow sources
        http_access deny all
      ''
      + lib.optionalString (cfg.parent != null) ''
        cache_peer ${cfg.parent.host} parent ${toString cfg.parent.port} 0 no-query no-digest default
        never_direct allow all
      '';
    };

    # Writes the local networks before Squid starts, and every 50 seconds after,
    # reloading Squid when they change, so a change is refused within a minute.
    systemd.services.egress-filter-local-networks = {
      description = "List this machine's networks for the egress filter";
      before = [ "squid.service" ];
      requiredBy = [ "squid.service" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = "egress-filter";
        RuntimeDirectoryPreserve = true;
      };
      script = ''
        ${lib.getExe listLocalNetworks} ${lib.escapeShellArgs denied} > ${localNetworks}.new
        if ! ${pkgs.diffutils}/bin/cmp -s ${localNetworks}.new ${localNetworks}; then
          mv ${localNetworks}.new ${localNetworks}
          ${config.systemd.package}/bin/systemctl try-reload-or-restart --no-block squid.service
        fi
        rm -f ${localNetworks}.new
      '';
    };
    systemd.timers.egress-filter-local-networks = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "50s";
        OnUnitActiveSec = "50s";
        AccuracySec = "1s";
      };
    };

    # This machine: only the proxy. nixos-fw is rebuilt on every reload.
    # Private addresses directly: checked in mangle, which runs before the
    # forwarding rules Docker and Tailscale each put first in filter
    # (Tailscale's accepts whatever leaves through tailscale0). These are only
    # ever added, never removed on stop: a reload runs the stop commands too,
    # which would open a gap.
    networking.firewall.extraCommands = lib.concatMapStrings (source: ''
      iptables -I nixos-fw -s ${source} -m conntrack --ctstate NEW -j nixos-fw-refuse
      iptables -I nixos-fw -s ${source} -p tcp --dport ${toString cfg.port} -j nixos-fw-accept
      for range in ${lib.concatStringsSep " " private}; do
        iptables -t mangle -C FORWARD -s ${source} -d "$range" -j DROP 2>/dev/null ||
          iptables -t mangle -I FORWARD -s ${source} -d "$range" -j DROP
      done
      iptables -t mangle -C FORWARD -s ${source} -d ${source} -j RETURN 2>/dev/null ||
        iptables -t mangle -I FORWARD -s ${source} -d ${source} -j RETURN
    '') cfg.sources;
  };
}
