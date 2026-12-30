# VM test of modules/nixos/services/hermes-agent/artifacts.nix: the hermes
# user runs the `artifact` in its home's ~/.local/bin, which publishes to this
# host's artifacts site through the loopback site that adds the token. Run from
# the repo root:
#
#   nix build -L --impure --expr 'import ./tests/hermes-artifacts.nix { }'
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
    inherit lib;
    inherit (flake.inputs) secrets;
  };
  host = "artifacts.r.test";
  rawHost = "artifacts-raw.r.test";
  token = "test-upload-token";
  # The shared secrets file, encrypted to a throwaway age key.
  testSecrets =
    pkgs.runCommand "hermes-artifacts-test-secrets"
      {
        nativeBuildInputs = [
          pkgs.age
          pkgs.sops
        ];
      }
      ''
            mkdir $out
            age-keygen -o $out/key.txt 2>/dev/null
            cat > artifacts.yaml <<'EOF'
        artifacts:
          token: ${token}
          rustfs-secret-key: test-artifacts-secret
          rustfs-env: |
            RUSTFS_ACCESS_KEY=test-root
            RUSTFS_SECRET_KEY=test-root-secret
        EOF
            sops encrypt --age "$(age-keygen -y $out/key.txt)" artifacts.yaml > $out/artifacts.yaml
      '';
in
pkgs.testers.runNixOSTest {
  name = "hermes-artifacts";
  node.specialArgs = {
    inherit (flake) inputs;
    inherit configLib;
  };

  nodes.machine = {
    imports = [
      ../modules/shared/my.nix
      ../modules/shared/dashboard
      ../modules/nixos/services/artifacts
      ../modules/nixos/services/hermes-agent/artifacts.nix
      flake.inputs.hermes-agent.nixosModules.default
      flake.inputs.sops-nix.nixosModules.sops
    ];
    # Declared by roles/server on real hosts.
    options.my.server.location = lib.mkOption { type = lib.types.str; };
    config = {
      my.domain = "test";
      my.server.location = "r";
      my.tailnet = "test.ts.net";
      virtualisation.memorySize = 2048;

      # Hermes itself isn't run; only its user and state directory are needed.
      users.groups.hermes = { };
      users.users.hermes = {
        isSystemUser = true;
        group = "hermes";
        home = "/var/lib/hermes/home";
        createHome = true;
        shell = pkgs.bash;
      };

      environment.etc."sops-test-key.txt".source = "${testSecrets}/key.txt";
      system.activationScripts.setupSecrets.deps = [ "etc" ];
      sops.age.keyFile = "/etc/sops-test-key.txt";
      sops.age.sshKeyPaths = [ ];
      sops.gnupg.sshKeyPaths = [ ];
      sops.secrets =
        lib.genAttrs [ "artifacts/rustfs-env" "artifacts/rustfs-secret-key" "artifacts/token" ]
          (_: {
            sopsFile = lib.mkForce "${testSecrets}/artifacts.yaml";
          });

      # No certificates in the test: serve the sites over plain HTTP.
      services.nginx.virtualHosts = lib.genAttrs [ host rawHost ] (_: {
        useACMEHost = lib.mkForce null;
        addSSL = lib.mkForce false;
      });
    };
  };

  testScript = ''
    import re

    machine.wait_for_unit("artifact-upload.service")
    machine.wait_for_unit("nginx.service")
    machine.wait_for_open_port(8096)

    def hermes(command):
        return machine.succeed(f"su hermes -c 'cd /tmp && PATH=$HOME/.local/bin:$PATH {command}'").strip()

    with subtest("the site's /_upload/ still needs the token"):
        status = machine.succeed("curl -s -o /dev/null -w '%{http_code}' -X PUT --data x -H 'Host: ${host}' http://127.0.0.1/_upload/x/index.html")
        assert status == "401", status

    with subtest("hermes publishes without holding the token"):
        machine.succeed(
            "mkdir -p /tmp/Report",
            "echo '<h1>Hermes</h1>' > /tmp/Report/index.html",
            "chmod -R a+rX /tmp/Report",
        )
        machine.fail("su hermes -c 'cat /run/secrets/artifacts/token'")
        url = hermes("artifact publish /tmp/Report")
        match = re.fullmatch(r"https://${host}/(report-[0-9a-f]{8})/", url)
        assert match, url
        body = machine.succeed(f"curl -s -H 'Host: ${rawHost}' http://127.0.0.1/{match.group(1)}/@1/")
        assert "<h1>Hermes</h1>" in body, body
        assert match.group(1) in hermes("artifact list"), "artifact list"
  '';
}
