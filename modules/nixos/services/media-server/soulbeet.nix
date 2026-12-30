{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config.services) lidarr navidrome;
  inherit (config.virtualisation.oci-containers.containers) slskd;
  inherit (lidarr) user group;
  music = navidrome.settings.MusicFolder;
  completed = slskd.environment.SLSKD_DOWNLOADS_DIR;
  host = "${config.my.services.media.soulbeet.subdomain}.${config.my.server.location}.${config.my.domain}";
  sso = config.my.sso.enabledFor "soulbeet";
  port = "8791";
  credentials = config.sops.secrets."soulbeet/login".path or "/etc/soulbeet.json";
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
    import = {
      remux_mp3_in_wav = false;
      duplicate_action = "skip";
    };
    # Override every path rule in the pinned image, including multi-disc compilations.
    paths = {
      "comp:true disctotal:2.." = "Imports/Compilations/$album%aunique{}/Disc $disc/$track $title";
      comp = "Imports/Compilations/$album%aunique{}/$track $title";
      "disctotal:2.." = "Imports/$albumartist/$album%aunique{}/Disc $disc/$track $title";
      default = "Imports/$albumartist/$album%aunique{}/$track $title";
      singleton = "Imports/$artist/%if{$album,$album%aunique{},Non-Album}/$title";
    };
  };
in
{
  systemd.tmpfiles.rules = [
    "d /var/lib/soulbeet 0700 ${user} ${group} -"
    "d ${queue} 0700 ${user} ${group} -"
    "d ${music}/Imports 2775 ${user} ${group} -"
    # Docker uses a numeric UID. The host's media group has a dynamic GID.
    "a+ ${music} - - - - u:${user}:rwx"
    "a+ ${completed} - - - - u:${user}:rwx,d:u:${user}:rwx"
    "a+ ${slskd.environment.SLSKD_INCOMPLETE_DIR} - - - - d:u:${user}:rwx"
  ];

  virtualisation.oci-containers.containers.soulbeet = {
    image = "docccccc/soulbeet:1.0.1-full";
    serviceName = "soulbeet";
    user = "${toString config.users.users.${user}.uid}:${toString config.ids.gids.lidarr}";
    extraOptions = [ "--network=host" ];
    volumes = [
      "/var/lib/soulbeet:/data"
      "${music}:/music"
      "${completed}:/downloads"
      "${overlay}:/config/overlay.yaml:ro"
    ];
    environmentFiles = [ "/run/soulbeet/slskd.env" ];
    environment = {
      IP = "127.0.0.1";
      PORT = port;
      MCP = "on";
      REGISTRATION = "admin";
      TRUST_PROXY_HEADERS = "false";
      NAVIDROME_URL = "http://127.0.0.1:${toString navidrome.settings.Port}";
      NAVIDROME_MUSIC_PATH = "/music";
      BEETS_CONFIG_OVERLAY = "/config/overlay.yaml";
    }
    // lib.optionalAttrs sso { PUBLIC_URL = "https://${host}"; };
  };

  systemd.services.soulbeet = {
    after = [
      "navidrome.service"
      "slskd.service"
    ];
    serviceConfig = {
      RuntimeDirectory = "soulbeet";
      RuntimeDirectoryMode = "0700";
      EnvironmentFile = map (path: "-${path}") slskd.environmentFiles;
    };
    # Keep the Soulseek password and slskd web credentials out of the container.
    preStart = ''
      umask 077
      {
        if [[ -n "''${SLSKD_API_KEY:-}" ]]; then
          printf 'SLSKD_URL=http://127.0.0.1:${slskd.environment.SLSKD_HTTP_PORT}\nSLSKD_API_KEY=%s\n' "$SLSKD_API_KEY"
        fi
      } > /run/soulbeet/slskd.env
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
      OnUnitInactiveSec = "1min";
    };
  };
  systemd.services.soulbeet-import = {
    description = "Submit Lidarr albums to Soulbeet for in-place tagging";
    after = [ "soulbeet.service" ];
    unitConfig.ConditionPathExists = credentials;
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = group;
      WorkingDirectory = queue;
      LoadCredential = "login:${credentials}";
      ExecStart = "${pkgs.soulbeet-tag}/bin/soulbeet-tag";
    };
    environment = {
      MUSIC_ROOT = music;
      SOULBEET_URL = "http://127.0.0.1:${port}";
      inherit (config.virtualisation.oci-containers.containers.soulbeet.environment) NAVIDROME_URL;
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
