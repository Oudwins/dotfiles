# VM test of hosts/vela/hermes-vms/network.nix: a network namespace on the
# bridge, standing in for the VM, reaches the internet and the two
# paths it may use, and nothing else on the host, the LAN or the tailnet. Run
# from the repo root:
#
#   nix build -L --impure --expr 'import ./tests/hermes-vms-network.nix { }'
{
  flake ? builtins.getFlake (toString ../.),
  system ? "x86_64-linux",
}:

let
  pkgs = import flake.inputs.nixpkgs { inherit system; };
  inherit (pkgs) lib;
  # Outside every private range; the host reaches it through a gateway.
  publicIp = "198.51.100.10";
  # Stands in for a tailnet peer, on the same machine as the LAN page.
  tailnetIp = "100.64.0.9";
  page = text: {
    services.nginx = {
      enable = true;
      virtualHosts.default = {
        default = true;
        locations."/".return = "200 '${text}'";
      };
    };
    networking.firewall.allowedTCPPorts = [ 80 ];
  };
  address = address: prefixLength: {
    networking.interfaces.eth1.ipv4.addresses = [ { inherit address prefixLength; } ];
  };
in
pkgs.testers.runNixOSTest {
  name = "hermes-vms-network";

  nodes = {
    lan.imports = [
      (page "lan-secret")
      (address tailnetIp 32)
    ];
    public.imports = [
      (page "public-ok")
      (address publicIp 32)
    ];
    host =
      { nodes, ... }:
      {
        imports = [
          ../hosts/vela/hermes-vms/network.nix
          # A host service open to everyone but the VM, on IPv6 too.
          (page "host-secret")
        ];
        options.services = lib.genAttrs [ "searxng" "firecrawl" ] (_: {
          port = lib.mkOption { type = lib.types.port; };
        });
        config = {
          services.searxng.port = 8888;
          services.firecrawl.port = 3002;
          # The real services: loopback only, answering every path.
          services.nginx.virtualHosts = lib.genAttrs [ "8888" "3002" ] (port: {
            listen = [
              {
                addr = "127.0.0.1";
                port = lib.toInt port;
              }
            ];
            locations."/".return = "200 'service-${port}'";
          });
          virtualisation.docker.enable = true;
          networking.interfaces.eth1.ipv4.routes = [
            {
              address = publicIp;
              prefixLength = 32;
              via = nodes.public.networking.primaryIPAddress;
            }
            {
              address = tailnetIp;
              prefixLength = 32;
              via = nodes.lan.networking.primaryIPAddress;
            }
          ];
        };
      };
  };

  testScript =
    { nodes, ... }:
    ''
      start_all()
      lan.wait_for_unit("nginx.service")
      public.wait_for_unit("nginx.service")
      host.wait_for_unit("nginx.service")
      host.wait_for_unit("docker.service")
      # Tailscale's ts-forward, which accepts whatever leaves through
      # tailscale0, can come before the other rules in filter's FORWARD.
      host.succeed("iptables -I FORWARD 1 -d ${tailnetIp} -j ACCEPT")

      host.succeed(
          "ip netns add vm",
          "ip link add tap-heike type veth peer name eth0 netns vm",
          "ip link set tap-heike master br-heike up",
          "ip -n vm link set lo up",
          "ip -n vm link set eth0 up",
          "ip -n vm addr add 10.233.1.2/30 dev eth0",
          "ip -n vm route add default via 10.233.1.1",
      )
      host.wait_until_succeeds("ip netns exec vm ping -6 -c1 -W1 ::1")
      link_local = host.succeed(
          "ip -6 -o addr show dev br-heike scope link | awk '{print $4}' | cut -d/ -f1"
      ).strip()
      assert link_local, "the bridge has no IPv6 address to test"

      def vm(url):
          return f"ip netns exec vm curl -sf --max-time 2 '{url}'"

      private = [
          "http://10.233.1.1/",
          "http://${nodes.host.networking.primaryIPAddress}/",
          "http://172.17.0.1/",
          f"http://[{link_local}%eth0]/",
          "http://${nodes.lan.networking.primaryIPAddress}/",
          "http://${tailnetIp}/",
      ]

      # Probes every URL at once, and returns the ones that answered.
      def answering(urls):
          probes = " ".join(f"({vm(url)} >/dev/null && echo '{url}') &" for url in urls)
          return sorted(host.succeed(f"{probes} wait").split())

      def check():
          assert "public-ok" in host.succeed(vm("http://${publicIp}/"))
          assert "service-8888" in host.succeed(vm("http://10.233.1.1:8888/search?q=x"))
          assert "service-3002" in host.succeed(vm("http://10.233.1.1:3002/v2/scrape"))
          reached = answering([
              *private,
              "http://10.233.1.1:8888/config",
              "http://10.233.1.1:3002/v2/crawl/active",
          ])
          assert reached == [], reached

      check()
      # The rules hold after the firewall reloads.
      host.succeed("systemctl reload firewall")
      check()
      # The host can still reach the VM.
      host.succeed("ping -c1 -W2 10.233.1.2")

      # Without the rules every one of them answers, so the refusals were theirs.
      host.succeed("${lib.getExe pkgs.nftables} delete table inet hermes-vms")
      reached = answering(private)
      assert reached == sorted(private), reached
    '';
}
