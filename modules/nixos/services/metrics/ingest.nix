# Where every server's ./logs-agent.nix and ./metrics-agent.nix push: Loki, which
# keeps logs for 30 days, and Prometheus. Both listen on localhost only, as the
# firewall lets the whole tailnet in; nginx exposes just their push endpoints, to
# the tailnet.
{
  config,
  ...
}:
let
  lokiPort = 3100;
  domain = "${config.my.services.telemetry.subdomain}.${config.my.server.location}.${config.my.domain}";
  push = port: {
    proxyPass = "http://127.0.0.1:${toString port}";
    extraConfig = ''
      allow 100.64.0.0/10;
      allow fd7a:115c:a1e0::/48;
      deny all;
      client_max_body_size 16m;
    '';
  };
in
{
  # This server's own agents push here too.
  my.telemetry.url = "https://${domain}";

  services.loki = {
    enable = true;
    configuration = {
      auth_enabled = false;
      analytics.reporting_enabled = false;
      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = lokiPort;
        grpc_listen_address = "127.0.0.1";
      };
      common = {
        path_prefix = config.services.loki.dataDir;
        replication_factor = 1;
        # What its parts reach each other at; found from the interfaces if unset.
        instance_addr = "127.0.0.1";
        ring.kvstore.store = "inmemory";
        storage.filesystem = {
          chunks_directory = "${config.services.loki.dataDir}/chunks";
          rules_directory = "${config.services.loki.dataDir}/rules";
        };
      };
      schema_config.configs = [
        {
          from = "2026-01-01";
          store = "tsdb";
          object_store = "filesystem";
          schema = "v13";
          index = {
            prefix = "index_";
            period = "24h";
          };
        }
      ];
      limits_config = {
        retention_period = "30d";
        # Loki already makes service.name a label.
        otlp_config.resource_attributes.attributes_config = [
          {
            action = "index_label";
            attributes = [ "host.name" ];
          }
        ];
      };
      # The compactor is what deletes logs past their retention.
      compactor = {
        retention_enabled = true;
        delete_request_store = "filesystem";
      };
    };
  };

  services.prometheus = {
    listenAddress = "127.0.0.1";
    extraFlags = [ "--web.enable-otlp-receiver" ];
  };

  services.grafana.provision.datasources.settings.datasources = [
    {
      name = "Loki";
      type = "loki";
      url = "http://127.0.0.1:${toString lokiPort}";
    }
  ];

  services.nginx.virtualHosts.${domain} = {
    useACMEHost = "${config.my.server.location}.${config.my.domain}";
    addSSL = true;
    locations = {
      "/".return = "404";
      "= /otlp/v1/logs" = push lokiPort;
      "= /api/v1/otlp/v1/metrics" = push config.services.prometheus.port;
    };
  };
}
