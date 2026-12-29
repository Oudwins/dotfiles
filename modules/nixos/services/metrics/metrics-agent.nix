# Pushes this server's metrics to my.telemetry.url, the Prometheus of ./ingest.nix
# on tubby. They come from the node exporter built into Alloy.
{
  config,
  ...
}:
{
  imports = [ ./alloy.nix ];

  environment.etc."alloy/metrics.alloy".text = ''
    prometheus.exporter.unix "node" {
      enable_collectors = ["systemd"]
    }

    prometheus.scrape "node" {
      targets    = prometheus.exporter.unix.node.targets
      forward_to = [prometheus.remote_write.default.receiver]
    }

    prometheus.remote_write "default" {
      endpoint {
        url = "${config.my.telemetry.url}/api/v1/write"
      }
    }
  '';
}
