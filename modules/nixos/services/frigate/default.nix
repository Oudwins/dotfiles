# Frigate NVR for the cameras the host lists in services.frigate.cameras.
# go2rtc pulls each camera once and restreams it on loopback; Frigate records
# and detects from those restreams, and its web UI plays them live through
# go2rtc. Only go2rtc reads the camera passwords, as systemd credentials.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.frigate;
  host = "${config.my.services.frigate.subdomain}.${config.my.server.location}.${config.my.domain}";
  # go2rtc fills ${<camera>_password} from its credential of that name, which
  # holds the URL-encoded password.
  password = name: "\${${name}_password}";
  # Per camera type, the go2rtc sources of the full-resolution stream that is
  # recorded and played live, and of the low-resolution one detection runs on.
  sources = {
    reolink =
      name: camera:
      let
        rtsp =
          stream: "rtsp://${camera.user}:${password name}@${camera.address}:554/h264Preview_01_${stream}";
      in
      {
        # Adds an Opus copy of the audio, which the browser's live view needs.
        record = [
          (rtsp "main")
          "ffmpeg:${name}#audio=opus"
        ];
        detect = rtsp "sub";
      };
  };
  restream = name: "rtsp://127.0.0.1:8554/${name}";
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/services/nginx") ];

  options.services.frigate.cameras = lib.mkOption {
    description = "Cameras to record, by name.";
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          type = lib.mkOption {
            type = lib.types.enum (lib.attrNames sources);
            description = "Camera make, which decides how its streams are pulled.";
          };
          address = lib.mkOption {
            type = lib.types.str;
            description = "IP address or hostname of the camera.";
          };
          user = lib.mkOption {
            type = lib.types.str;
            description = "Camera account go2rtc logs in with.";
          };
          passwordFile = lib.mkOption {
            type = lib.types.path;
            description = "File holding that account's password.";
          };
        };
      }
    );
  };

  config = {
    services.go2rtc = {
      enable = true;
      settings = {
        api.listen = "127.0.0.1:1984";
        rtsp.listen = "127.0.0.1:8554";
        streams = lib.concatMapAttrs (
          name: camera:
          let
            source = sources.${camera.type} name camera;
          in
          {
            ${name} = source.record;
            "${name}_detect" = source.detect;
          }
        ) cfg.cameras;
      };
    };
    systemd.services.go2rtc.serviceConfig = {
      LoadCredential = lib.mapAttrsToList (
        name: camera: "${name}_password:${camera.passwordFile}"
      ) cfg.cameras;
      RuntimeDirectory = "go2rtc";
      RuntimeDirectoryMode = "0700";
      # go2rtc pastes credentials into the URLs as they are, so it gets
      # URL-encoded copies of them. Same config file as nixpkgs' ExecStart.
      ExecStart = lib.mkForce (
        pkgs.writeShellScript "go2rtc" ''
          dir=$RUNTIME_DIRECTORY/credentials
          mkdir -p "$dir"
          shopt -s nullglob
          for file in ''${CREDENTIALS_DIRECTORY:+$CREDENTIALS_DIRECTORY/*}; do
            ${lib.getExe pkgs.jq} -Rr @uri < "$file" > "$dir/''${file##*/}"
          done
          CREDENTIALS_DIRECTORY=$dir exec ${lib.getExe config.services.go2rtc.package} \
            -config ${(pkgs.formats.yaml { }).generate "go2rtc.yaml" config.services.go2rtc.settings}
        ''
      );
    };

    services.frigate = {
      enable = true;
      hostname = host;
      # The iGPU decodes the streams.
      vaapiDriver = "iHD";
      settings = {
        ffmpeg.hwaccel_args = "preset-vaapi";
        # The bundled CPU model; detecting on the low-resolution streams is light work.
        detectors.cpu = {
          type = "cpu";
          num_threads = 2;
        };
        record = {
          enabled = true;
          continuous.days = 14;
          alerts.retain.days = 30;
          detections.retain.days = 30;
        };
        cameras = lib.mapAttrs (name: _: {
          ffmpeg.inputs = [
            {
              path = restream name;
              input_args = "preset-rtsp-restream";
              roles = [ "record" ];
            }
            {
              path = restream "${name}_detect";
              input_args = "preset-rtsp-restream";
              roles = [ "detect" ];
            }
          ];
          # Live view plays the record stream from go2rtc.
          live.streams.Main = name;
        }) cfg.cameras;
      };
    };

    # Frigate keeps its users in its database, so after each start this sets
    # admin's password from sops through the internal API, which treats local
    # requests as admin. Only when the password differs: a change logs out
    # every session.
    sops.secrets."frigate/admin_password".restartUnits = [ "frigate-admin-password.service" ];
    systemd.services.frigate-admin-password = {
      description = "Set Frigate's admin password";
      after = [ "frigate.service" ];
      partOf = [ "frigate.service" ];
      wantedBy = [ "frigate.service" ];
      path = [
        pkgs.curl
        pkgs.jq
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        DynamicUser = true;
        LoadCredential = "password:${config.sops.secrets."frigate/admin_password".path}";
      };
      script = ''
        api=http://127.0.0.1:5000/api
        password=$CREDENTIALS_DIRECTORY/password
        curl -sf --retry 60 --retry-delay 2 --retry-all-errors -o /dev/null $api/version
        if jq -Rs '{user: "admin", password: rtrimstr("\n")}' < "$password" \
          | curl -sf -o /dev/null -H 'Content-Type: application/json' -d @- $api/login; then
          exit 0
        fi
        jq -Rs '{password: rtrimstr("\n")}' < "$password" \
          | curl -sf -o /dev/null -X PUT -H 'Content-Type: application/json' -d @- $api/users/admin/password
        echo "Set admin's password"
      '';
    };

    services.nginx.virtualHosts.${host} = {
      useACMEHost = "${config.my.server.location}.${config.my.domain}";
      addSSL = true;
    };

    my.dashboard.services.frigate = {
      label = "Frigate";
      description = "Camera recorder";
      url = "https://${host}";
      category = "apps";
      icon = "frigate";
    };
  };
}
