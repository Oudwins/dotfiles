{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config.services) lidarr;
  inherit (lidarr) user group dataDir;
  music = config.services.navidrome.settings.MusicFolder;
  downloads = "${config.my.services.baseDataDir}/media/soulseek";
  slskdKey = config.sops.templates."slskd-api.env".path;
  slskdPort = "5030";
  slskdHost = "${config.my.services.media.slskd.subdomain}.${config.my.server.location}.${config.my.domain}";
  sso = config.my.sso.enabledFor "slskd";

  tubifarry = pkgs.fetchurl {
    url = "https://github.com/TypNull/Tubifarry/releases/download/v2.4.0/Tubifarry-v2.4.0.net8.0.zip";
    hash = "sha256-D7CxyWyVExGkFNq+kzz/4yH0qRa3MrtHsr7XuQ+5YcI=";
  };
in
{
  sops.secrets = {
    "soulseek/username" = { };
    "soulseek/password" = { };
    "slskd/web_password" = { };
    "slskd/api_key" = { };
  };
  sops.templates = {
    "slskd.env" = {
      restartUnits = [ "slskd.service" ];
      content = ''
        SLSKD_SLSK_USERNAME=${config.sops.placeholder."soulseek/username"}
        SLSKD_SLSK_PASSWORD=${config.sops.placeholder."soulseek/password"}
        SLSKD_PASSWORD=${config.sops.placeholder."slskd/web_password"}
      '';
    };
    # Lidarr and Soulbeet need only the API key.
    "slskd-api.env" = {
      restartUnits = [
        "slskd.service"
        "soulbeet.service"
      ];
      content = "SLSKD_API_KEY=${config.sops.placeholder."slskd/api_key"}";
    };
  };

  systemd.tmpfiles.rules = [
    "d ${music}/Albums 2775 ${user} ${group} -"
    "d /var/lib/slskd 0700 torrenter ${group} -"
    "d ${downloads} 2770 torrenter ${group} -"
    "d ${downloads}/complete 2770 torrenter ${group} -"
    "d ${downloads}/incomplete 2770 torrenter ${group} -"
  ];

  # Restore: sudo backups restore music --target <new directory>
  my.resticBackup.music = {
    enable = true;
    healthchecks.enable = true;
    extraConfig = {
      paths = [
        music
        # Playlists imported through Soulbeet, kept outside the library.
        "${config.my.services.baseDataDir}/media/music-imports"
      ];
      # Large and rarely changes.
      timerConfig = {
        OnCalendar = "weekly";
        Persistent = true;
      };
      pruneOpts = [
        "--keep-weekly 4"
        "--keep-monthly 3"
      ];
    };
  };

  # Share Transmission's VPN namespace. Keep direct access on loopback.
  virtualisation.oci-containers.containers = {
    gluetun.ports = [ "127.0.0.1:${slskdPort}:${slskdPort}" ];
    slskd = {
      image = "slskd/slskd:0.26.2";
      serviceName = "slskd";
      dependsOn = [ "gluetun" ];
      extraOptions = [ "--network=container:gluetun" ];
      user = config.virtualisation.oci-containers.containers.transmission_media.user;
      volumes = [
        "/var/lib/slskd:/app"
        "${downloads}:${downloads}"
      ];
      environmentFiles = [
        config.sops.templates."slskd.env".path
        slskdKey
      ];
      environment = {
        SLSKD_USERNAME = "admin";
        SLSKD_HTTP_PORT = slskdPort;
        SLSKD_DOWNLOADS_DIR = "${downloads}/complete";
        SLSKD_INCOMPLETE_DIR = "${downloads}/incomplete";
        SLSKD_UMASK = "0002";
        SLSKD_NO_HTTPS = "true";
        SLSKD_NO_VERSION_CHECK = "true";
      };
    };
  };

  # Gluetun's network namespace may still be starting when Docker runs slskd.
  systemd.services.slskd.serviceConfig.RestartSec = 5;

  my.sso.proxy.${slskdHost} = lib.mkIf sso { service = "slskd"; };
  services.nginx.virtualHosts.${slskdHost} = lib.mkIf sso {
    useACMEHost = "${config.my.server.location}.${config.my.domain}";
    forceSSL = true;
    # SignalR puts session tokens in URLs, including failed reconnects.
    extraConfig = ''
      access_log off;
      error_log /dev/null;
    '';
    locations."/" = {
      proxyPass = "http://127.0.0.1:${slskdPort}";
      proxyWebsockets = true;
    };
  };
  my.dashboard.services.slskd = lib.mkIf sso {
    label = "Soulseek";
    description = "slskd downloads and transfers";
    url = "https://${slskdHost}/downloads";
    category = "management";
    icon = "slskd";
  };

  # Install Tubifarry if missing and preserve its own updates across restarts.
  systemd.services.lidarr.preStart = ''
    dir="${dataDir}/plugins/TypNull/Tubifarry"
    if [[ ! -f "$dir/Lidarr.Plugin.Tubifarry.dll" ]]; then
      mkdir -p "$dir"
      ${pkgs.unzip}/bin/unzip -oq ${tubifarry} -d "$dir"
    fi
  '';

  systemd.services.lidarr-music = {
    description = "Configure Lidarr quality, tagging and music providers";
    wantedBy = [ "multi-user.target" ];
    after = [
      # A slow Soulseek login shouldn't hold up boot.
      "multi-user.target"
      "lidarr.service"
      "slskd.service"
    ];
    requires = [ "lidarr.service" ];
    environment = {
      LIDARR_CONFIG = "${dataDir}/config.xml";
      LIDARR_URL = "http://127.0.0.1:${toString lidarr.settings.server.port}";
      LIDARR_QUALITY = builtins.toJSON {
        preferred = [
          "MP3-320"
          "MP3-VBR-V0"
          "AAC-256"
          "AAC-320"
          "AAC-VBR"
          # Lidarr also classifies Opus by these Vorbis bitrate tiers.
          "OGG Vorbis Q6"
          "OGG Vorbis Q7"
          "OGG Vorbis Q8"
          "OGG Vorbis Q9"
          "OGG Vorbis Q10"
        ];
        fallback = [
          "FLAC"
          "ALAC"
        ];
      };
      SLSKD_URL = "http://127.0.0.1:${slskdPort}";
      MUSIC_ROOT = music;
    };
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = group;
      EnvironmentFile = slskdKey;
      ExecStart = "${pkgs.soulbeet-tag}/bin/soulbeet-tag lidarr";
      Restart = "on-failure";
      RestartSec = 20;
    };
  };
}
