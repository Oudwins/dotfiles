{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config.services) lidarr navidrome;
  inherit (config.virtualisation.oci-containers.containers) slskd soulbeet;
  inherit (lidarr) user group;
  music = navidrome.settings.MusicFolder;
  imports = "${config.my.services.baseDataDir}/media/music-imports";
  inherit (config.my.navidrome) usersFile;
  completed = slskd.environment.SLSKD_DOWNLOADS_DIR;
  host = "${config.my.services.media.soulbeet.subdomain}.${config.my.server.location}.${config.my.domain}";
  sso = config.my.sso.enabledFor "soulbeet";
  port = "8791";
  musicbrainz = {
    addr = "127.0.0.1";
    port = 8792;
  };
  musicbrainzHost = "${musicbrainz.addr}:${toString musicbrainz.port}";
  state = "/var/lib/soulbeet";
  adminPassword = "admin-password:${config.sops.secrets."soulbeet/admin_password".path}";
  queue = "/var/lib/soulbeet-queue";
  # The browser still passes SSO for /oauth/authorize and the consent form.
  clientRoutes = map (path: "= ${path}") [
    "/mcp"
    "/.well-known/oauth-protected-resource"
    "/.well-known/oauth-protected-resource/mcp"
    "/.well-known/oauth-authorization-server"
    "/oauth/register"
    "/oauth/token"
    "/oauth/revoke"
  ];
  proxyHeaders = ''
    proxy_set_header Host $host;
    proxy_set_header Forwarded "";
    proxy_set_header X-Forwarded-Host $host;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_buffering off;
    proxy_read_timeout 1h;
  '';
  overlay = (pkgs.formats.yaml { }).generate "soulbeet.yaml" {
    musicbrainz = {
      host = musicbrainzHost;
      https = false;
    };
    import = {
      remux_mp3_in_wav = false;
      duplicate_action = "skip";
    };
  };
  # Soulbeet 1.0.1 reads application defaults until the first settings write.
  # Preserve the defaults that differ from SQLite's when creating that row.
  seedSettings = ''
    INSERT INTO user_settings (
      user_id, archival_upgrade_mode, last_search_type, discovery_enabled,
      discovery_skip_live_recordings, external_rating_sync_enabled,
      discovery_track_count, discovery_lifetime_days, discovery_playlist_name
    )
    SELECT id, 'off', 'album', 1, 1, 0,
      '{"Conservative":10,"Balanced":10,"Adventurous":10}',
      '{"Conservative":7,"Balanced":7,"Adventurous":7}',
      '{"Conservative":"Comfort Zone","Balanced":"Fresh Picks","Adventurous":"Deep Cuts"}'
    FROM users WHERE NOT EXISTS (SELECT 1 FROM user_settings WHERE user_id = users.id)
  '';
  qualitySettings = pkgs.writeText "soulbeet-quality.sql" ''
    BEGIN IMMEDIATE;
    UPDATE user_settings SET archival_upgrade_mode = 'off' WHERE archival_upgrade_mode != 'off';
    ${seedSettings};
    DROP TRIGGER IF EXISTS nix_listener_quality;
    CREATE TRIGGER nix_listener_quality AFTER INSERT ON users BEGIN
      ${seedSettings} AND id = NEW.id;
    END;
    COMMIT;
  '';
in
{
  sops.secrets."soulbeet/admin_password" = { };

  systemd.tmpfiles.rules = [
    "d ${state} 0700 ${user} ${group} -"
    "d ${queue} 0700 ${user} ${group} -"
    "d ${imports} 2750 ${user} ${group} -"
    # Provisioning creates folders as Navidrome. Soulbeet writes as Lidarr.
    "a+ ${imports} - - - - u:${navidrome.user}:rwx,d:u:${user}:rwx,d:u:${navidrome.user}:r-x"
    # Lets `just add-music` reach this user's own listener folder.
    "a+ ${imports} - - - - u:${config.my.username}:--x"
    # Docker uses a numeric UID. The host's media group has a dynamic GID.
    "a+ ${music} - - - - u:${user}:rwx"
    "a+ ${completed} - - - - u:${user}:rwx,d:u:${user}:rwx"
    "a+ ${slskd.environment.SLSKD_INCOMPLETE_DIR} - - - - d:u:${user}:rwx"
  ];

  # Imports have the same absolute paths in both services, outside Library 1.
  systemd.services.navidrome.serviceConfig.BindReadOnlyPaths = [ "${imports}:/listeners" ];

  # Soulbeet and each Beets process otherwise pace MusicBrainz independently.
  services.nginx.commonHttpConfig = ''
    limit_req_zone $server_name zone=musicbrainz_requests:1m rate=50r/m;
  '';
  services.nginx.proxyCachePath.musicbrainz = {
    enable = true;
    keysZoneName = "musicbrainz";
    inactive = "1d";
    maxSize = "256m";
  };
  services.nginx.virtualHosts."musicbrainz.localhost" = {
    listen = [ musicbrainz ];
    extraConfig = "access_log off;";
    locations."/".return = "404";
    locations."/ws/2/" = {
      proxyPass = "https://$musicbrainz_host";
      extraConfig = ''
        limit_except GET { deny all; }
        # A burst of five waits at most six seconds of Beets' ten-second timeout.
        limit_req zone=musicbrainz_requests burst=5;

        # Use Tailscale DNS at request time so an outage can't block nginx startup.
        resolver 100.100.100.100 ipv6=off;
        set $musicbrainz_host musicbrainz.org;
        proxy_ssl_server_name on;
        proxy_ssl_verify on;
        proxy_ssl_verify_depth 3;
        proxy_ssl_trusted_certificate ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt;
        proxy_next_upstream off;

        # Only public metadata, with separate cache entries for JSON and XML.
        proxy_pass_request_headers off;
        proxy_set_header User-Agent $http_user_agent;
        proxy_set_header Accept $http_accept;
        proxy_cache musicbrainz;
        proxy_cache_key "$request_uri|$http_accept";
        proxy_cache_lock on;
        proxy_ignore_headers X-Accel-Expires Expires Cache-Control;
        proxy_cache_valid 200 1d;
      '';
    };
  };

  virtualisation.oci-containers.containers.soulbeet = {
    image = "docccccc/soulbeet:1.0.1-full";
    serviceName = "soulbeet";
    user = "${toString config.users.users.${user}.uid}:${toString config.ids.gids.lidarr}";
    extraOptions = [ "--network=host" ];
    volumes = [
      "${state}:/data"
      "${music}:/music"
      "${imports}:/listeners"
      "${completed}:/downloads"
      "${overlay}:/config/overlay.yaml:ro"
    ];
    environmentFiles = [ config.sops.templates."slskd-api.env".path ];
    environment = {
      IP = "127.0.0.1";
      PORT = port;
      MCP = "on";
      REGISTRATION = "navidrome";
      MUSICBRAINZ_HOST = musicbrainzHost;
      SLSKD_URL = "http://127.0.0.1:${slskd.environment.SLSKD_HTTP_PORT}";
      TRUST_PROXY_HEADERS = "false";
      NAVIDROME_URL = "http://127.0.0.1:${toString navidrome.settings.Port}";
      NAVIDROME_MUSIC_PATH = "/music";
      BEETS_CONFIG_OVERLAY = "/config/overlay.yaml";
    }
    // lib.optionalAttrs sso { PUBLIC_URL = "https://${host}"; };
  };

  # Seed accounts and library access before Soulbeet handles first sign-ins.
  systemd.services.navidrome-soulbeet = {
    description = "Provision Navidrome accounts and shared music libraries";
    after = [ "navidrome.service" ];
    requires = [ "navidrome.service" ];
    path = [
      navidrome.finalPackage
      pkgs.util-linux
    ];
    environment = {
      inherit (soulbeet.environment) NAVIDROME_URL;
      ND_DATAFOLDER = config.systemd.services.navidrome.serviceConfig.WorkingDirectory;
      ND_MUSICFOLDER = music;
      IMPORTS_ROOT = imports;
      SHELL = pkgs.runtimeShell;
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = navidrome.user;
      Group = navidrome.group;
      LoadCredential = [ adminPassword ] ++ lib.optional (usersFile != null) "users:${usersFile}";
      ExecStart = "${pkgs.soulbeet-tag}/bin/soulbeet-tag navidrome";
      # `just add-music` uploads here over SSH. tmpfiles refuses to follow the
      # change of owner below the imports folder. Hosts without this listener fail harmlessly.
      ExecStartPost = "-${pkgs.acl}/bin/setfacl -m u:${config.my.username}:rwx,d:u:${config.my.username}:rwx ${imports}/${config.my.username}";
    };
  };

  systemd.services.navidrome-lyrics = {
    description = "Configure and enable the Navidrome lyrics plugin";
    # Rerun on every Navidrome start, even if listener provisioning fails.
    wantedBy = [ "navidrome.service" ];
    partOf = [ "navidrome.service" ];
    wants = [ "navidrome-soulbeet.service" ];
    after = [
      "navidrome.service"
      "navidrome-soulbeet.service"
    ];
    environment = {
      inherit (soulbeet.environment) NAVIDROME_URL;
      LYRICS_PLUGIN = "${navidrome.settings.Plugins.Folder}/${pkgs.nd-lyrics.pname}.ndp";
      LYRICS_CONFIG = "${pkgs.nd-lyrics}/share/config.json";
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      DynamicUser = true;
      LoadCredential = adminPassword;
      ExecStart = "${pkgs.soulbeet-tag}/bin/soulbeet-tag lyrics";
    };
  };

  systemd.services.soulbeet = {
    requires = [ "navidrome-soulbeet.service" ];
    after = [
      "nginx.service"
      "navidrome-soulbeet.service"
      "slskd.service"
    ];
    serviceConfig = {
      LoadCredential = adminPassword;
      # Wait for the OCI module to remove any stale container before opening
      # the database as its owner.
      ExecStartPre = lib.mkAfter [
        "${pkgs.util-linux}/bin/setpriv --reuid=${user} --regid=${group} --clear-groups ${pkgs.sqlite}/bin/sqlite3 -bail ${state}/soulbeet.db '.read ${qualitySettings}'"
      ];
    };
    preStart = ''
      set -euo pipefail
      umask 077
      # Use the same database with no external network or published ports until
      # the seeded account is secured. A failed first run must be retried.
      if [[ ! -s ${state}/soulbeet.db || ! -f ${state}/.admin-initialized ]]; then
        setup=$(docker run --rm -d --network=none --user ${soulbeet.user} \
          --volume ${state}:/data --tmpfs /music --tmpfs /listeners --tmpfs /downloads \
          --volume ${pkgs.soulbeet-tag}/bin/soulbeet-tag:/init-admin:ro \
          --env IP=127.0.0.1 --env PORT=${port} ${soulbeet.image})
        trap 'docker rm -f "$setup" >/dev/null' EXIT
        docker exec -i "$setup" /init-admin init-admin "http://127.0.0.1:${port}" \
          < "$CREDENTIALS_DIRECTORY/admin-password"
        docker stop "$setup" >/dev/null
        trap - EXIT
        install -m 0600 /dev/null ${state}/.admin-initialized
      fi
    '';
  };

  # Never block Lidarr on a scan or an outstanding review. Publish each event atomically.
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "lidarr-soulbeet";
      runtimeInputs = [ pkgs.jq ];
      text = ''
        [[ "''${lidarr_eventtype:-}" == AlbumDownload ]] || exit 0
        event=$(mktemp "${queue}/event.XXXXXXXX")
        jq -n '{
          artist: env.lidarr_artist_path,
          release: env.lidarr_albumrelease_mbid,
          added: (env.lidarr_addedtrackpaths | split("|")),
          deleted: ((env.lidarr_deletedpaths // "") | split("|"))
        }' > "$event"
        mv "$event" "$event.json"
      '';
    })
  ];

  systemd.timers.soulbeet-import = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitInactiveSec = "1h";
    };
  };
  systemd.services.soulbeet-import = {
    description = "Submit Lidarr albums to Soulbeet for in-place tagging";
    after = [ "soulbeet.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = group;
      WorkingDirectory = queue;
      LoadCredential = adminPassword;
      ExecStart = "${pkgs.soulbeet-tag}/bin/soulbeet-tag";
    };
    environment = {
      MUSIC_ROOT = music;
      SOULBEET_URL = "http://127.0.0.1:${port}";
      inherit (soulbeet.environment) NAVIDROME_URL;
    };
  };

  my.sso.proxy.${host} = lib.mkIf sso {
    service = "soulbeet";
    skipLocations = clientRoutes;
  };
  services.nginx.virtualHosts.${host} = lib.mkIf sso {
    useACMEHost = "${config.my.server.location}.${config.my.domain}";
    forceSSL = true;
    locations = {
      "/" = {
        proxyPass = "http://127.0.0.1:${port}";
        proxyWebsockets = true;
        extraConfig = proxyHeaders;
      };
    }
    // lib.genAttrs clientRoutes (_: {
      extraConfig = proxyHeaders;
    });
  };
  my.dashboard.services.soulbeet = lib.mkIf sso {
    label = "Soulbeet";
    description = "Import playlists and review tags";
    url = "https://${host}";
    category = "management";
    icon = "mdi-music-note-plus";
  };
}
