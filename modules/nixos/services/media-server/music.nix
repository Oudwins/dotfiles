{
  config,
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

  # Share Transmission's VPN namespace. Only local clients need the API.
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

  # Install Tubifarry if missing and preserve its own updates across restarts.
  systemd.services.lidarr.preStart = ''
    dir="${dataDir}/plugins/TypNull/Tubifarry"
    if [[ ! -f "$dir/Lidarr.Plugin.Tubifarry.dll" ]]; then
      mkdir -p "$dir"
      ${pkgs.unzip}/bin/unzip -oq ${tubifarry} -d "$dir"
    fi
  '';

  systemd.services.lidarr-music = {
    description = "Register Soulbeet and Tubifarry providers in Lidarr";
    wantedBy = [ "multi-user.target" ];
    after = [
      "lidarr.service"
      "slskd.service"
    ];
    requires = [ "lidarr.service" ];
    path = [
      pkgs.curl
      pkgs.jq
    ];
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = group;
      EnvironmentFile = slskdKey;
      Restart = "on-failure";
      RestartSec = 20;
    };
    script = ''
      set -euo pipefail
      api() {
        curl -fsS -H @<(sed -n 's/.*<ApiKey>\(.*\)<\/ApiKey>.*/X-Api-Key: \1/p' "${dataDir}/config.xml") \
          -H 'Content-Type: application/json' "http://127.0.0.1:${toString lidarr.settings.server.port}/api/v1/$1" "''${@:2}"
      }

      # Seed missing providers from the installed schemas. Preserve subsequent UI edits.
      register() {
        local type=$1 implementation=$2 name=$3
        if api "$type" | jq -e --arg name "$name" 'any(.[]; .name == $name)' >/dev/null; then
          return
        fi
        api "$type/schema" | jq -e --arg impl "$implementation" --arg name "$name" '
          .[] | select(.implementation == $impl) | .name = $name |
          if $impl == "CustomScript" then
            .onReleaseImport = true | .onUpgrade = true |
            (.fields[] | select(.name == "path")).value = "/run/current-system/sw/bin/lidarr-soulbeet"
          else
            if $impl == "SlskdClient" then .enable = true else . end |
            (.fields[] | select(.name == "baseUrl")).value = "http://127.0.0.1:${slskdPort}" |
            (.fields[] | select(.name == "apiKey")).value = env.SLSKD_API_KEY
          end' | api "$type" --data-binary @- >/dev/null
      }

      # Only set defaults for a new library.
      roots=$(api rootfolder --retry-connrefused --retry 5)
      if jq -e 'length == 0' <<< "$roots" >/dev/null; then
        # Lidarr's default naming templates keep each release in its own folder for Soulbeet.
        naming=$(api config/naming)
        jq '.renameTracks = true' <<< "$naming" |
          api "config/naming/$(jq -r '.id' <<< "$naming")" -X PUT --data-binary @- >/dev/null
        jq -n --arg path "${music}/Albums" \
          --argjson quality "$(api qualityprofile | jq '.[0].id')" \
          --argjson metadata "$(api metadataprofile | jq '.[0].id')" \
          '{name:"Albums", path:$path, defaultQualityProfileId:$quality, defaultMetadataProfileId:$metadata}' |
          api rootfolder --data-binary @- >/dev/null
      fi
      register notification CustomScript Soulbeet
      register downloadclient SlskdClient Soulseek
      register indexer SlskdIndexer Soulseek
    '';
  };
}
