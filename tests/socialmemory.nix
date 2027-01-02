# VM tests of modules/nixos/services/socialmemory: the app with its PostgreSQL
# and PowerSync containers behind nginx, and its backups. Run from the repo root:
#
#   nix build -L --impure --expr 'import ./tests/socialmemory.nix { }'
{
  flake ? builtins.getFlake (toString ../.),
  system ? "x86_64-linux",
}:

let
  pkgs = import flake.inputs.nixpkgs {
    inherit system;
    overlays = builtins.attrValues flake.outputs.overlays;
  };
  inherit (pkgs) lib;
  configLib = import ../lib {
    inherit lib configLib;
    inherit (flake.inputs) secrets;
  };
  host = "memory.t.test";
  syncHost = "memory-sync.t.test";
  # Every secret, encrypted to a throwaway age key.
  testSecrets =
    pkgs.runCommand "socialmemory-test-secrets"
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
        socialmemory:
          auth-secret: made-up-secret-for-this-test-only-0123456789
          db-password: 0123456789abcdef
          elevenlabs-api-key: unused
          rustfs-secret-key: unused
        restic:
          password: example
          repo: /b2
          environment: RESTIC_PROGRESS_FPS=1
        EOF
            sops encrypt --age "$(age-keygen -y $out/key.txt)" secrets.yaml > $out/secrets.yaml
            openssl req -x509 -newkey rsa:2048 -nodes -days 36500 -subj /CN=${host} \
              -addext subjectAltName=DNS:${host},DNS:${syncHost} -keyout $out/tls.key -out $out/tls.crt 2>/dev/null
      '';
  # The VM has no network to pull the module's image from.
  postgresImage = pkgs.dockerTools.pullImage {
    imageName = "postgres";
    imageDigest = "sha256:6ffe8a1f493d046f17c6ba72238347d9b9c63bf90d1dd385ecee394942eaf8bc";
    hash = "sha256-NNIKJjs4FQQXgXoLh/ZQ8og9MY1e/GQaWgfiq0U3RM0=";
    finalImageTag = "18.7";
  };

  machine = { config, ... }: {
    imports = [
      flake.inputs.sops-nix.nixosModules.sops
      ../modules/shared/my.nix
      ../modules/nixos/core/restic-backup.nix
      ../modules/shared/dashboard
      ../modules/nixos/services/socialmemory
    ];
    # Declared by modules/nixos/core/sops and roles/server on real hosts.
    options.my.sops.enable = lib.mkEnableOption "SOPS";
    options.my.server.location = lib.mkOption { type = lib.types.str; };
    config = {
      my.domain = "test";
      my.server.location = "t";
      my.sops.enable = true;
      # Only "B2", a local repository here.
      my.restic.rustfsTargets = [ ];
      my.resticBackup.socialmemory.extraConfig.timerConfig = null;

      virtualisation = {
        cores = 2;
        memorySize = 3072;
        diskSize = 6144;
        oci-containers.containers.socialmemory-postgres.imageFile = postgresImage;
      };

      environment.etc."restore-socialmemory".source =
        lib.getExe config.my.resticBackup.socialmemory.restoreApplication;

      # sops-nix won't read a key from the store, so it's installed to /etc first.
      environment.etc."sops-test-key.txt".source = "${testSecrets}/key.txt";
      system.activationScripts.setupSecrets.deps = [ "etc" ];
      sops = {
        age.keyFile = "/etc/sops-test-key.txt";
        age.sshKeyPaths = [ ];
        gnupg.sshKeyPaths = [ ];
        defaultSopsFile = "${testSecrets}/secrets.yaml";
        secrets."socialmemory/rustfs-secret-key".sopsFile = lib.mkForce "${testSecrets}/secrets.yaml";
      };

      networking.hosts."127.0.0.1" = [
        host
        syncHost
      ];
      security.pki.certificateFiles = [ "${testSecrets}/tls.crt" ];
      services.nginx.virtualHosts = lib.genAttrs [ host syncHost ] (_: {
        useACMEHost = lib.mkForce null;
        sslCertificate = "${testSecrets}/tls.crt";
        sslCertificateKey = "${testSecrets}/tls.key";
      });
    };
  };

  # Helpers, and a machine with everything running.
  prelude = ''
    import json
    import shlex

    api = "https://${host}/api"
    powersync = "https://${syncHost}"


    def wait_until_up():
        machine.wait_for_unit("nginx.service")
        machine.wait_until_succeeds(f"curl -sf {api}/auth/get-session", timeout=300)
        machine.wait_until_succeeds(f"curl -sf {powersync}/probes/liveness", timeout=300)


    def post(path, body, cookie=""):
        output = machine.succeed(
            f"curl -s -i -w '\n%{{http_code}}' {api}/{path} -H 'content-type: application/json'"
            f" -H 'origin: https://${host}' -H {shlex.quote('cookie: ' + cookie)}"
            f" -d {shlex.quote(json.dumps(body))}"
        )
        response, status = output.rsplit("\n", 1)
        assert status == "200", output
        return response


    def sign(how):
        """Signs Alice "up" or "in", and returns her cookies."""
        response = post(
            f"auth/sign-{how}/email",
            {"name": "alice", "email": "alice@memory.test", "password": "made-up-password"},
        )
        return "; ".join(
            line.split(": ", 1)[1].split(";")[0]
            for line in response.splitlines()
            if line.lower().startswith("set-cookie: ")
        )


    def create_person(cookie, number, name):
        post(
            "trpc/person.create",
            {
                "json": {
                    "id": f"00000000-0000-4000-8000-00000000000{number}",
                    "recordedAt": "2026-01-01T00:00:00.000Z",
                    "firstName": name,
                }
            },
            cookie,
        )


    def wait_for_synced(cookie, name):
        """Returns what a phone receives, once that includes the name."""
        token = json.loads(
            machine.succeed(f"curl -sf {api}/auth/token -H {shlex.quote('cookie: ' + cookie)}")
        )["token"]
        for _ in range(40):
            # The stream stays open.
            received = machine.execute(
                f"curl -s --max-time 3 {powersync}/sync/stream -H 'content-type: application/json'"
                f" -H 'authorization: Token {token}' -d '{{\"raw_data\": true}}'"
            )[1]
            if name in received:
                return received
            machine.sleep(1)
        raise Exception(f"PowerSync never sent {name}: {received}")


    wait_until_up()
    alice = sign("up")
    create_person(alice, 1, "First")
    wait_for_synced(alice, "First")
  '';
in
pkgs.linkFarm "socialmemory-tests" (
  lib.mapAttrs
    (
      name: testScript:
      pkgs.testers.runNixOSTest {
        name = "socialmemory-${name}";
        node.specialArgs = {
          inherit (flake) inputs;
          inherit configLib;
        };
        nodes = { inherit machine; };
        testScript = prelude + testScript;
      }
    )
    {
      service = ''
        with subtest("phones learn the PowerSync URL"):
            assert powersync in machine.succeed(f"curl -sf {api}/trpc/server.info")

        with subtest("the web server and database only listen on loopback"):
            for port in [3000, 5433]:
                listening = machine.succeed(f"ss -tlnH 'sport = :{port}'").split("\n")[:-1]
                assert [line.split()[3] for line in listening] == [f"127.0.0.1:{port}"], listening

        with subtest("phones get an upload URL for recordings on vela"):
            recording = {"id": "00000000-0000-4000-8000-000000000009"}
            post(
                "trpc/recording.create",
                {
                    "json": {**recording, "startedAt": "2026-01-01T00:00:00.000Z"},
                    "meta": {"values": {"startedAt": ["Date"]}},
                },
                alice,
            )
            upload = post("trpc/recording.uploadUrl", {"json": {**recording, "index": 0}}, alice)
            assert "https://memory.vela.test/socialmemory/" in upload, upload

        with subtest("state survives a reboot"):
            machine.shutdown()
            wait_until_up()
            create_person(alice, 2, "Second")
            wait_for_synced(alice, "Second")
      '';

      backup = ''
        with subtest("back up while it runs"):
            machine.succeed("backups run socialmemory")
            snapshot = machine.succeed("backups snapshots socialmemory --from b2").split()[4]
            restore = (
                "echo socialmemory | script -qec"
                f" 'backups restore socialmemory --from b2 --snapshot {snapshot} --apply' /dev/null"
            )
            create_person(alice, 2, "Newer")
            wait_for_synced(alice, "Newer")

        with subtest("restore"):
            machine.succeed(restore, timeout=300)
            wait_until_up()
            assert "Newer" not in wait_for_synced(alice, "First")
            create_person(alice, 3, "Third")
            wait_for_synced(alice, "Third")

        with subtest("restore into a fresh install"):
            units = "socialmemory docker-socialmemory-powersync docker-socialmemory-postgres"
            machine.succeed(f"systemctl stop {units}", "rm -r /var/lib/socialmemory-postgres")
            machine.succeed(f"systemctl start {units}")
            wait_until_up()
            machine.succeed(restore, timeout=300)
            wait_until_up()
            wait_for_synced(sign("in"), "First")

        with subtest("a bad dump keeps the current data"):
            machine.succeed(
                "mkdir -p /bad/var/lib/socialmemory-backup",
                "head -c 20000 /var/lib/socialmemory-backup/postgres.dump"
                " > /bad/var/lib/socialmemory-backup/postgres.dump",
            )
            machine.fail("/etc/restore-socialmemory /bad", timeout=300)
            wait_until_up()
            wait_for_synced(sign("in"), "First")
      '';
    }
)
