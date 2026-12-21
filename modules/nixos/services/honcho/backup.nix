# Backs up Honcho's database as a pg_dump, taken while Honcho keeps running.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  backupDir = "/var/lib/honcho-backup";
  dumpFile = "${backupDir}/postgres.dump";
  docker = config.virtualisation.oci-containers.backend;
  dockerBin = "${pkgs.${docker}}/bin/${docker}";
  # Postgres trusts connections over its socket inside the container.
  psqlArgs = "--username=postgres --dbname=postgres";
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/core/restic-backup.nix") ];

  config = lib.mkIf config.services.honcho.enable {
    systemd.tmpfiles.rules = [ "d ${backupDir} 0700 root root -" ];

    my.resticBackup.honcho = {
      enable = true;
      extraConfig = {
        backupPrepareCommand = ''
          #!${pkgs.bash}/bin/bash
          set -euo pipefail
          umask 077
          ${dockerBin} exec honcho-postgres pg_dump ${psqlArgs} --format=custom > ${dumpFile}.tmp
          mv ${dumpFile}.tmp ${dumpFile}
        '';
        paths = [ dumpFile ];
      };
    };

    # sudo honcho-restore
    environment.systemPackages = [
      (pkgs.writeShellApplication {
        name = "honcho-restore";
        text = ''
          systemctl stop ${docker}-honcho-deriver.service ${docker}-honcho-api.service
          restic-honcho restore latest --target /
          ${dockerBin} exec -i honcho-postgres pg_restore ${psqlArgs} \
            --clean --if-exists --single-transaction < ${dumpFile}
          systemctl start ${docker}-honcho-api.service ${docker}-honcho-deriver.service
        '';
      })
    ];
  };
}
