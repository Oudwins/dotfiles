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
  reviewLog = "${dataDir}/beets-review.log";
  slskdEnv = config.sops.secrets."slskd/env_file".path or "/etc/slskd.env";
  slskdPort = "5030";

  tubifarry = pkgs.fetchurl {
    url = "https://github.com/TypNull/Tubifarry/releases/download/v2.4.0/Tubifarry-v2.4.0.net8.0.zip";
    hash = "sha256-D7CxyWyVExGkFNq+kzz/4yH0qRa3MrtHsr7XuQ+5YcI=";
  };

  beets = (pkgs.formats.yaml { }).generate "beets.yaml" {
    directory = music;
    plugins = [
      "musicbrainz"
      "fetchart"
      "embedart"
    ];
    import = {
      copy = false;
      remux_mp3_in_wav = false;
      write = true;
      quiet = true;
      quiet_fallback = "skip";
      resume = false;
      duplicate_action = "keep";
      log = reviewLog;
    };
  };

  tag = pkgs.writeShellApplication {
    name = "music-tag";
    runtimeInputs = [
      pkgs.beets
      pkgs.findutils
      pkgs.util-linux
    ];
    text = ''
      export BEETSDIR="${dataDir}/beets"
      case "''${lidarr_eventtype:-}" in
        Test) exit 0 ;;
        AlbumDownload)
          IFS='|' read -ra tracks <<< "''${lidarr_addedtrackpaths:?}"
          album=''${tracks[0]%/*}
          # Find the common album directory for multi-disc releases.
          for track in "''${tracks[@]}"; do
            while [[ "$track" != "$album/"* && "$album" == */* ]]; do
              album=''${album%/*}
            done
          done
          if [[ "$album" == "''${lidarr_artist_path:?}/"* && -n "''${lidarr_albumrelease_mbid:-}" ]]; then
            tracks=("$album")
            set -- --flat --search-id "$lidarr_albumrelease_mbid" "$album"
          else
            set -- --singletons "''${tracks[@]}"
          fi
          # An in-place write to a hard link also changes the torrent being seeded.
          if [[ -n $(find "''${tracks[@]}" -type f -links +1 -print -quit) ]]; then
            printf 'skip %s\n' "''${tracks[@]}" >> "${reviewLog}"
            exit 0
          fi ;;
        *) exit 0 ;;
      esac
      exec flock "${dataDir}/beets.lock" beet -c ${beets} import "$@"
    '';
  };
in
{
  systemd.tmpfiles.rules = [
    "d ${music}/Albums 0775 ${user} ${group} -"
    "d ${dataDir}/beets 0700 ${user} ${group} -"
    "d /var/lib/slskd 0700 torrenter ${group} -"
    "d ${downloads} 2770 torrenter ${group} -"
    # MusicGrabber copies completed files. Keep staging copies for import retries.
    "d ${downloads}/complete 2770 torrenter ${group} 14d"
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
      environmentFiles = [ slskdEnv ];
      environment = {
        SLSKD_HTTP_PORT = slskdPort;
        SLSKD_DOWNLOADS_DIR = "${downloads}/complete";
        SLSKD_INCOMPLETE_DIR = "${downloads}/incomplete";
        SLSKD_UMASK = "0002";
        SLSKD_NO_HTTPS = "true";
        SLSKD_NO_VERSION_CHECK = "true";
      };
    };
  };
  systemd.services.slskd.unitConfig.ConditionPathExists = slskdEnv;

  # Tubifarry's updater expects writable files. Restore the pin on every start.
  systemd.services.lidarr.preStart = ''
    dir="${dataDir}/plugins/TypNull/Tubifarry"
    mkdir -p "$dir"
    ${pkgs.unzip}/bin/unzip -oq ${tubifarry} -d "$dir"
  '';

  environment.systemPackages = [ tag ];
  systemd.services.lidarr-music = {
    description = "Register Beets and Tubifarry providers in Lidarr";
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
      EnvironmentFile = "-${slskdEnv}";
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
            (.fields[] | select(.name == "path")).value = "/run/current-system/sw/bin/music-tag"
          else
            if $impl == "SlskdClient" then .enable = true else . end |
            (.fields[] | select(.name == "baseUrl")).value = "http://127.0.0.1:${slskdPort}" |
            (.fields[] | select(.name == "apiKey")).value = env.SLSKD_API_KEY
          end' | api "$type" --data-binary @- >/dev/null
      }

      # Only set defaults for a new library.
      roots=$(api rootfolder --retry-connrefused --retry 5)
      if jq -e 'length == 0' <<< "$roots" >/dev/null; then
        # Lidarr's default naming templates keep each release in its own folder for Beets.
        naming=$(api config/naming)
        jq '.renameTracks = true' <<< "$naming" |
          api "config/naming/$(jq -r '.id' <<< "$naming")" -X PUT --data-binary @- >/dev/null
        jq -n --arg path "${music}/Albums" \
          --argjson quality "$(api qualityprofile | jq '.[0].id')" \
          --argjson metadata "$(api metadataprofile | jq '.[0].id')" \
          '{name:"Albums", path:$path, defaultQualityProfileId:$quality, defaultMetadataProfileId:$metadata}' |
          api rootfolder --data-binary @- >/dev/null
      fi
      register notification CustomScript Beets
      if [[ -n "''${SLSKD_API_KEY:-}" ]]; then
        register downloadclient SlskdClient Soulseek
        register indexer SlskdIndexer Soulseek
      fi
    '';
  };
}
