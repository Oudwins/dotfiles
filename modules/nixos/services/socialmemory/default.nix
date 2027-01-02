# socialmemory: the server its phone app syncs with. Its flake provides the web
# server and API. This hosts what that needs: a PostgreSQL of its own, as
# PowerSync needs server-wide replication settings, and PowerSync, which syncs
# the phones. Both containers share the host network, as PowerSync has to reach
# the web server on loopback. PowerSync always listens on every interface: the
# firewall keeps it off the LAN, and the tailnet may use it anyway.
{
  config,
  configLib,
  inputs,
  pkgs,
  ...
}:

let
  serviceName = "socialmemory";
  cfg = config.services.socialmemory;
  site = "${config.my.server.location}.${config.my.domain}";
  host = "${config.my.services.socialmemory.subdomain}.${site}";
  syncHost = "${config.my.services.socialmemorySync.subdomain}.${site}";

  docker = config.virtualisation.oci-containers.backend;
  dockerBin = "${pkgs.${docker}}/bin/${docker}";
  dbPort = 5433;
  dbUnit = "${docker}-socialmemory-postgres.service";
  powersyncPort = 8080;
  # Pinned by the app's flake, which tests against it.
  powersyncImage = inputs.socialmemory.packages.${pkgs.stdenv.hostPlatform.system}.powersync-image;

  secret = name: config.sops.placeholder.${name};
  databaseUrl =
    database:
    "postgresql://${serviceName}:${secret "socialmemory/db-password"}@127.0.0.1:${toString dbPort}/${database}";

  powersyncConfig = pkgs.writeText "socialmemory-powersync.yaml" ''
    replication:
      connections:
        - type: postgresql
          uri: !env PS_DATABASE_URL
          sslmode: disable
    storage:
      type: postgresql
      uri: !env PS_STORAGE_URL
      sslmode: disable
    port: ${toString powersyncPort}
    sync_config:
      path: sync-config.yaml
    client_auth:
      jwks_uri: http://127.0.0.1:${toString cfg.port}/api/auth/jwks
      audience: [socialmemory-powersync]
    healthcheck:
      probes:
        use_http: true
    telemetry:
      disable_telemetry_sharing: true
  '';
in
{
  imports = [
    inputs.socialmemory.nixosModules.default
    ./backup.nix
    (configLib.relativeToRoot "modules/nixos/services/nginx")
    (configLib.relativeToRoot "modules/nixos/services/containers")
  ];

  sops.secrets = {
    # Encrypts the token-signing keys in the database. Changing it stops phones
    # from syncing, and a restored backup needs the one it was made with.
    "socialmemory/auth-secret" = { };
    # Generate it as hex: it goes into connection URLs unescaped. PostgreSQL
    # only reads it when it creates the database.
    "socialmemory/db-password" = { };
    "socialmemory/elevenlabs-api-key" = { };
    # Shared with vela, which stores the recordings (hosts/vela/socialmemory.nix).
    "socialmemory/rustfs-secret-key".sopsFile = configLib.secretFile "sops/shared/socialmemory.yaml";
  };
  sops.templates = {
    "socialmemory.env" = {
      content = ''
        POSTGRES_URL=${databaseUrl serviceName}
        AUTH_SECRET=${secret "socialmemory/auth-secret"}
        ELEVENLABS_API_KEY=${secret "socialmemory/elevenlabs-api-key"}
        STORAGE_ACCESS_KEY_ID=${serviceName}
        STORAGE_SECRET_ACCESS_KEY=${secret "socialmemory/rustfs-secret-key"}
      '';
      restartUnits = [ "socialmemory.service" ];
    };
    "socialmemory-postgres.env".content = ''
      POSTGRES_PASSWORD=${secret "socialmemory/db-password"}
    '';
    "socialmemory-powersync.env".content = ''
      PS_DATABASE_URL=${databaseUrl serviceName}
      PS_STORAGE_URL=${databaseUrl "powersync_storage"}
    '';
  };

  services.socialmemory = {
    enable = true;
    url = "https://${host}";
    powersync.url = "https://${syncHost}";
    environmentFile = config.sops.templates."socialmemory.env".path;
    settings = {
      # Phones upload recordings here directly, so they need the tailnet.
      STORAGE_ENDPOINT = "https://${config.my.services.socialmemory.subdomain}.vela.${config.my.domain}";
      STORAGE_BUCKET = serviceName;
      TRANSCRIPTION_PROVIDER = "elevenlabs";
    };
  };

  virtualisation.oci-containers.containers = {
    socialmemory-postgres = {
      image = "postgres:18.7";
      cmd = [
        "postgres"
        "-c"
        "listen_addresses=127.0.0.1"
        "-c"
        "port=${toString dbPort}"
        "-c"
        "wal_level=logical"
        # Keeps an idle replication slot from filling the disk. PowerSync
        # replaces a slot that fell too far behind, and syncs again.
        "-c"
        "max_slot_wal_keep_size=2GB"
      ];
      environment = {
        POSTGRES_USER = serviceName;
        # Sorting that doesn't change with the image's C library.
        POSTGRES_INITDB_ARGS = "--encoding=UTF8 --locale-provider=builtin --locale=C --builtin-locale=C.UTF-8";
        PGPORT = toString dbPort;
      };
      environmentFiles = [ config.sops.templates."socialmemory-postgres.env".path ];
      volumes = [
        "${config.my.services.baseDataDir}/${serviceName}-postgres:/var/lib/postgresql"
        "${pkgs.writeText "socialmemory-init.sql" ''
          CREATE DATABASE powersync_storage;
        ''}:/docker-entrypoint-initdb.d/init.sql:ro"
      ];
      extraOptions = [ "--network=host" ];
    };

    socialmemory-powersync = {
      image = "${powersyncImage.imageName}:${powersyncImage.imageTag}";
      imageFile = powersyncImage;
      cmd = [
        "start"
        "-r"
        "unified"
      ];
      environment.POWERSYNC_CONFIG_PATH = "/config/config.yaml";
      environmentFiles = [ config.sops.templates."socialmemory-powersync.env".path ];
      volumes = [
        "${powersyncConfig}:/config/config.yaml:ro"
        "${cfg.package}/lib/socialmemory/sync-config.yaml:/config/sync-config.yaml:ro"
      ];
      dependsOn = [ "socialmemory-postgres" ];
      extraOptions = [ "--network=host" ];
    };
  };

  systemd.services = {
    # Started means it accepts connections. While it creates the database it
    # only listens on its socket, so ask over TCP.
    "${docker}-socialmemory-postgres".postStart = ''
      while kill -0 "$MAINPID"; do
        if ${dockerBin} exec socialmemory-postgres pg_isready -q -h 127.0.0.1; then
          exit 0
        fi
        sleep 1
      done
      exit 1
    '';
    socialmemory = {
      wants = [ dbUnit ];
      after = [ dbUnit ];
    };
    # The app's migrations create the publication it replicates.
    "${docker}-socialmemory-powersync" = {
      wants = [ "socialmemory.service" ];
      after = [ "socialmemory.service" ];
    };
  };

  services.nginx.virtualHosts = {
    ${host} = {
      useACMEHost = site;
      forceSSL = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString cfg.port}";
        recommendedProxySettings = true;
      };
    };
    ${syncHost} = {
      useACMEHost = site;
      forceSSL = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString powersyncPort}";
        proxyWebsockets = true;
        recommendedProxySettings = true;
        # Phones hold one streaming response open while they sync.
        extraConfig = ''
          proxy_buffering off;
          proxy_read_timeout 1h;
          proxy_send_timeout 1h;
        '';
      };
    };
  };

  my.dashboard.services.socialmemory = {
    label = "Social Memory";
    description = "People, notes and conversations";
    url = "https://${host}";
    category = "apps";
    icon = "mdi-account-heart";
  };
}
