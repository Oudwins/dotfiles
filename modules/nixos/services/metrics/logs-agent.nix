# Pushes this server's journal to my.telemetry.url, the Loki of ./ingest.nix on
# tubby. Logs are labelled with host, unit and level; container, user_unit and
# identifier are structured metadata:
#
#   {host="tubby", level="error"} | container="gluetun"
{
  config,
  ...
}:
{
  imports = [ ./alloy.nix ];

  environment.etc."alloy/logs.alloy".text = ''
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
  '';
}
