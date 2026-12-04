# Frigate NVR for the cameras the host lists in services.frigate.cameras.
# go2rtc pulls each camera once and restreams it on loopback; Frigate records
# and detects from those restreams, and its web UI plays them live through
# go2rtc. Only go2rtc reads the camera passwords, as systemd credentials.
{
  config,
  configLib,
  lib,
  ...
}:

let
  cfg = config.services.frigate;
  host = "${config.my.services.frigate.subdomain}.${config.my.server.location}.${config.my.domain}";
  # go2rtc fills ${<camera>_password} from its credential of that name.
  password = name: "\${${name}_password}";
  # Per camera type, the go2rtc sources of the full-resolution stream that is
  # recorded and played live, and of the low-resolution one detection runs on.
  sources = {
    reolink =
      name: camera:
      let
        flv =
          stream:
          "ffmpeg:http://${camera.address}/flv?port=1935&app=bcs&stream=channel0_${stream}.bcs&user=${camera.user}&password=${password name}";
      in
      {
        # Adds an Opus copy of the audio, which the browser's live view needs.
        record = "${flv "main"}#video=copy#audio=copy#audio=opus";
        detect = flv "ext";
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
    systemd.services.go2rtc.serviceConfig.LoadCredential = lib.mapAttrsToList (
      name: camera: "${name}_password:${camera.passwordFile}"
    ) cfg.cameras;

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
          continuous.days = 3;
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
