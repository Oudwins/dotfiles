# VM test of modules/nixos/services/egress-filter: containers on a source
# network fetch public addresses through the filter and its parent proxy, and
# reach nothing private, through the filter or directly, nothing on the host's
# own networks through the filter, and nothing on the host but the filter.
# Run from the repo root:
#
#   nix build -L --impure --expr 'import ./tests/egress-filter.nix { }'
{
  flake ? builtins.getFlake (toString ../.),
  system ? "x86_64-linux",
}:

let
  pkgs = import flake.inputs.nixpkgs {
    inherit system;
    overlays = builtins.attrValues flake.outputs.overlays;
  };
  subnet = "172.22.0.0/16";
  # The parent proxy, standing in for the exit-node proxy: it reaches anything.
  parentPort = 8899;
  # Outside every private range, and not on any of the host's networks: the
  # host reaches it through a gateway.
  publicIp = "198.51.100.10";
  # The host's own global network, as from IPv6 router advertisements: the
  # host's public address and a LAN peer's.
  hostIp = "203.0.113.1";
  peerIp = "203.0.113.5";
  global = address: {
    networking.interfaces.eth1.ipv4.addresses = [
      {
        inherit address;
        prefixLength = 24;
      }
    ];
  };
  probe = pkgs.dockerTools.buildImage {
    name = "probe";
    tag = "latest";
    copyToRoot = pkgs.buildEnv {
      name = "probe-root";
      paths = [
        pkgs.curl
        pkgs.busybox
      ];
      pathsToLink = [ "/bin" ];
    };
  };
  page = text: {
    services.nginx = {
      enable = true;
      virtualHosts.default.locations."/".return = "200 '${text}'";
    };
    networking.firewall.allowedTCPPorts = [ 80 ];
  };
in
pkgs.testers.runNixOSTest {
  name = "egress-filter";

  nodes = {
    # A LAN machine: a private page, and the DNS server the host uses.
    lan = {
      imports = [
        (page "lan-secret")
        (global peerIp)
      ];
      services.dnsmasq = {
        enable = true;
        settings = {
          no-resolv = true;
          address = [
            "/public.test/${publicIp}"
            # A public-looking name that resolves to a private address.
            "/rebind.test/192.168.1.1"
          ];
        };
      };
      networking.firewall.allowedUDPPorts = [ 53 ];
    };

    public = {
      imports = [
        (page "public-ok")
        (global publicIp)
      ];
    };

    machine =
      { nodes, ... }:
      {
        imports = [
          ../modules/nixos/services/egress-filter
          # A host service anyone may reach, which the containers still may not.
          (page "host-secret")
          (global hostIp)
        ];
        virtualisation.memorySize = 2048;
        virtualisation.docker.enable = true;
        networking.interfaces.eth1.ipv4.routes = [
          {
            address = "198.51.100.0";
            prefixLength = 24;
            via = nodes.public.networking.primaryIPAddress;
          }
        ];
        networking.nameservers = [ "192.168.1.1" ];

        services.egress-filter = {
          enable = true;
          sources = [ subnet ];
          parent = {
            host = "127.0.0.1";
            port = parentPort;
          };
        };
        # Like the exit-node proxy, it listens everywhere and its port is open.
        services.tinyproxy = {
          enable = true;
          settings = {
            Listen = "0.0.0.0";
            Port = parentPort;
          };
        };
        networking.firewall.allowedTCPPorts = [ parentPort ];
      };
  };

  testScript = ''
    start_all()
    lan.wait_for_unit("dnsmasq.service")
    lan.wait_for_unit("nginx.service")
    public.wait_for_unit("nginx.service")
    machine.wait_for_unit("squid.service")
    machine.wait_for_unit("tinyproxy.service")
    machine.wait_for_unit("docker.service")
    machine.wait_for_open_port(3128)

    machine.succeed("docker load < ${probe}")
    machine.succeed("docker network create probe --subnet ${subnet}")
    # Tailscale's ts-forward, which accepts whatever leaves through
    # tailscale0, can come before Docker's rules in filter's FORWARD.
    machine.succeed("iptables -I FORWARD 1 -d 192.168.1.0/24 -j ACCEPT")

    def run(command):
        return f"docker run --rm --network probe --add-host=host.docker.internal:host-gateway probe:latest {command}"

    proxy = "-x http://host.docker.internal:3128 --max-time 10"

    def answers(url, code):
        status = run(f"curl -s -o /dev/null -w '%{{http_code}}' {proxy} {url}")
        return f'test "$({status})" = {code}'

    # The list Squid reads is refreshed every 50 seconds, so wait for it to have
    # the address the test network gave eth1.
    machine.succeed("systemctl start egress-filter-local-networks.service")
    machine.wait_until_succeeds(answers("http://${hostIp}/", 403), timeout=30)

    def check():
        # Public addresses, by IP and by name, through the filter and its parent.
        for url in ["http://${publicIp}/", "http://public.test/"]:
            assert "public-ok" in machine.succeed(run(f"curl -sf {proxy} {url}")), url
        machine.succeed("journalctl -u tinyproxy | grep -q 'GET http://public.test/'")

        # Private, tailnet, loopback and host addresses, the host's own
        # networks, names that resolve to one, and names that don't resolve:
        # Squid refuses them itself (403), where the parent would have fetched
        # them.
        for url in [
            "http://${hostIp}/",
            "http://${peerIp}/",
            "http://192.168.1.1/",
            "http://rebind.test/",
            "http://172.22.0.1/",
            "http://127.0.0.1/",
            "http://100.100.100.100/",
            "http://169.254.169.254/",
            "http://missing.test/",
        ]:
            code = machine.succeed(run(f"curl -s -o /dev/null -w '%{{http_code}}' {proxy} {url}"))
            assert code == "403", (url, code)
        # curl fails when the tunnel is refused.
        code = machine.execute(run(f"curl -s -o /dev/null -w '%{{http_connect}}' {proxy} https://192.168.1.1/"))[1]
        assert code == "403", ("CONNECT", code)

        # Directly: the internet, but nothing private.
        machine.succeed(run("curl -sf --max-time 5 http://${publicIp}/"))
        machine.fail(run("curl -sf --max-time 5 http://192.168.1.1/"))

        # The host: only the filter, not its open ports or the parent proxy.
        machine.fail(run("curl -sf --max-time 5 http://host.docker.internal/"))
        machine.fail(run("curl -sf --max-time 5 -x http://host.docker.internal:${toString parentPort} http://${publicIp}/"))

        # Containers on the network still reach each other.
        assert "peer-ok" in machine.succeed(run("wget -qO- -T 5 http://peer:8080/"))

    machine.succeed(
        "docker run -d --name peer --network probe probe:latest "
        + "sh -c 'mkdir /www && echo peer-ok > /www/index.html && httpd -f -p 8080 -h /www'"
    )
    check()

    # The rules hold after the firewall reloads.
    machine.succeed("systemctl reload firewall")
    check()

    # A network the host joins later is refused once the list refreshes, and
    # allowed again once it leaves.
    machine.succeed("ip addr add 198.51.100.1/24 dev eth1")
    machine.succeed("systemctl start egress-filter-local-networks.service")
    machine.wait_until_succeeds(answers("http://${publicIp}/", 403), timeout=30)
    machine.succeed("ip addr del 198.51.100.1/24 dev eth1")
    machine.succeed("systemctl start egress-filter-local-networks.service")
    machine.wait_until_succeeds(answers("http://${publicIp}/", 200), timeout=30)
  '';
}
