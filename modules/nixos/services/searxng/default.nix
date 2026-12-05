# SearXNG, a metasearch engine, for this host's services only: it listens on
# loopback, so it has no rate limiter, and it answers in JSON, the format
# clients such as Hermes and Firecrawl query.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.searxng;
  settings = (pkgs.formats.yaml { }).generate "searxng-settings.yml" (
    {
      use_default_settings = true;
      server = {
        limiter = false;
        image_proxy = false;
        public_instance = false;
      };
      search.formats = [
        "html"
        "json"
      ];
    }
    // lib.optionalAttrs (cfg.proxy != null) { outgoing.proxies."all://" = [ cfg.proxy ]; }
  );
  envFile = "${cfg.dataDir}/searxng.env";
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/services/containers") ];

  options.services.searxng = {
    enable = lib.mkEnableOption "SearXNG on loopback";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8888;
      description = "Loopback port SearXNG listens on.";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/searxng";
      description = "Directory for SearXNG's generated secret key.";
    };

    proxy = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "HTTP proxy, as the container reaches it, that searches go out through.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [ "d ${cfg.dataDir} 0700 root root - -" ];

    # SearXNG wants a secret key; one generated on first start does.
    systemd.services.searxng.preStart = ''
      if [ ! -s ${envFile} ]; then
        umask 077
        echo "SEARXNG_SECRET=$(${pkgs.openssl}/bin/openssl rand -hex 32)" > ${envFile}
      fi
    '';

    virtualisation.oci-containers.containers.searxng = {
      image = "docker.io/searxng/searxng@sha256:d33fb80abb0cfc1fcb131d2d6eb85f9de0db11c6b0c37b173f2131611cc5566e";
      autoStart = true;
      serviceName = "searxng";
      ports = [ "127.0.0.1:${toString cfg.port}:8080" ];
      environmentFiles = [ envFile ];
      volumes = [ "${settings}:/etc/searxng/settings.yml:ro" ];
    };
  };
}
