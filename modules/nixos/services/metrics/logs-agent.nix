# Pushes this server's journal to my.telemetry.url, the Loki of ./ingest.nix on
# tubby. Logs are labelled with host_name and service_name (the systemd unit);
# container, user_unit, identifier and detected_level are structured metadata:
#
#   {host_name="tubby"} | detected_level="error" | container="gluetun"
{
  config,
  lib,
  ...
}:
let
  move = from: to: {
    type = "move";
    "if" = "${from} != nil";
    inherit from to;
  };
  add = field: value: {
    type = "add";
    inherit field value;
  };
in
{
  imports = [ ./otel.nix ];

  services.opentelemetry-collector.settings = {
    receivers.journald = {
      storage = "file_storage";
      priority = "debug";
      all = true; # or lines over 4 KB lose their text
      convert_message_bytes = true; # or colored lines arrive as lists of numbers
      operators = [
        {
          type = "severity_parser";
          parse_from = "body.PRIORITY";
          overwrite_text = true;
          mapping = {
            fatal = lib.range 0 2;
            error = 3;
            warn = 4;
            info = lib.range 5 6;
            debug = 7;
          };
        }
        (add ''resource["host.name"]'' config.networking.hostName)
        (move "body._SYSTEMD_UNIT" ''resource["service.name"]'')
        (add ''resource["service.name"]'' "kernel" // { "if" = ''body._TRANSPORT == "kernel"''; })
        (move "body.CONTAINER_NAME" "attributes.container")
        (move "body._SYSTEMD_USER_UNIT" "attributes.user_unit")
        (move "body.SYSLOG_IDENTIFIER" "attributes.identifier")
        # Last, as it replaces the journal's other fields.
        (move "body.MESSAGE" "body")
      ];
    };

    # One value for units that get a new name each time, as every label value is a
    # stream of its own in Loki.
    processors."transform/units".log_statements = [
      ''replace_pattern(resource.attributes["service.name"], "^(session-|run-|systemd-coredump@).+\\.(scope|service)$", "$$1*.$$2")''
    ];

    exporters."otlp_http/logs" = {
      endpoint = "${config.my.telemetry.url}/otlp";
      retry_on_failure.max_elapsed_time = 0; # keep retrying
      sending_queue = {
        storage = "file_storage";
        # In order: Loki rejects lines over an hour older than their stream's newest.
        # A restart puts the batch being sent last, so in a longer outage it loses
        # that one, up to 100 lines.
        num_consumers = 1;
        # Log lines, a day or more of them. Once full, it stops reading the journal
        # instead of dropping logs, but restarting the collector then loses a few.
        sizer = "items";
        queue_size = 1000000;
        block_on_overflow = true;
      };
    };

    service.pipelines.logs = {
      receivers = [ "journald" ];
      processors = [ "transform/units" ];
      exporters = [ "otlp_http/logs" ];
    };
  };
}
