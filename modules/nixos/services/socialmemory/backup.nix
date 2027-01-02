# Backs up the app's database as a pg_dump, taken while it keeps running.
# PowerSync's storage isn't backed up: it builds that again from the database.
{
  config,
  pkgs,
  ...
}:

let
  serviceName = "socialmemory";
  backupDir = "${config.my.services.baseDataDir}/${serviceName}-backup";
  dumpFile = "${backupDir}/postgres.dump";
  docker = config.virtualisation.oci-containers.backend;
  dockerBin = "${pkgs.${docker}}/bin/${docker}";
  # PostgreSQL trusts connections over its socket inside the container.
  psql = "${dockerBin} exec socialmemory-postgres psql --quiet --username=${serviceName} --dbname=postgres --set=ON_ERROR_STOP=1 --output=/dev/null";
  units = "${docker}-socialmemory-powersync.service socialmemory.service";
in
{
  systemd.tmpfiles.rules = [ "d ${backupDir} 0700 root root -" ];

  my.resticBackup.${serviceName} = {
    enable = true;
    # Also back up to Backblaze B2.
    critical = true;

    extraConfig = {
      # Uncompressed, so restic can deduplicate it between snapshots.
      backupPrepareCommand = ''
        #!${pkgs.bash}/bin/bash
        set -euo pipefail
        umask 077
        ${dockerBin} exec socialmemory-postgres pg_dump --username=${serviceName} --dbname=${serviceName} \
          --format=custom --compress=none > ${dumpFile}.tmp
        mv ${dumpFile}.tmp ${dumpFile}
      '';
      paths = [ dumpFile ];
    };

    # sudo backups restore socialmemory --apply
    # Needs the socialmemory/auth-secret the backup was made with, or phones
    # can't sync. Phones also lose whatever is newer than the backup.
    restoreApplication = pkgs.writeShellApplication {
      name = "restore-socialmemory-database";
      runtimeInputs = [ pkgs.systemd ];
      text = ''
        dump="$1${dumpFile}"
        # Load it next to the current data, which a bad dump leaves alone.
        ${psql} -c "DROP DATABASE IF EXISTS socialmemory_restore"
        ${psql} -c "CREATE DATABASE socialmemory_restore"
        ${dockerBin} exec -i socialmemory-postgres pg_restore --username=${serviceName} \
          --dbname=socialmemory_restore --single-transaction < "$dump"

        trap 'systemctl start ${units}' EXIT
        systemctl stop ${units}
        # PowerSync's slots and storage describe the old data.
        ${psql} -c "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE database = '${serviceName}'"
        ${psql} -c "DROP DATABASE IF EXISTS powersync_storage WITH (FORCE)"
        ${psql} -c "CREATE DATABASE powersync_storage"
        ${psql} -c "DROP DATABASE IF EXISTS socialmemory_old"
        ${psql} --single-transaction \
          -c "ALTER DATABASE ${serviceName} RENAME TO socialmemory_old" \
          -c "ALTER DATABASE socialmemory_restore RENAME TO ${serviceName}"
        ${psql} -c "DROP DATABASE socialmemory_old"
      '';
    };
  };
}
