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
  inherit (config.my.navidrome) listeners;
  completed = slskd.environment.SLSKD_DOWNLOADS_DIR;
  host = "${config.my.services.media.soulbeet.subdomain}.${config.my.server.location}.${config.my.domain}";
  sso = config.my.sso.enabledFor "soulbeet";
  port = "8791";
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
  sops.secrets = {
    "soulbeet/admin_password" = { };
  }
  // lib.genAttrs (lib.concatMap (id: [
    "navidrome/listeners/${id}/username"
    "navidrome/listeners/${id}/initial_password"
  ]) listeners) (_: { });

  systemd.tmpfiles.rules = [
    "d ${state} 0700 ${user} ${group} -"
    "d ${queue} 0700 ${user} ${group} -"
    "d ${music}/Imports 2775 ${user} ${group} -"
    "d ${imports} 2750 ${user} ${group} -"
    "a+ ${imports} - - - - d:u:${navidrome.user}:r-x"
    # Docker uses a numeric UID. The host's media group has a dynamic GID.
    "a+ ${music} - - - - u:${user}:rwx"
    "a+ ${completed} - - - - u:${user}:rwx,d:u:${user}:rwx"
    "a+ ${slskd.environment.SLSKD_INCOMPLETE_DIR} - - - - d:u:${user}:rwx"
  ];

  # Imports have the same absolute paths in both services, outside Library 1.
  systemd.services.navidrome.serviceConfig.BindReadOnlyPaths = [ "${imports}:/listeners" ];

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
      SLSKD_URL = "http://127.0.0.1:${slskd.environment.SLSKD_HTTP_PORT}";
      TRUST_PROXY_HEADERS = "false";
      NAVIDROME_URL = "http://127.0.0.1:${toString navidrome.settings.Port}";
      NAVIDROME_MUSIC_PATH = "/music";
      BEETS_CONFIG_OVERLAY = "/config/overlay.yaml";
    }
    // lib.optionalAttrs sso { PUBLIC_URL = "https://${host}"; };
  };

  # Soulbeet links accounts on first login when both credentials match.
  systemd.services.navidrome-soulbeet = {
    description = "Provision the Navidrome automation admin for Soulbeet";
    after = [ "navidrome.service" ];
    requires = [ "navidrome.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = navidrome.user;
      Group = navidrome.group;
      LoadCredential = adminPassword;
    };
    environment = {
      ND_DATAFOLDER = config.systemd.services.navidrome.serviceConfig.WorkingDirectory;
      ND_MUSICFOLDER = music;
    };
    path = [
      pkgs.curl
      pkgs.jq
      pkgs.util-linux
    ];
    script = ''
      set -euo pipefail
      url=${soulbeet.environment.NAVIDROME_URL}
      password="$CREDENTIALS_DIRECTORY/admin-password"
      [[ -s "$password" && "$(<"$password")" != admin ]]
      curl -fsS --retry-connrefused --retry 5 "$url/app/" >/dev/null
      users=$(${lib.getExe navidrome.finalPackage} -n user list -f json)
      endpoint=login
      if jq -e 'length == 0' <<< "$users" >/dev/null; then
        endpoint=createAdmin
      elif ! jq -e 'any(.[]; (.username | ascii_downcase) == "admin")' <<< "$users" >/dev/null; then
        # Navidrome requires a terminal and asks for the password twice.
        printf '%s\n' "$(<"$password")" "$(<"$password")" |
          SHELL=${pkgs.runtimeShell} script -qec '${lib.getExe navidrome.finalPackage} -n user create --username admin --admin' --echo never /dev/null >/dev/null
      fi
      # Verify existing accounts without changing their password or privileges.
      jq -n --rawfile password "$password" '{username:"admin", password:($password | rtrimstr("\n"))}' |
        curl -fsS -H 'Content-Type: application/json' --data-binary @- "$url/auth/$endpoint" |
        jq -e '.isAdmin == true' >/dev/null
    '';
  };

  # Soulbeet creates a library on first login and can drop access to Library 1.
  systemd.timers.navidrome-listeners = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "0";
      OnUnitInactiveSec = "1min";
      AccuracySec = "5s";
    };
  };
  systemd.services.navidrome-listeners = {
    description = "Provision Navidrome listeners and share music libraries";
    after = [ "navidrome-soulbeet.service" ];
    requires = [ "navidrome-soulbeet.service" ];
    environment = { inherit (soulbeet.environment) NAVIDROME_URL; };
    serviceConfig = {
      Type = "oneshot";
      User = navidrome.user;
      Group = navidrome.group;
      LoadCredential = [
        adminPassword
      ]
      ++ lib.concatMap (id: [
        "username-${id}:${config.sops.secrets."navidrome/listeners/${id}/username".path}"
        "password-${id}:${config.sops.secrets."navidrome/listeners/${id}/initial_password".path}"
      ]) listeners;
      ExecStart = "${pkgs.soulbeet-tag}/bin/soulbeet-tag listeners";
    };
  };

  systemd.services.soulbeet = {
    requires = [ "navidrome-soulbeet.service" ];
    after = [
      "navidrome-soulbeet.service"
      "slskd.service"
    ];
    serviceConfig = {
      LoadCredential = adminPassword;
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
      OnUnitInactiveSec = "1min";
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
