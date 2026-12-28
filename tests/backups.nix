# VM test of tiered Restic backups and the `backups` CLI. The machine is vela,
# backing up Vaultwarden to its own RustFS through hosts/vela/backups.nix (real
# bucket policy, nginx and TLS, reached on a tailnet address), to a second
# RustFS target "offsite" stood in for by a local repository that starts out
# broken, and, as a critical job, to "B2", a local repository.
#
#   nix build -L --impure --expr 'import ./tests/backups.nix { }'
{
  flake ? builtins.getFlake (toString ../.),
}:
let
  pkgs = import flake.inputs.nixpkgs {
    system = "x86_64-linux";
    overlays = builtins.attrValues flake.outputs.overlays;
  };
  inherit (pkgs) lib;
  configLib = import ../lib {
    inherit lib configLib;
    inherit (flake.inputs) secrets;
  };
  rustfsKey = "test-rustfs-secret";
  # Every secret, encrypted to a throwaway age key.
  testSecrets =
    pkgs.runCommand "backups-test-secrets"
      {
        nativeBuildInputs = [
          pkgs.age
          pkgs.openssl
          pkgs.sops
        ];
      }
      ''
            mkdir $out
            age-keygen -o $out/key.txt 2>/dev/null
            cat > secrets.yaml <<'EOF'
        restic:
          rustfs-secret-key: ${rustfsKey}
          password: example
          repo: /b2
          environment: RESTIC_PROGRESS_FPS=1
        healthchecks-ping-key: unused
        EOF
            sops encrypt --age "$(age-keygen -y $out/key.txt)" secrets.yaml > $out/secrets.yaml
            openssl req -x509 -newkey rsa:2048 -nodes -days 36500 -subj /CN=backups.vela.test \
              -addext subjectAltName=DNS:backups.vela.test -keyout $out/tls.key -out $out/tls.crt 2>/dev/null
      '';
in
pkgs.testers.runNixOSTest {
  name = "backups";
  node.specialArgs = {
    inherit (flake) inputs outputs;
    inherit configLib;
  };
  nodes.machine =
    { config, ... }:
    {
      imports = [
        flake.inputs.sops-nix.nixosModules.sops
        ../modules/shared/my.nix
        ../modules/nixos/core/restic-backup.nix
        ../modules/nixos/services/rustfs
        ../modules/nixos/services/vaultwarden/backup.nix
        ../hosts/vela/backups.nix
      ];
      # Declared by modules/nixos/core/sops and roles/server on real hosts.
      options.my.sops.enable = lib.mkEnableOption "SOPS";
      options.my.server.location = lib.mkOption { type = lib.types.str; };
      config = {
        system.stateVersion = "24.05";
        networking.hostName = "vela";
        my.domain = "test";
        my.server.location = "vela";
        my.sops.enable = true;
        my.restic.rustfsTargets = [
          "vela"
          "offsite"
        ];
        my.resticBackup.vaultwarden = {
          extraConfig.timerConfig = null;
          extraConfig.pruneOpts = [ ];
        };
        # Stands in for a second storage host. The testScript first creates it
        # with another password, so backups there fail at once (an unreachable
        # server is retried for about 15 minutes) until the test removes it.
        services.restic.backups.vaultwarden-offsite.repository = lib.mkForce "/offsite/repo";

        environment.systemPackages = [
          pkgs.jq
          pkgs.restic
          pkgs.util-linux
        ];
        virtualisation.memorySize = 2048;

        # sops-nix won't read a key from the store, so it's installed to /etc first.
        environment.etc."sops-test-key.txt".source = "${testSecrets}/key.txt";
        system.activationScripts.setupSecrets.deps = [ "etc" ];
        sops.age.keyFile = "/etc/sops-test-key.txt";
        sops.age.sshKeyPaths = [ ];
        sops.gnupg.sshKeyPaths = [ ];
        sops.defaultSopsFile = "${testSecrets}/secrets.yaml";
        sops.secrets =
          lib.genAttrs ([ "restic/rustfs-secret-key" ] ++ lib.attrNames config.services.rustfs.users)
            (_: {
              sopsFile = lib.mkForce "${testSecrets}/secrets.yaml";
            });

        services.rustfs = {
          enable = true;
          environmentFile = toString (
            pkgs.writeText "rustfs-root" ''
              RUSTFS_ACCESS_KEY=test-root
              RUSTFS_SECRET_KEY=test-root-secret
            ''
          );
        };
        # The tailnet address the testScript adds, and a self-signed certificate.
        networking.hosts."100.100.1.1" = [ "backups.vela.test" ];
        security.pki.certificateFiles = [ "${testSecrets}/tls.crt" ];
        services.nginx = {
          enable = true;
          virtualHosts."backups.vela.test" = {
            useACMEHost = lib.mkForce null;
            sslCertificate = "${testSecrets}/tls.crt";
            sslCertificateKey = "${testSecrets}/tls.key";
          };
        };

        services.vaultwarden = {
          enable = true;
          config = {
            ROCKET_ADDRESS = "127.0.0.1";
            ROCKET_PORT = 10000;
          };
        };
        # Simulate a service that cannot start with the selected database, and
        # count starts: preparation restarts it once per job, not per destination.
        systemd.services.vaultwarden.preStart = ''
          echo >> /var/lib/bitwarden_rs/test-starts
          if test -e /run/reject-old; then
            test "$(${pkgs.sqlite}/bin/sqlite3 /var/lib/bitwarden_rs/db.sqlite3 'SELECT value FROM marker')" != 1
          fi
        '';
      };
    };
  testScript = ''
    def snapshots(location):
        return machine.succeed(f"restic-vaultwarden-{location} snapshots --json | jq length").strip()

    machine.succeed("ip addr add 100.100.1.1/32 dev lo")
    machine.succeed("echo other > /other-password && restic init -r /offsite/repo --password-file /other-password")
    machine.wait_for_unit("rustfs-provision.service")
    machine.wait_for_unit("nginx.service")
    machine.wait_for_unit("vaultwarden.service")
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:10000/alive")

    db = "/var/lib/bitwarden_rs/db.sqlite3"
    machine.succeed(f"""sqlite3 {db} "CREATE TABLE marker(value); INSERT INTO marker VALUES (1)" """)

    # One destination failing fails the job without stopping the others.
    machine.fail("backups run vaultwarden")
    machine.succeed("systemctl is-failed restic-backups-vaultwarden-offsite.service")
    assert snapshots("vela") == "1" and snapshots("b2") == "1"
    machine.succeed("test $(wc -l < /var/lib/bitwarden_rs/test-starts) = 2")
    machine.succeed("rm -r /offsite")

    # This machine's key reaches only its own bucket, and only through the tailnet.
    machine.succeed("restic-vaultwarden snapshots | grep bitwarden_rs")
    machine.fail("restic-vaultwarden-vela -r s3:https://backups.vela.test/restic-tubby/probe init")
    machine.succeed("curl -s https://backups.vela.test/restic-vela/ | grep -q '<Error>'")
    machine.succeed("curl -s --resolve backups.vela.test:443:127.0.0.1 https://backups.vela.test/restic-vela/ | grep -q '<center>nginx'")

    machine.fail("flock /run/restic-restore-vaultwarden.lock backups run vaultwarden")
    snapshot = machine.succeed("backups snapshots vaultwarden --from vela").split()[4]
    machine.succeed(f"sqlite3 {db} 'UPDATE marker SET value=2'")
    machine.succeed("backups run vaultwarden")
    machine.succeed("test $(wc -l < /var/lib/bitwarden_rs/test-starts) = 3")
    assert snapshots("vela") == "2" and snapshots("b2") == "2" and snapshots("offsite") == "1"
    machine.succeed("backups list | grep 'vaultwarden.*b2,offsite,vela'")
    machine.succeed("backups snapshots vaultwarden | grep b2")

    restore = f"backups restore vaultwarden --snapshot {snapshot}"
    machine.fail(restore + " --from b2 --target /wrong")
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

    # Stopping a job mid-upload stops its workers too, before any cleanup.
    # Without the tailnet address, the vela worker keeps retrying.
    machine.succeed("ip addr del 100.100.1.1/32 dev lo")
    machine.succeed("systemctl start --no-block restic-backups-vaultwarden")
    machine.wait_until_succeeds("systemctl show -P ActiveState restic-backups-vaultwarden-vela | grep -x activating")
    machine.succeed("systemctl stop restic-backups-vaultwarden")
    machine.succeed("systemctl show -P ActiveState restic-backups-vaultwarden-vela | grep -Ex 'inactive|failed'")
  '';
}
