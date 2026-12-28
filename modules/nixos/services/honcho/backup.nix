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
  psql = "${dockerBin} exec honcho-postgres psql --username=postgres --dbname=template1 -v ON_ERROR_STOP=1 -c";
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
          ${dockerBin} exec honcho-postgres pg_dump --username=postgres --dbname=postgres --format=custom > ${dumpFile}.tmp
          mv ${dumpFile}.tmp ${dumpFile}
        '';
        paths = [ dumpFile ];
      };
      # sudo backups restore honcho --apply
      restoreApplication = pkgs.writeShellApplication {
        name = "restore-honcho-database";
        runtimeInputs = [ pkgs.systemd ];
        text = ''
          dump="$1${dumpFile}"
          # Restore into an empty database while Honcho keeps running, and swap
          # it in only once that works, so no object from a newer schema survives.
          ${psql} "DROP DATABASE IF EXISTS honcho_restore"
          ${psql} "CREATE DATABASE honcho_restore"
          ${dockerBin} exec -i honcho-postgres pg_restore --username=postgres \
            --dbname=honcho_restore --single-transaction < "$dump"

          systemctl stop ${docker}-honcho-deriver.service ${docker}-honcho-api.service
          trap 'systemctl start ${docker}-honcho-api.service ${docker}-honcho-deriver.service' EXIT
          ${psql} "DROP DATABASE IF EXISTS postgres WITH (FORCE)"
          ${psql} "ALTER DATABASE honcho_restore RENAME TO postgres"
        '';
      };
    };
  };
}
