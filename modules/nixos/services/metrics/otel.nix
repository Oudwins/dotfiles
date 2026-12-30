# The OpenTelemetry Collector, which runs the pipelines of ./logs-agent.nix and
# ./metrics-agent.nix.
{
  pkgs,
  ...
}:
{
  services.opentelemetry-collector = {
    enable = true;
    # The default package lacks the journald receiver.
    package = pkgs.opentelemetry-collector-contrib;
    validateConfigFile = true;
    settings = {
      # Keeps the journal position and unsent data across restarts.
      extensions.file_storage = {
        # The service runs in its state directory.
        directory = ".";
        # Start over if a power cut corrupts it, instead of failing to start.
        recreate = true;
      };
      service = {
        extensions = [ "file_storage" ];
        # Its own metrics would take port 8888, which other services use.
        telemetry.metrics.level = "none";
      };
    };
  };
}
