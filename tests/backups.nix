# nix build -L --impure --expr 'import ./tests/backups.nix { }'
{
  flake ? builtins.getFlake (toString ../.),
}:
let
  pkgs = import flake.inputs.nixpkgs { system = "x86_64-linux"; };
in
pkgs.testers.runNixOSTest {
  name = "backups";
  nodes.machine =
    { lib, ... }:
    {
      imports = [
        flake.inputs.sops-nix.nixosModules.sops
        ../modules/shared/my.nix
        ../modules/nixos/core/restic-backup.nix
        ../modules/nixos/services/vaultwarden/backup.nix
      ];
      options.my.sops.enable = lib.mkEnableOption "SOPS";
      config = {
        system.stateVersion = "24.05";
        environment.systemPackages = [ pkgs.util-linux ];
        services.vaultwarden = {
          enable = true;
          config = {
            ROCKET_ADDRESS = "127.0.0.1";
            ROCKET_PORT = 10000;
          };
        };
        # Simulate a service that cannot start with the selected database.
        systemd.services.vaultwarden.preStart = ''
          if test -e /run/reject-old; then
            test "$(${pkgs.sqlite}/bin/sqlite3 /var/lib/bitwarden_rs/db.sqlite3 'SELECT value FROM marker')" != 1
          fi
        '';
        my.resticBackup.vaultwarden = {
          extraConfig.timerConfig = null;
          extraConfig.pruneOpts = [ ];
          restoreSources.local = "vaultwarden";
          restoreSources.other = "other";
        };
        services.restic.backups.other = {
          repository = "/other";
          passwordFile = "/run/secrets/restic/password";
          timerConfig = null;
        };
      };
    };
  testScript = ''
    machine.wait_for_unit("vaultwarden.service")
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:10000/alive")
    machine.succeed("""
      mkdir -p /run/secrets/restic
      cd /run/secrets/restic
      echo example > password
      echo /repo > repository-vaultwarden
      touch environment
      restic-other init
      echo unrelated >/other-data
      restic-other backup /other-data
    """)
    db = "/var/lib/bitwarden_rs/db.sqlite3"
    machine.succeed(f"""sqlite3 {db} "CREATE TABLE marker(value); INSERT INTO marker VALUES (1)" """)
    machine.fail("flock /run/restic-restore-vaultwarden.lock backups run vaultwarden")
    machine.succeed("backups run vaultwarden")
    snapshot = machine.succeed("backups snapshots vaultwarden --from local").split()[4]
    machine.succeed(f"sqlite3 {db} 'UPDATE marker SET value=2'")
    machine.succeed("backups run vaultwarden")
    machine.succeed("backups list | grep vaultwarden")
    machine.succeed("backups snapshots vaultwarden | grep other")
    restore = f"backups restore vaultwarden --snapshot {snapshot}"
    machine.fail(restore + " --from other --target /wrong")
    machine.succeed(restore + " --target /recovered")
    machine.fail(restore + " --target /recovered")
    machine.succeed("test -s /recovered/var/lib/bitwarden_rs/restic-backups/db.sqlite3.dump")
    live = f"script -qec '{restore} --apply' /dev/null"
    machine.fail("echo no | " + live)
    machine.succeed(f"sqlite3 {db} 'SELECT value FROM marker' | grep -x 2")
    machine.succeed("touch /run/reject-old")
    machine.fail("echo vaultwarden | " + live)
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:10000/alive")
    machine.succeed(f"sqlite3 {db} 'SELECT value FROM marker' | grep -x 2")
    machine.succeed("rm /run/reject-old")
    machine.succeed("echo vaultwarden | " + live)
    machine.succeed(f"sqlite3 {db} 'SELECT value FROM marker' | grep -x 1")
    machine.succeed("for old in /var/lib/bitwarden_rs/recovery.*/previous.sqlite3; do sqlite3 $old 'SELECT value FROM marker' | grep -x 2 || exit 1; done")
    machine.succeed("curl -fsS http://127.0.0.1:10000/alive")
  '';
}
