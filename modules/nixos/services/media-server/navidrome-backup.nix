{
  config,
  lib,
  pkgs,
  ...
}:
# Users, playlists, play counts, ratings and uploaded artwork. The music itself
# is the `music` job.
# ! Restore: sudo backups restore navidrome --apply
let
  inherit (config.services.navidrome) user group;
  dataDir = "${config.my.services.baseDataDir}/navidrome";
  db = "${dataDir}/navidrome.db";
  backupDir = "${config.my.services.baseDataDir}/navidrome-restic-backups";
  dbBackup = "${backupDir}/navidrome.db";
  # Fails on an empty database, which passes SQLite's integrity check.
  checkSchema = "SELECT id FROM user LIMIT 0;";
in
{
  systemd.tmpfiles.rules = [ "d ${backupDir} 700 root root -" ];

  my.resticBackup.navidrome = {
    enable = true;
    healthchecks.enable = true;

    extraConfig = {
      # SQLite's backup API copies a consistent database while Navidrome runs.
      backupPrepareCommand = ''
        set -euo pipefail
        umask 077
        ${lib.getExe pkgs.sqlite} -readonly -bail ${db} ".timeout 60000" "${checkSchema}" ".backup '${dbBackup}'"
      '';
      paths = [
        dataDir
        backupDir
      ];
      exclude = [
        "${dataDir}/*"
        "!${dataDir}/artwork"
      ];
    };

    restoreApplication = pkgs.writeShellApplication {
      name = "restore-navidrome";
      runtimeInputs = with pkgs; [
        coreutils
        findutils
        rsync
        sqlite
        systemd
      ];
      text = ''
        staged="$1${dbBackup}"
        test "$(sqlite3 -readonly -bail "$staged" '${checkSchema} PRAGMA integrity_check;')" = ok
        new=${dataDir}/restored.db
        install -m 600 -o ${user} -g ${group} "$staged" "$new"

        # Soulbeet requires Navidrome, so stopping Navidrome stops it too.
        trap 'systemctl start navidrome.service soulbeet.service' EXIT
        systemctl stop navidrome.service
        # --chown: the uid can differ on a rebuilt host
        rsync -a --delete --chown=${user}:${group} --include='/artwork/***' --exclude='*' \
          "$1${dataDir}/" ${dataDir}/
        # Move the files, since the live database may be corrupt or missing.
        old=$(mktemp -d ${dataDir}/before-restore.XXXXXXXX)
        find ${dataDir} -maxdepth 1 -name 'navidrome.db*' -exec mv -t "$old" {} +
        echo "Previous database saved in $old"
        mv "$new" ${db}
      '';
    };
  };
}
