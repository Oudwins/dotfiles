{ config, lib, ... }:
let
  inherit (config.services) lidarr navidrome;
  inherit (config.virtualisation.oci-containers.containers) slskd;
  music = navidrome.settings.MusicFolder;
  importsDir = "${music}/Imports";
  completed = slskd.environment.SLSKD_DOWNLOADS_DIR;
  host = "${config.my.services.media.musicgrabber.subdomain}.${config.my.server.location}.${config.my.domain}";
  sso = config.my.sso.enabledFor "musicgrabber";
  port = "8791";
  credentials = "/run/musicgrabber/connections.env";
in
{
  systemd.tmpfiles.rules = [
    "d /var/lib/musicgrabber 0700 torrenter ${lidarr.group} -"
    # MusicGrabber sets files to 0666, so restrict traversal at the library root.
    "d ${importsDir} 0750 torrenter ${lidarr.group} -"
  ];

  virtualisation.oci-containers.containers.musicgrabber = {
    image = "g33kphr33k/musicgrabber:4.8.1";
    serviceName = "musicgrabber";
    inherit (slskd) user;
    extraOptions = [
      # Lidarr, Navidrome and the slskd API are on host loopback.
      "--network=host"
      # Large Spotify playlists use Chromium.
      "--shm-size=2g"
    ];
    volumes = [
      "/var/lib/musicgrabber:/data"
      # Keep real paths for M3U entries, including albums already in Lidarr.
      "${music}:${music}:ro"
      "${importsDir}:${importsDir}"
      "${completed}:${completed}:ro"
    ];
    environmentFiles = [ credentials ];
    environment = {
      LISTEN_ADDR = "127.0.0.1";
      LISTEN_PORT = port;
      MUSIC_DIR = importsDir;
      PLAYLISTS_SUBDIR = "Playlists";
      SINGLES_ONLY_MODE = "true";
      DEFAULT_CONVERT_AUDIO = "false";
      YTDLP_AUTO_UPDATE = "false";
      NAVIDROME_URL = "http://127.0.0.1:${toString navidrome.settings.Port}";
      LIDARR_URL = "http://127.0.0.1:${toString lidarr.settings.server.port}";
      SLSKD_URL = "http://127.0.0.1:${slskd.environment.SLSKD_HTTP_PORT}";
      SLSKD_DOWNLOADS_PATH = completed;
    };
  };

  # MusicGrabber uses the slskd web login, not the Soulseek account or API key.
  systemd.services.musicgrabber = {
    after = [ "lidarr-music.service" ];
    serviceConfig = {
      RuntimeDirectory = "musicgrabber";
      RuntimeDirectoryMode = "0700";
      EnvironmentFile = map (path: "-${path}") slskd.environmentFiles;
    };
    preStart = ''
      umask 077
      {
        if [[ -f "${lidarr.dataDir}/config.xml" ]]; then
          sed -n 's/.*<ApiKey>\(.*\)<\/ApiKey>.*/LIDARR_API_KEY=\1/p' "${lidarr.dataDir}/config.xml"
        fi
        if [[ -n "''${SLSKD_USERNAME:-}" && -n "''${SLSKD_PASSWORD:-}" ]]; then
          printf 'SLSKD_USER=%s\nSLSKD_PASS=%s\nSOURCE_SOULSEEK_ENABLED=true\n' "$SLSKD_USERNAME" "$SLSKD_PASSWORD"
        fi
      } > ${credentials}
    '';
  };

  my.sso.proxy.${host} = lib.mkIf sso { service = "musicgrabber"; };
  services.nginx.virtualHosts.${host} = lib.mkIf sso {
    useACMEHost = "${config.my.server.location}.${config.my.domain}";
    forceSSL = true;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${port}";
      extraConfig = ''
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_buffering off;
        proxy_read_timeout 1h;
      '';
    };
  };
  my.dashboard.services.musicgrabber = lib.mkIf sso {
    label = "MusicGrabber";
    description = "Import songs and playlists";
    url = "https://${host}";
    category = "management";
    icon = "mdi-music-note-plus";
  };
}
