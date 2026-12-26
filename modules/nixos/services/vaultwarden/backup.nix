{
  config,
  pkgs,
  ...
}:
let
  # This does not backup the RSA key, attachments or sends
  serviceName = "vaultwarden";
  userName = config.users.users.${serviceName}.name;
  groupName = config.users.users.${serviceName}.group;
  dataDir = "${config.my.services.baseDataDir}/bitwarden_rs"; # not sure why its different than service name but that is what it is
  backupDir = "${dataDir}/restic-backups";
in
{
  systemd.tmpfiles.rules = [ "d ${backupDir} 700 ${userName} ${groupName} -" ];

  my.resticBackup.${serviceName} = {
    enable = true;
    user = "root";
    healthchecks.enable = true;
    # Also back up to Backblaze B2.
    critical = true;

    extraConfig = {
      backupPrepareCommand = ''
        systemctl stop ${serviceName}
        ${pkgs.sqlite}/bin/sqlite3 ${dataDir}/db.sqlite3 ".dump" > ${backupDir}/db.sqlite3.dump
        # ${pkgs.sqlite}/bin/sqlite3 ${dataDir}/db.sqlite3-shm ".dump" > ${backupDir}/db.sqlite3-shm.dump
        # ${pkgs.sqlite}/bin/sqlite3 ${dataDir}/db.sqlite3-wal ".dump" > ${backupDir}/db.sqlite3-wal.dump

        systemctl start ${serviceName}
      '';
      paths = [ backupDir ];
    };
    restoreApplication = pkgs.writeShellApplication {
      name = "restore-vaultwarden-database";
      runtimeInputs = with pkgs; [
        coreutils
        curl
        sqlite
        systemd
        util-linux
      ];
      text = ''
        dump="$1${backupDir}/db.sqlite3.dump"
        db=${dataDir}/db.sqlite3
        test -s "$db"
        test "$(tail -n1 "$dump")" = 'COMMIT;' || { echo "Incomplete SQLite dump" >&2; exit 1; }

        # Import as the service user. Never run shell commands from a dump.
        as_user() { setpriv --reuid=${userName} --regid=${groupName} --init-groups "$@"; }
        work=$(as_user mktemp -d ${dataDir}/recovery.XXXXXXXX)
        new="$work/new.sqlite3"
        old="$work/previous.sqlite3"
        trap 'as_user rm -f "$new"' EXIT
        as_user sqlite3 -safe -bail "$new" < "$dump" >/dev/null
        test "$(as_user sqlite3 "$new" 'PRAGMA integrity_check;')" = ok
        as_user sqlite3 -bail "$new" 'SELECT uuid FROM users LIMIT 0; SELECT uuid FROM ciphers LIMIT 0;'

        # SQLite's backup API includes WAL state and replaces the DB transactionally.
        systemctl is-active --quiet vaultwarden.service
        trap 'as_user rm -f "$new"; systemctl start vaultwarden.service' EXIT
        systemctl stop vaultwarden.service
        as_user sqlite3 -bail "$db" ".backup '$old'"
        echo "Previous database saved in $old"
        as_user sqlite3 -bail "$db" ".restore '$new'"
        if ! systemctl start vaultwarden.service ||
           ! curl -fsS --max-time 3 --retry 10 --retry-connrefused --retry-delay 1 \
             http://127.0.0.1:${toString config.services.vaultwarden.config.ROCKET_PORT}/alive >/dev/null; then
          echo "Vaultwarden failed its health check. Reverting to $old" >&2
          systemctl stop vaultwarden.service
          as_user sqlite3 -bail "$db" ".restore '$old'"
          exit 1
        fi
        trap - EXIT
        as_user rm -f "$new"
      '';
    };
  };

  environment.systemPackages = [ pkgs.sqlite ];
}
