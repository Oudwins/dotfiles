# Backs up Hermes's state directory while the gateway keeps running. SQLite
# databases are copied with sqlite3's online backup into backupDir, and the
# live files are left out of the snapshot; everything else is read in place.
# `hermes backup` is not used: it fails on skills copied from the Nix store,
# whose timestamps are before 1980 and do not fit in a zip.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.hermes-agent;
  hermesHome = "${cfg.stateDir}/.hermes";
  backupDir = "/var/lib/hermes-backup";
  sqliteDir = "${backupDir}/sqlite";
  # The live database files that sqliteDir has copies of.
  sqliteExcludes = "${backupDir}/sqlite-excludes";
  # Runs as the hermes user: opening a database must not leave a -wal or -shm
  # file owned by root that Hermes cannot open, and the agent can write to
  # everything this reads.
  snapshotSqlite = pkgs.writeShellApplication {
    name = "hermes-snapshot-sqlite";
    runtimeInputs = [ pkgs.sqlite ];
    text = ''
      rm -rf ${sqliteDir}
      mkdir ${sqliteDir}
      : > ${sqliteExcludes}
      cd ${hermesHome}
      find . \( -path ./backups -o -path ./bot-desktop -o -path ./cache -o -path ./state-snapshots \) -prune -o \
        -type f \( -name '*.db' -o -name '*.sqlite3' \) -print0 |
        while IFS= read -r -d "" db; do
          db=''${db#./}
          # Some *.db files are not SQLite; those are backed up as they are.
          [ "$(head -c 15 "$db")" = "SQLite format 3" ] || continue
          mkdir -p "${sqliteDir}/$(dirname "$db")"
          sqlite3 -cmd ".timeout 60000" "$db" ".backup '${sqliteDir}/$db'"
          for file in "$db" "$db-wal" "$db-shm" "$db-journal"; do
            printf '%s\n' "${hermesHome}/$file" >> ${sqliteExcludes}
          done
        done
    '';
  };
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/core/restic-backup.nix") ];

  # The container does not mount it, so the agent cannot reach the copies.
  systemd.tmpfiles.rules = [ "d ${backupDir} 0700 ${cfg.user} ${cfg.group} -" ];

  my.resticBackup.hermes-agent = {
    enable = true;
    extraConfig = {
      backupPrepareCommand = "${pkgs.util-linux}/bin/runuser -u ${cfg.user} -- ${lib.getExe snapshotSqlite}";
      paths = [
        cfg.stateDir
        backupDir
      ];
      extraBackupArgs = [ "--exclude-file=${sqliteExcludes}" ];
      exclude = [
        # Written from sops at activation.
        "${hermesHome}/.env"
        # Hermes's own backups and /snapshot copies, which hold copies of .env
        # and of the databases.
        "${hermesHome}/backups"
        "${hermesHome}/state-snapshots"
        # The live Chromium profile and X session of Hermes's desktop. Hermes's
        # own backup leaves browser profiles out too: they are regenerable,
        # and Chromium holds their databases locked while it runs.
        "${hermesHome}/bot-desktop"
        # Of the cache, keep only what Hermes's own backup keeps: media sent
        # to or from the user, and the citations ledger.
        "${hermesHome}/cache/*"
        "!${hermesHome}/cache/audio"
        "!${hermesHome}/cache/citations"
        "!${hermesHome}/cache/documents"
        "!${hermesHome}/cache/generated"
        "!${hermesHome}/cache/images"
        "!${hermesHome}/cache/screenshots"
        "!${hermesHome}/cache/videos"
        "${hermesHome}/models_dev_cache.*"
        "${hermesHome}/provider_models_cache.json*"
        # Runtime state of the running gateway; a restored copy would describe
        # a process that no longer exists.
        "${hermesHome}/gateway.lock"
        "${hermesHome}/gateway.pid"
        "${hermesHome}/gateway.sock"
        "${hermesHome}/gateway_state.json"
        "${hermesHome}/processes.json"
        # Describes the container that exists now. A restored older copy makes
        # Hermes recreate the container, losing what is installed in it.
        "${cfg.stateDir}/.container-identity"
        # Downloaded tools and package caches.
        "${cfg.stateDir}/home/.agent-browser/browsers"
        "${cfg.stateDir}/home/.cache"
        "${cfg.stateDir}/home/.npm"
        "${cfg.workingDirectory}/.uv_cache"
      ];
    };
    # sudo backups restore hermes-agent --apply
    restoreApplication = pkgs.writeShellApplication {
      name = "restore-hermes-agent";
      runtimeInputs = [
        pkgs.findutils
        pkgs.rsync
        pkgs.systemd
        pkgs.util-linux
      ];
      text = ''
        snapshot="$1"
        test -d "$snapshot${cfg.stateDir}"
        systemctl stop hermes-agent.service
        trap 'systemctl start hermes-agent.service' EXIT
        # The agent can write to this tree. Unlike cp, rsync replaces a link
        # where the snapshot has a directory or file instead of writing through it.
        rsync -a "$snapshot${cfg.stateDir}/" ${cfg.stateDir}/
        # Restic restores the numeric owner, and a rebuilt host can give the
        # hermes user another UID.
        chown -R ${cfg.user}:${cfg.group} ${cfg.stateDir}

        # Put the database copies in place of the live files, as the hermes
        # user. It can't open the staged files, so tee reads them from stdin.
        cd "$snapshot${sqliteDir}"
        find . -type f -print0 | while IFS= read -r -d "" db; do
          db=''${db#./}
          runuser -u ${cfg.user} -- rm -f "${hermesHome}/$db" "${hermesHome}/$db-wal" "${hermesHome}/$db-shm" "${hermesHome}/$db-journal"
          runuser -u ${cfg.user} -- mkdir -p "$(dirname "${hermesHome}/$db")"
          runuser -u ${cfg.user} -- tee "${hermesHome}/$db" > /dev/null < "$db"
        done

        # The restored config.yaml and plugin links are from an older system;
        # activation merges in the current settings and relinks the plugins.
        /run/current-system/activate
      '';
    };
  };
}
