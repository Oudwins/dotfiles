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
        ${lib.getExe pkgs.sqlite} -bail ${db} ".timeout 60000" ".backup '${dbBackup}'"
      '';
      paths = [
        dataDir
        backupDir
      ];
      exclude = [
        "${dataDir}/cache"
        "${db}*"
      ];
    };

    restoreApplication = pkgs.writeShellApplication {
      name = "restore-navidrome";
      runtimeInputs = with pkgs; [
        rsync
        sqlite
        systemd
      ];
      text = ''
        umask 077
        new="$1${dbBackup}"
        old=${db}.before-restore
        test "$(sqlite3 "$new" 'PRAGMA integrity_check;')" = ok

        # Soulbeet requires Navidrome, so stopping Navidrome stops it too.
        trap 'systemctl start navidrome.service soulbeet.service' EXIT
        systemctl stop navidrome.service
        sqlite3 -bail ${db} ".backup '$old'"
        echo "Previous database saved in $old"
        sqlite3 -bail ${db} ".restore '$new'"
        # --chown: the uid can differ on a rebuilt host
        rsync -a --delete --exclude /cache --exclude '/navidrome.db*' \
          --chown=${user}:${group} "$1${dataDir}/" ${dataDir}/
      '';
    };
  };
}
