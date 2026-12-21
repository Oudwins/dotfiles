{
  config,
  pkgs,
  lib,
  ...
}:
# For more info see restic-backup.nix
# ! Trigger backup restore
# sudo ${serviceName}-restore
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
  };

  # Restores the latest snapshot over the current data, following Immich's
  # command line restore: a fresh database, replayed in one transaction.
  # Afterwards run the "missing" thumbnail and transcode jobs in the admin UI.
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "${serviceName}-restore";
      text = ''
        sudo systemctl stop immich-server immich-machine-learning

        sudo restic-${serviceName} restore --target / latest

        sudo ${pkgs.util-linux}/bin/runuser -u ${pgSuperUser} -- ${pgBin "dropdb"} --force --if-exists ${dbName}
        sudo ${pkgs.util-linux}/bin/runuser -u ${pgSuperUser} -- ${pgBin "createdb"} --owner ${immichCfg.database.user} ${dbName}
        sudo sed "s/SELECT pg_catalog.set_config('search_path', ''', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/g" ${dbDumpFile} \
          | sudo ${pkgs.util-linux}/bin/runuser -u ${pgSuperUser} -- \
            ${pgBin "psql"} --dbname ${dbName} --single-transaction --set ON_ERROR_STOP=on --quiet

        sudo systemctl start immich-server immich-machine-learning
      '';
    })
  ];
}
