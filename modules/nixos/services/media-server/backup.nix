# The media apps' settings and databases. Their libraries have their own jobs.
# ! Restore: sudo backups restore <app> --apply
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config.services)
    bazarr
    lidarr
    radarr
    sonarr
    ;
  backupRoot = "${config.my.services.baseDataDir}/media-app-backups";

  apps = {
    lidarr.dataDir = lidarr.dataDir;
    radarr.dataDir = radarr.dataDir;
    sonarr.dataDir = sonarr.dataDir;
    bazarr.dataDir = bazarr.dataDir;
    # These two run with DynamicUser, so /var/lib/<app> is a symlink.
    prowlarr.dataDir = "/var/lib/private/prowlarr";
    jellyseerr = {
      dataDir = "/var/lib/private/jellyseerr";
      unit = "seerr";
    };
    # Includes secret.key, which encrypts the stored Navidrome passwords.
    soulbeet.dataDir = "/var/lib/soulbeet";
    # Listening progress, users and the covers and details of each book.
    audiobookshelf.dataDir = "/var/lib/${config.services.audiobookshelf.dataDir}";
  };

  # Logs, the apps' own backups and covers they download again.
  rsyncFlags =
    "-a --delete "
    + lib.concatMapStringsSep " " (path: "--exclude='${path}'") [
      "/MediaCover"
      "/Backups"
      "/Sentry"
      "/logs"
      "/logs.db*"
      "/*.pid"
      # Bazarr
      "/backup"
      "/cache"
      "/log"
      # Jellyseerr
      "/config/cache"
      "/config/logs"
      # Audiobookshelf
      "/metadata/backups"
      "/metadata/cache"
      "/metadata/logs"
      "/metadata/streams"
    ];
in
{
  systemd.tmpfiles.rules = [ "d ${backupRoot} 700 root root -" ];

  my.resticBackup = lib.mapAttrs (
    name:
    {
      dataDir,
      unit ? name,
    }:
    let
      backupDir = "${backupRoot}/${name}";
    in
    {
      enable = true;
      healthchecks.enable = true;

      extraConfig = {
        # Stopped, so that the SQLite databases are copied in a consistent state.
        backupPrepareCommand = ''
          set -euo pipefail
          trap 'systemctl start ${unit}.service' EXIT
          systemctl stop ${unit}.service
          ${lib.getExe pkgs.rsync} ${rsyncFlags} ${dataDir}/ ${backupDir}/
        '';
        paths = [ backupDir ];
        # While nobody is using the apps.
        timerConfig = {
          OnCalendar = "Mon 04:00";
          Persistent = true;
        };
      };

      restoreApplication = pkgs.writeShellApplication {
        name = "restore-${name}";
        runtimeInputs = with pkgs; [
          coreutils
          rsync
          systemd
        ];
        text = ''
          staged="$1${backupDir}"
          test -d "$staged"
          # Built next to the live data and swapped in once it's complete.
          new=$(mktemp -d ${dataDir}.XXXXXXXX)
          old=$(mktemp -d ${backupRoot}/${name}-before-restore.XXXXXXXX)

          trap 'rm -rf "$new"; systemctl start ${unit}.service' EXIT
          systemctl stop ${unit}.service
          rsync -a ${dataDir}/ "$new/"
          # --chown: the uid can differ on a rebuilt host
          rsync ${rsyncFlags} --chown="$(stat -c %u:%g ${dataDir})" "$staged/" "$new/"
          mv -T ${dataDir} "$old"
          mv -T "$new" ${dataDir}
          echo "The previous data is kept in $old"
        '';
      };
    }
  ) apps;
}
