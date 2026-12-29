# VM test of modules/nixos/services/forgejo: forgejo-repos creates the declared
# repos with their settings, a pull mirror and a push mirror (both to other
# repos of the same Forgejo), leaves nothing behind when a migration fails, puts
# drifted settings back, and leaves a repo made in the UI alone.
# Run from the repo root:
#
#   nix build -L --impure --expr 'import ./tests/forgejo.nix { }'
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
  noTls = {
    useACMEHost = lib.mkForce null;
    addSSL = lib.mkForce false;
  };
  password = "forgejo-password";
  passwordFile = toString (pkgs.writeText "forgejo-admin" password);
  url = "http://localhost:3536";
in
pkgs.testers.runNixOSTest {
  name = "forgejo";
  node.specialArgs = {
    inherit (flake) inputs;
    inherit configLib;
  };

  nodes.machine =
    { ... }:
    {
      imports = [
        ../modules/shared/my.nix
        ../modules/shared/dashboard
        ../modules/nixos/core/restic-backup.nix
        ../modules/nixos/services/forgejo
        flake.inputs.sops-nix.nixosModules.sops
      ];
      # Declared by modules/nixos/core/sops and roles/server on real hosts.
      options.my.sops.enable = lib.mkEnableOption "";
      options.my.server.location = lib.mkOption { type = lib.types.str; };
      config = {
        my.domain = "test";
        my.email = "tmx@test";
        my.tailnet = "test.ts.net";
        my.server.location = "r";
        my.smtp.host = "localhost";
        my.smtp.passwordFile = toString (pkgs.writeText "smtp" "unused");
        virtualisation.memorySize = 2048;
        environment.systemPackages = [
          pkgs.git
          pkgs.jq
        ];

        services.nginx.virtualHosts."forgejo.r.test" = noTls;

        # The mirrors' remotes are on localhost.
        services.forgejo.settings.migrations.ALLOW_LOCALNETWORKS = true;
        services.forgejo.adminPasswordFile = passwordFile;
        services.forgejo.repos = {
          "tmx/declared" = {
            settings = {
              description = "Declared";
              private = true;
              has_wiki = false;
            };
            pushMirrors = [
              {
                remote_address = "${url}/tmx/push-target.git";
                remote_username = "tmx";
                inherit passwordFile;
                sync_on_commit = false;
              }
            ];
          };
          "tmx/pulled" = {
            settings.description = "Pulled";
            migrate = {
              clone_addr = "${url}/tmx/plain.git";
              mirror = true;
            };
          };
        };
      };
    };

  testScript = ''
    import json

    forgejo = "${url}"

    def sh(command):
        return machine.succeed(f"set -euo pipefail; {command}")

    def forgejo_api(method, path, body=None):
        data = f"-d '{json.dumps(body)}'" if body is not None else ""
        out = sh(
            f"curl -sSf -X {method} -H \"Authorization: token $(cat /var/lib/forgejo/nix-repos-token)\" "
            f"-H 'Content-Type: application/json' {data} {forgejo}/api/v1{path}"
        )
        return json.loads(out) if out.strip() else None

    def refs(url):
        return sorted(l for l in sh(f"git ls-remote {url}").splitlines() if "refs/pull" not in l)

    machine.wait_for_unit("forgejo.service")

    with subtest("A failed migration leaves no repo behind"):
        # tmx/plain, which tmx/pulled mirrors, doesn't exist yet.
        machine.wait_until_succeeds("journalctl -u forgejo-repos -o cat | grep -q 'failed: tmx/pulled'")
        machine.fail(f"curl -sf -u tmx:${password} {forgejo}/api/v1/repos/tmx/pulled")
        declared = forgejo_api("GET", "/repos/tmx/declared")
        assert declared["private"] and declared["description"] == "Declared" and not declared["has_wiki"], declared

    fj = "http://tmx:${password}@localhost:3536"

    with subtest("The pull mirror is created once its source exists"):
        forgejo_api("POST", "/user/repos", {"name": "plain"})
        forgejo_api("POST", "/user/repos", {"name": "push-target"})
        sh(
            "git init -b main /tmp/src && cd /tmp/src "
            "&& git config user.email t@t && git config user.name t "
            "&& echo hi > README && git add . && git commit -m one "
            "&& git checkout -b feature && echo two >> README && git commit -am two && git tag v1 && git checkout main "
            f"&& git push {fj}/tmx/plain.git main feature v1"
        )
        machine.succeed("systemctl restart forgejo-repos")
        pulled = forgejo_api("GET", "/repos/tmx/pulled")
        assert pulled["mirror"] and pulled["description"] == "Pulled", pulled
        plain_refs = refs(f"{fj}/tmx/plain.git")
        assert any("refs/tags/v1" in l for l in plain_refs), plain_refs
        assert refs(f"{fj}/tmx/pulled.git") == plain_refs

    with subtest("The push mirror pushes"):
        mirrors = forgejo_api("GET", "/repos/tmx/declared/push_mirrors")
        assert [m["remote_address"] for m in mirrors] == [f"{forgejo}/tmx/push-target.git"], mirrors
        sh(f"cd /tmp/src && git push {fj}/tmx/declared.git main")
        forgejo_api("POST", "/repos/tmx/declared/push_mirrors-sync")
        machine.wait_until_succeeds(f"git ls-remote {fj}/tmx/push-target.git | grep -q refs/heads/main", timeout=60)

    with subtest("A rerun restores declared settings and leaves other repos alone"):
        forgejo_api("POST", "/admin/users/tmx/repos", {"name": "from-ui", "description": "UI"})
        forgejo_api("PATCH", "/repos/tmx/declared", {"description": "Drifted", "has_wiki": True})
        forgejo_api("PATCH", "/repos/tmx/plain", {"description": "Edited in UI"})
        machine.succeed("systemctl restart forgejo-repos")
        declared = forgejo_api("GET", "/repos/tmx/declared")
        assert declared["description"] == "Declared" and not declared["has_wiki"], declared
        assert forgejo_api("GET", "/repos/tmx/from-ui")["description"] == "UI"
        assert forgejo_api("GET", "/repos/tmx/plain")["description"] == "Edited in UI"
        assert len(forgejo_api("GET", "/repos/tmx/declared/push_mirrors")) == 1

    with subtest("The admin signs in with the declared password, which stays out of the journal"):
        sh(f"curl -sSf -u tmx:${password} {forgejo}/api/v1/user")
        forgejo_api("PATCH", "/admin/users/tmx", {"login_name": "tmx", "source_id": 0, "password": "changed-in-ui"})
        sh(f"curl -sSf -u tmx:changed-in-ui {forgejo}/api/v1/user")
        machine.succeed("systemctl restart forgejo-repos")
        sh(f"curl -sSf -u tmx:${password} {forgejo}/api/v1/user")
        machine.fail("journalctl -u forgejo-repos -o cat | grep -i password")
  '';
}
