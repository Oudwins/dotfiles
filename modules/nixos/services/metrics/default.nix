{
  config,
  ...
}:
let
  grafanaPort = 3333;
  grafanaDomain = "${config.my.services.grafana.subdomain}.${config.my.server.location}.${config.my.domain}";
  prometheusPort = 9900;
in
{
  imports = [
    ./logs-agent.nix
    ./metrics-agent.nix
    ./ingest.nix
    ./sso.nix
  ];

  environment.etc = {
    "grafana-dashboards/1860-node-exporter-full.json" = {
      source = ./grafana-dashboards/1860-node-exporter-full.json;
      group = "grafana";
      user = "grafana";
    };
  };

  sops.secrets."grafana/secret_key" = {
    owner = "grafana";
    group = "grafana";
    mode = "0400";
  };

  # ! GRAFANA
  services.grafana = {
    enable = true;
    settings = {
      security.secret_key = "$__file{${config.sops.secrets."grafana/secret_key".path}}";
      smtp = {
        enabled = true;
        host = "${config.my.smtp.host}:${toString config.my.smtp.port}";
        user = config.my.smtp.from;
        password = "$__file{/run/credentials/grafana.service/smtp-password}";
        from_address = config.my.smtp.from;
        from_name = "Grafana";
      };
      server = {
        # domain = grafanaDomain;
        http_port = grafanaPort;
        http_addr = "0.0.0.0";
      };
    };
    provision = {
      enable = true;
      # Provision grafana dashboards
      dashboards.settings.providers = [
        {
          # https://grafana.com/grafana/dashboards/1860-node-exporter-full/
          name = "my dashboards";
          options.path = "/etc/grafana-dashboards";
        }
      ];
      # connect to prometheus
      datasources.settings.datasources = [
        {
          name = "Prometheus";
          type = "prometheus";
          url = "http://${config.services.prometheus.listenAddress}:${toString config.services.prometheus.port}";
          isDefault = true;
        }
      ];
    };
  };

  systemd.services.grafana.serviceConfig.LoadCredential = [
    "smtp-password:${config.my.smtp.passwordFile}"
  ];

  services.nginx.virtualHosts."${grafanaDomain}" = {
    useACMEHost = "${config.my.server.location}.${config.my.domain}";
    addSSL = true;
    locations."/" = {
      proxyPass = "http://localhost:${toString grafanaPort}";
      proxyWebsockets = true; # Enable if needed
      recommendedProxySettings = true;
    };
  };

  # ! PROMETHEUS

  services.prometheus = {
    enable = true;
    port = prometheusPort;
  };

  my.dashboard.services.grafana = {
    label = "Grafana";
    description = "Metrics";
    url = "https://${config.my.services.grafana.subdomain}.${config.my.server.location}.${config.my.domain}";
    category = "system";
    icon = "grafana";
  };

}
