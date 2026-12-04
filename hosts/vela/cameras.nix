# Frigate's cameras. Their names, types, addresses and users come from soft
# secrets (my.frigate.cameras); each one's password is the sops secret
# frigate/cameras/<name>/password.
{ config, lib, ... }:

let
  cameras = config.my.frigate.cameras;
  password = name: "frigate/cameras/${name}/password";
in
{
  sops.secrets = lib.mapAttrs' (name: _: lib.nameValuePair (password name) { }) cameras;
  services.frigate.cameras = lib.mapAttrs (
    name: camera: camera // { passwordFile = config.sops.secrets.${password name}.path; }
  ) cameras;
}
