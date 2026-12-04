# Frigate NVR. go2rtc pulls each camera once and restreams it on loopback;
# Frigate records and detects from those restreams, and its web UI plays them
# live through go2rtc. Only go2rtc holds the camera credentials: they come from
# the host's sops secret frigate/go2rtc_env as REOLINK_HOST, REOLINK_USER and
# REOLINK_PASSWORD.
{
  config,
  configLib,
  ...
}:

let
  host = "${config.my.services.frigate.subdomain}.${config.my.server.location}.${config.my.domain}";
  # go2rtc substitutes ${VAR} from its environment.
  reolink =
    stream:
    "ffmpeg:http://\${REOLINK_HOST}/flv?port=1935&app=bcs&stream=channel0_${stream}.bcs&user=\${REOLINK_USER}&password=\${REOLINK_PASSWORD}";
  restream = name: "rtsp://127.0.0.1:8554/${name}";
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/services/nginx") ];

  sops.secrets."frigate/go2rtc_env" = { };

  services.go2rtc = {
    enable = true;
    settings = {
      api.listen = "127.0.0.1:1984";
      rtsp.listen = "127.0.0.1:8554";
      streams = {
        reolink = "${reolink "main"}#video=copy#audio=copy#audio=opus";
        reolink_sub = reolink "ext";
      };
    };
  };
  systemd.services.go2rtc.serviceConfig.EnvironmentFile =
    config.sops.secrets."frigate/go2rtc_env".path;

  services.frigate = {
    enable = true;
    hostname = host;
    # The iGPU decodes the streams.
    vaapiDriver = "iHD";
    settings = {
      ffmpeg.hwaccel_args = "preset-vaapi";
      # The bundled CPU model; one camera's sub stream is light work.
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
      cameras.reolink = {
        ffmpeg.inputs = [
          {
            path = restream "reolink";
            input_args = "preset-rtsp-restream";
            roles = [ "record" ];
          }
          {
            path = restream "reolink_sub";
            input_args = "preset-rtsp-restream";
            roles = [ "detect" ];
          }
        ];
        # Live view plays the main stream from go2rtc.
        live.streams.Main = "reolink";
      };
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
}
