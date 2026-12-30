# Runs a node exporter and pushes its metrics to my.telemetry.url, the Prometheus
# of ./ingest.nix on tubby. The collector's own host metrics lack memory and IO
# pressure.
{
  config,
  ...
}:
let
  node = config.services.prometheus.exporters.node;
in
{
  imports = [ ./otel.nix ];

  services.prometheus.exporters.node = {
    enable = true;
    listenAddress = "127.0.0.1";
    enabledCollectors = [ "systemd" ];
  };

  services.opentelemetry-collector.settings = {
    receivers.prometheus.config.scrape_configs = [
      {
        job_name = "node";
        static_configs = [
          {
            targets = [ "${node.listenAddress}:${toString node.port}" ];
            labels.instance = config.networking.hostName;
          }
        ];
      }
    ];

    exporters."otlp_http/metrics" = {
      endpoint = "${config.my.telemetry.url}/api/v1/otlp";
      retry_on_failure.max_elapsed_time = 0; # keep retrying
      sending_queue = {
        storage = "file_storage";
        # Prometheus rejects samples that arrive out of order. A restart during an
        # outage puts the scrape being sent last, which loses that one.
        num_consumers = 1;
      };
    };

    service.pipelines.metrics = {
      receivers = [ "prometheus" ];
      exporters = [ "otlp_http/metrics" ];
    };
  };
}
