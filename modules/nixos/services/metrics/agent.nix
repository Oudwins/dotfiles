# Alloy pushes this server's journal and node metrics to my.telemetry.url, the
# Loki and Prometheus of ./default.nix on tubby. Logs are labelled with host,
# unit and level; container, user_unit and identifier are structured metadata:
#
#   {host="tubby", level="error"} | container="gluetun"
{
  config,
  ...
}:
{
  services.alloy = {
    enable = true;
    extraFlags = [ "--disable-reporting" ];
  };

  environment.etc."alloy/config.alloy".text = ''
    loki.source.journal "journal" {
      // How far back it reads on first start, and catches up after an outage.
      max_age       = "72h"
      labels        = { host = ${builtins.toJSON config.networking.hostName} }
      relabel_rules = loki.relabel.journal.rules
      forward_to    = [loki.process.journal.receiver]
    }

    loki.relabel "journal" {
      forward_to = []
      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label  = "unit"
      }
      // One value for units that get a new name each time, as every label value
      // is a stream of its own in Loki.
      rule {
        source_labels = ["__journal__systemd_unit"]
        regex         = "(session-|run-|systemd-coredump@).+\\.(scope|service)"
        replacement   = "$1*.$2"
        target_label  = "unit"
      }
      rule {
        source_labels = ["__journal__transport"]
        regex         = "(kernel)"
        target_label  = "unit"
      }
      rule {
        source_labels = ["__journal_priority_keyword"]
        target_label  = "level"
      }
      rule {
        source_labels = ["__journal_container_name"]
        target_label  = "container"
      }
      rule {
        source_labels = ["__journal__systemd_user_unit"]
        target_label  = "user_unit"
      }
      rule {
        source_labels = ["__journal_syslog_identifier"]
        target_label  = "identifier"
      }
    }

    loki.process "journal" {
      stage.structured_metadata {
        values = { container = "", user_unit = "", identifier = "" }
      }
      forward_to = [loki.write.default.receiver]
    }

    loki.write "default" {
      endpoint {
        url = "${config.my.telemetry.url}/loki/api/v1/push"
        // Retry forever: once its queue is full, Alloy stops reading the journal
        // until it can send again. Restarting it during an outage loses that queue.
        max_backoff_retries = 0
      }
    }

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
