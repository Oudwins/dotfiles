{ config, configLib, lib, ... }:

let
  cfg = config.services.executor;
  host = "${config.my.services.executor.subdomain}.${config.my.server.location}.${config.my.domain}";
in
{
  imports = [
    (configLib.relativeToRoot "modules/nixos/services/containers")
    (configLib.relativeToRoot "modules/nixos/services/nginx")
    ./himalaya.nix
  ];

  options.services.executor = {
    enable = lib.mkEnableOption "self-hosted Executor";

    image = lib.mkOption {
      type = lib.types.str;
      default = "ghcr.io/usefulsoftwareco/executor-selfhost:2.0.0-beta.79";
      description = "OCI image to run for the self-hosted Executor server.";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      # Executor 2 can't read Executor 1's data, so it gets its own directory and
      # /var/lib/executor stays untouched for rollback.
      default = "/var/lib/executor-v2";
      description = "Directory mounted at /app/data for Executor state.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 4788;
      description = "Host port for the self-hosted Executor server.";
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Additional environment variables for the Executor container.";
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description =
        "Environment files for optional self-hosted Executor settings.";
    };

  };

  config = lib.mkIf cfg.enable {
    # The image's entrypoint chowns the directory to its own user, so tmpfiles
    # must only create it, never reset its owner or mode.
    systemd.tmpfiles.rules = [ "d ${cfg.dataDir} - - - - -" ];

    virtualisation.oci-containers.containers.executor = {
      image = cfg.image;
      autoStart = true;
      ports = [ "127.0.0.1:${toString cfg.port}:4400" ];
      volumes = [ "${cfg.dataDir}:/app/data" ];
      environment = {
        EXECUTOR_DISABLE_ANALYTICS = "1";
        # Loopback inside the container is only Executor itself, so outbound
        # plain-HTTP loopback URLs have nothing legitimate to reach.
        EXECUTOR_URL_ALLOW_LOOPBACK_HTTP = "false";
      } // cfg.environment // {
        BETTER_AUTH_URL = "https://${host}";
      };
      environmentFiles = cfg.environmentFiles;
      extraOptions = [
        "--dns=100.100.100.100"
        # As upstream runs it; the image brings its own HEALTHCHECK on /health.
        "--init"
        # Give the embedded database time to finish its commits on stop.
        "--stop-timeout=30"
      ];
    };
    # Executor can exit cleanly when its runtime is told to stop, and
    # oci-containers only restarts on failure.
    systemd.services.docker-executor.serviceConfig.Restart = lib.mkForce "always";

    networking.firewall.allowedTCPPorts = [ 80 443 ];

    services.nginx.virtualHosts."${host}" = {
      useACMEHost = "${config.my.server.location}.${config.my.domain}";
      addSSL = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString cfg.port}";
        proxyWebsockets = true;
        recommendedProxySettings = true;
      };
    };
  };
}
