{
  config,
  pkgs,
  lib,
  ...
}:
# For more info see restic-backup.nix
# ! Restore: sudo backups restore immich --apply
let
  serviceName = "immich";
  immichCfg = config.services.immich;
  mediaLocation = immichCfg.mediaLocation;
  dbName = immichCfg.database.name;
  pgSuperUser = config.services.postgresql.superUser;
  pgBin = lib.getExe' config.services.postgresql.package;
  backupDir = "${config.my.services.baseDataDir}/${serviceName}-restic-backups";
  dbDumpFile = "${backupDir}/db.sql";
  # Regenerable by Immich's jobs. The server refuses to start without the
  # .immich marker in each of these folders, so keep that.
  generatedFolders = [
    "thumbs"
    "encoded-video"
    "backups"
  ];
in
{
  systemd.tmpfiles.rules = [ "d ${backupDir} 700 root root -" ];

  my.resticBackup.${serviceName} = {
    enable = true;
    user = "root";
    healthchecks.enable = true;

    extraConfig = {
      # Same dump as Immich's own database backups (plain SQL, --clean --if-exists),
      # left uncompressed so restic deduplicates it between snapshots
      backupPrepareCommand = ''
        set -euo pipefail
        ${pkgs.util-linux}/bin/runuser -u ${pgSuperUser} -- \
          ${pgBin "pg_dump"} --clean --if-exists ${dbName} > ${dbDumpFile}
      '';

      paths = [
        mediaLocation
        backupDir
      ];

      exclude = lib.concatMap (folder: [
        "${mediaLocation}/${folder}/*"
        "!${mediaLocation}/${folder}/.immich"
      ]) generatedFolders;
    };

    # Replaces the live data with the restored snapshot in $1, following Immich's
    # command line restore: a fresh database, replayed in one transaction.
    # Afterwards run the "missing" thumbnail and transcode jobs in the admin UI.
    restoreApplication = pkgs.writeShellApplication {
      name = "restore-immich";
      runtimeInputs = with pkgs; [
        gnused
        rsync
        systemd
        util-linux
      ];
      text = ''
        snapshot=$1
        as_postgres() { runuser -u ${pgSuperUser} -- "$@"; }

        systemctl stop immich-server immich-machine-learning
        # Keep the live thumbnails and videos, which the snapshot doesn't have.
        rsync -a --delete ${
          lib.concatMapStringsSep " " (
            folder: "--include=/${folder}/.immich --exclude=/${folder}/*"
          ) generatedFolders
        } "$snapshot${mediaLocation}/" ${mediaLocation}/

        as_postgres ${pgBin "dropdb"} --force --if-exists ${dbName}
        as_postgres ${pgBin "createdb"} --owner ${immichCfg.database.user} ${dbName}
        sed "s/SELECT pg_catalog.set_config('search_path', ''', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/g" \
          "$snapshot${dbDumpFile}" \
          | as_postgres ${pgBin "psql"} --dbname ${dbName} --single-transaction --set ON_ERROR_STOP=on --quiet
        systemctl start immich-server immich-machine-learning
      '';
    };
  };
}
