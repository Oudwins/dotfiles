# VM test of modules/nixos/services/metrics: another server's journal and node
# metrics reach the Loki and Prometheus behind nginx, labelled as Grafana's
# queries expect; only the push endpoints are reachable, only from the tailnet;
# and logs written while the server is down arrive once it is back.
# Run from the repo root:
#
#   nix build -L --impure --expr 'import ./tests/metrics.nix { }'
{
  flake ? builtins.getFlake (toString ../.),
  system ? "x86_64-linux",
}:

let
  pkgs = import flake.inputs.nixpkgs {
    inherit system;
    overlays = builtins.attrValues flake.outputs.overlays;
  };
  inherit (pkgs) lib;
  configLib = import ../lib {
    inherit lib configLib;
    inherit (flake.inputs) secrets;
  };
  # On the tailnet's range, next to the test network's own 192.168.1.0/24.
  address = ip: {
    networking.interfaces.eth1.ipv4.addresses = lib.mkAfter [
      {
        address = ip;
        prefixLength = 24;
      }
    ];
  };
  common = {
    imports = [ ../modules/shared/my.nix ];
    my.domain = "test";
    my.email = "tmx@test";
    my.tailnet = "test.ts.net";
    my.telemetry.url = lib.mkForce "http://telemetry.t.test";
    networking.hosts."100.64.0.1" = [ "telemetry.t.test" ];
  };
in
pkgs.testers.runNixOSTest {
  name = "metrics";
  node.specialArgs = {
    inherit (flake) inputs;
    inherit configLib;
  };

  nodes.server = {
    imports = [
      common
      (address "100.64.0.1")
      ../modules/shared/dashboard
      ../modules/nixos/services/nginx
      ../modules/nixos/services/metrics
    ];
    options.my.server.location = lib.mkOption { type = lib.types.str; };
    # Stands in for sops-nix, which has nothing to decrypt here.
    options.sops.secrets = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          freeformType = lib.types.anything;
          options.path = lib.mkOption {
            type = lib.types.str;
            default = toString (pkgs.writeText "secret" "secret");
          };
        }
      );
    };
    config = {
      my.server.location = "t";
      my.smtp.host = "localhost";
      my.smtp.from = "grafana@example.com";
      my.smtp.passwordFile = toString (pkgs.writeText "smtp" "unused");
      virtualisation.memorySize = 2048;
      networking.firewall.allowedTCPPorts = [ 80 ];
      environment.systemPackages = [ pkgs.jq ];
      services.nginx.virtualHosts = lib.genAttrs [ "telemetry.t.test" "grafana.t.test" ] (_: {
        useACMEHost = lib.mkForce null;
        addSSL = lib.mkForce false;
      });
    };
  };

  nodes.agent = {
    imports = [
      common
      (address "100.64.0.2")
      ../modules/nixos/services/metrics/logs-agent.nix
      ../modules/nixos/services/metrics/metrics-agent.nix
    ];
  };

  testScript = ''
    import json

    def logs(query):
        out = server.succeed(
            f"curl -sSfG http://127.0.0.1:3100/loki/api/v1/query_range --data-urlencode '{query}' -d since=1h"
        )
        return json.loads(out)["data"]["result"]

    def wait_for_log(selector, text):
        server.wait_until_succeeds(
            "curl -sSfG http://127.0.0.1:3100/loki/api/v1/query_range -d since=1h "
            f"--data-urlencode 'query={selector} |= \"{text}\"' | jq -e '.data.result | length > 0'",
            timeout=90,
        )
        return logs(f'query={selector} |= "{text}"')[0]["stream"]

    def wait_for_metric(query):
        server.wait_until_succeeds(
            "curl -sSfG http://127.0.0.1:9900/api/v1/query "
            f"--data-urlencode 'query={query}' | jq -e '.data.result | length > 0'",
            timeout=120,
        )

    def status(source, path, method="POST"):
        return agent.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}' --interface {source} -X {method} http://telemetry.t.test{path}"
        )

    start_all()
    server.wait_for_unit("loki.service")
    server.wait_for_unit("prometheus.service")
    server.wait_for_unit("nginx.service")
    server.wait_for_unit("grafana.service")
    agent.wait_for_unit("alloy.service")

    with subtest("logs arrive labelled"):
        agent.succeed("systemd-run --wait --unit=noisy.service bash -c 'echo \"<3>it broke\"'")
        stream = wait_for_log('{host="agent", unit="noisy.service", level="error"}', "it broke")
        assert stream["identifier"] == "bash", stream
        # Metadata, not a label, so it makes no stream of its own.
        labels = server.succeed("curl -sSf http://127.0.0.1:3100/loki/api/v1/labels")
        assert "identifier" not in json.loads(labels)["data"], labels

        agent.succeed("systemd-run --wait bash -c 'echo from a transient unit'")
        wait_for_log('{host="agent", unit="run-*.service"}', "from a transient unit")
        assert logs('query={host="agent", unit="kernel"}')
        assert logs('query={host="server"}')

    with subtest("metrics arrive"):
        agent.fail("systemd-run --wait --unit=broken.service false")
        wait_for_metric('node_systemd_unit_state{instance="agent",name="broken.service",state="failed"} == 1')
        wait_for_metric('node_filesystem_avail_bytes{instance="agent",mountpoint="/"}')
        wait_for_metric('node_uname_info{instance="server"}')

    with subtest("only pushing is exposed, only to the tailnet"):
        server.wait_for_open_port(80)
        for path in ["/loki/api/v1/push", "/api/v1/write"]:
            assert status("192.168.1.1", path) == "403"
        for path in ["/loki/api/v1/labels", "/api/v1/query?query=up", "/metrics", "/"]:
            assert status("100.64.0.2", path, "GET") == "404"
        for port in [3100, 9095, 9900]:
            server.succeed(f"ss -ltnH 'sport = :{port}' | grep -q 127.0.0.1")
            server.fail(f"ss -ltnH 'sport = :{port}' | grep -v 127.0.0.1 | grep .")

    with subtest("Grafana reads both"):
        server.wait_until_succeeds("curl -sSf -u admin:admin http://127.0.0.1:3333/api/datasources | jq -e 'length == 2'", timeout=60)
        for uid in server.succeed("curl -sSf -u admin:admin http://127.0.0.1:3333/api/datasources | jq -r '.[].uid'").split():
            server.wait_until_succeeds(
                f"curl -sSf -u admin:admin http://127.0.0.1:3333/api/datasources/uid/{uid}/health | jq -e '.status == \"OK\"'",
                timeout=60,
            )

    with subtest("logs written during an outage arrive after it"):
        retries = "curl -sSf http://127.0.0.1:12345/metrics | awk '/^loki_write_batch_retries_total/ { n += $2 } END { print n + 0 }'"
        before = int(agent.succeed(retries))
        server.succeed("systemctl stop nginx loki")
        agent.succeed("logger first line of the outage")
        # Long enough for Alloy to read it and fail to send it.
        agent.wait_until_succeeds(f"[ $({retries}) -gt {before} ]", timeout=60)
        agent.succeed("logger last line of the outage")
        server.succeed("systemctl start loki nginx")
        for text in ["first line of the outage", "last line of the outage"]:
            wait_for_log('{host="agent"}', text)
  '';
}
