# VM test of modules/nixos/services/metrics: another server's journal and node
# metrics reach the Loki and Prometheus behind nginx, labelled as Grafana's
# queries expect; only the push endpoints are reachable, only from the tailnet;
# and logs written while the server is down arrive once it is back, even if the
# agent restarts meanwhile.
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
    agent.wait_for_unit("opentelemetry-collector.service")

    with subtest("logs arrive labelled"):
        agent.succeed("systemd-run --wait --unit=noisy.service bash -c 'echo \"<3>it broke\"'")
        stream = wait_for_log('{host_name="agent", service_name="noisy.service"} | detected_level="error"', "it broke")
        assert stream["identifier"] == "bash", stream
        # Metadata, not a label, so it makes no stream of its own.
        labels = server.succeed("curl -sSf http://127.0.0.1:3100/loki/api/v1/labels")
        assert "identifier" not in json.loads(labels)["data"], labels

        agent.succeed("systemd-run --wait bash -c 'echo from a transient unit'")
        wait_for_log('{host_name="agent", service_name="run-*.service"}', "from a transient unit")
        agent.succeed("logger --size 8192 \"$(printf %5000s | tr ' ' x) end of a long line\"")
        wait_for_log('{host_name="agent"}', "end of a long line")
        agent.succeed("printf '\\033[31min color\\033[0m\\n' | systemd-cat")
        wait_for_log('{host_name="agent"}', "in color")
        agent.succeed("echo from the kernel > /dev/kmsg")
        wait_for_log('{host_name="agent", service_name="kernel"}', "from the kernel")
        server.succeed("logger from the server itself")
        wait_for_log('{host_name="server"}', "from the server itself")

    with subtest("metrics arrive"):
        agent.fail("systemd-run --wait --unit=broken.service false")
        wait_for_metric('node_systemd_unit_state{instance="agent",name="broken.service",state="failed"} == 1')
        wait_for_metric('node_filesystem_avail_bytes{instance="agent",mountpoint="/"}')
        wait_for_metric('node_pressure_memory_waiting_seconds_total{instance="agent"}')
        wait_for_metric('node_uname_info{instance="server"}')

    with subtest("only pushing is exposed, only to the tailnet"):
        server.wait_for_open_port(80)
        for path in ["/otlp/v1/logs", "/api/v1/otlp/v1/metrics"]:
            assert status("192.168.1.1", path) == "403"
        for path in ["/loki/api/v1/labels", "/loki/api/v1/push", "/api/v1/write", "/api/v1/query?query=up", "/metrics", "/"]:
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

    with subtest("logs written during an outage arrive after it, even if the agent restarts"):
        server.succeed("systemctl stop nginx loki")
        lines = ["before the restart", "while the agent is down", "after the restart"]
        since = agent.succeed("date +%s").strip()
        agent.succeed(f"logger {lines[0]}")
        # Long enough for the agent to read it and fail to send it.
        agent.wait_until_succeeds(
            f"journalctl -u opentelemetry-collector --since=@{since} | grep -q 'Exporting failed.*otlp_http/logs'", timeout=60
        )
        agent.succeed("systemctl stop opentelemetry-collector")
        agent.succeed(f"logger {lines[1]}")
        agent.succeed("systemctl start opentelemetry-collector")
        agent.succeed(f"logger {lines[2]}")
        server.succeed("systemctl start loki nginx")
        for text in lines:
            wait_for_log('{host_name="agent"}', text)
  '';
}
