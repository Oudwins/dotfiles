# The share service (pkgs/share) in a locked-down container. Other services
# on this machine hand it files through its API, a Unix socket that members of
# services.share.group may use; it decides each share's public URL, how long
# it lasts and when it stops, and runs a Cloudflare Quick Tunnel only while
# something is shared.
#
# The container can reach the internet and nothing else: no published ports,
# a read-only root, no capabilities, an unprivileged user, its files on a
# tmpfs that a restart empties, and its own Docker network, whose traffic to
# this machine, the tailnet and private ranges is dropped. Its one way in or
# out on the host is /run/share, where the socket is.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.share;
  name = "share";
  docker = config.virtualisation.oci-containers.backend;
  dockerBin = "${pkgs.${docker}}/bin/${docker}";
  dir = "/run/share";
  subnet = configLib.networking.docker.getSubnet name;
  # The container runs as nobody, in the group allowed to use the socket.
  uid = config.ids.uids.nobody;
  inherit (config.users.groups.${name}) gid;
  image = pkgs.dockerTools.buildLayeredImage {
    inherit name;
    config = {
      Entrypoint = [
        (lib.getExe pkgs.share)
        "-api"
        cfg.socket
        "-data"
        "/data"
        "-tunnel"
        (lib.getExe cfg.tunnelPackage)
      ];
      Env = [
        "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
        "HOME=/tmp"
      ];
    };
  };
  # Where the container may not connect: the tailnet, private networks and
  # link-local addresses (this machine is refused separately).
  private = "10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16";
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/services/containers") ];

  options.services.share = {
    socket = lib.mkOption {
      type = lib.types.str;
      default = "${dir}/api.sock";
      readOnly = true;
      description = "The share service's API.";
    };
    group = lib.mkOption {
      type = lib.types.str;
      default = name;
      readOnly = true;
      description = "Group whose members may use the API.";
    };
    tunnelPackage = lib.mkPackageOption pkgs "cloudflared" { };
  };

  config = {
    users.groups.${name}.gid = configLib.users.genId name;
    systemd.tmpfiles.rules = [ "d ${dir} 0750 ${toString uid} ${name} -" ];

    systemd.services."${name}-network" = {
      description = "Create Docker network for ${name}";
      after = [
        "docker.service"
        "docker.socket"
      ];
      requires = [ "docker.service" ];
      serviceConfig.Type = "oneshot";
      script = ''
        ${dockerBin} network inspect ${name} >/dev/null 2>&1 || ${dockerBin} network create ${name} --subnet ${subnet}
      '';
    };
    systemd.services.${config.virtualisation.oci-containers.containers.${name}.serviceName} = {
      after = [ "${name}-network.service" ];
      requires = [ "${name}-network.service" ];
    };

    virtualisation.oci-containers.containers.${name} = {
      image = "${name}:${image.imageTag}";
      imageFile = image;
      user = "${toString uid}:${toString gid}";
      volumes = [ "${dir}:${dir}" ];
      extraOptions = [
        "--network=${name}"
        "--read-only"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
        "--tmpfs=/data:rw,nosuid,nodev,noexec,size=1g,mode=1777"
        "--tmpfs=/tmp:rw,nosuid,nodev,noexec,size=64m,mode=1777"
        "--memory=1g"
        "--pids-limit=256"
      ];
    };

    # Nothing on this machine: nixos-fw is rebuilt on every reload.
    # Nothing private: Docker jumps to DOCKER-USER first for forwarded traffic
    # and never changes it, so deleting before inserting keeps reloads from
    # adding duplicates.
    networking.firewall.extraCommands = ''
      iptables -I nixos-fw -s ${subnet} -m conntrack --ctstate NEW -j nixos-fw-refuse
      iptables -N DOCKER-USER 2>/dev/null || true
      for range in ${private}; do
        iptables -D DOCKER-USER -s ${subnet} -d "$range" -j DROP 2>/dev/null || true
        iptables -I DOCKER-USER -s ${subnet} -d "$range" -j DROP
      done
    '';
    networking.firewall.extraStopCommands = ''
      for range in ${private}; do
        iptables -D DOCKER-USER -s ${subnet} -d "$range" -j DROP 2>/dev/null || true
      done
    '';
  };
}
