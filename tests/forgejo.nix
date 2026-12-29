# VM test of modules/nixos/services/forgejo next to modules/nixos/services/gitea:
# forgejo-repos imports Gitea's repos (history, tags and LFS objects; private
# and empty ones too) and creates none empty while the import can't run. It
# creates the declared repos with their settings, a pull mirror and a push
# mirror, puts drifted settings back, and leaves a repo made in the UI alone.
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
  password = "gitea-password";
  passwordFile = pkgs.writeText "gitea-password" password;
in
pkgs.testers.runNixOSTest {
  name = "forgejo";
  node.specialArgs = {
    inherit (flake) inputs;
    inherit configLib;
  };

  nodes.machine =
    { config, ... }:
    {
      imports = [
        ../modules/shared/my.nix
        ../modules/shared/dashboard
        ../modules/nixos/core/restic-backup.nix
        ../modules/nixos/services/gitea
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
          pkgs.git-lfs
          pkgs.jq
          config.services.gitea.package
        ];

        services.nginx.virtualHosts."gitea.r.test" = noTls;
        services.nginx.virtualHosts."forgejo.r.test" = noTls;

        services.forgejo.importFromGitea = true;
        services.forgejo.adminPasswordFile = toString (pkgs.writeText "forgejo-admin" "forgejo-password");
        services.forgejo.repos = {
          # Declared only for a setting: still imported from Gitea.
          "tmx/lfs-repo".settings.has_wiki = false;
          "tmx/declared" = {
            settings = {
              description = "Declared";
              private = true;
              has_wiki = false;
            };
            pushMirrors = [
              {
                remote_address = "http://localhost:${toString config.services.gitea.settings.server.HTTP_PORT}/tmx/push-target.git";
                remote_username = "tmx";
                passwordFile = toString passwordFile;
                sync_on_commit = false;
              }
            ];
          };
          "tmx/pulled" = {
            settings.description = "Pulled";
            migrate = {
              clone_addr = "http://localhost:${toString config.services.gitea.settings.server.HTTP_PORT}/tmx/plain.git";
              mirror = true;
            };
          };
        };
      };
    };

  testScript = ''
    import json

    gitea = "http://localhost:3535"
    forgejo = "http://localhost:3536"

    def sh(command):
        return machine.succeed(f"set -euo pipefail; {command}")

    def gitea_api(method, path, body=None):
        data = f"-d '{json.dumps(body)}'" if body is not None else ""
        out = sh(f"curl -sSf -X {method} -u tmx:${password} -H 'Content-Type: application/json' {data} {gitea}/api/v1{path}")
        return json.loads(out) if out.strip() else None

    def forgejo_api(method, path, body=None):
        data = f"-d '{json.dumps(body)}'" if body is not None else ""
        out = sh(
            f"curl -sSf -X {method} -H \"Authorization: token $(cat /var/lib/forgejo/nix-repos-token)\" "
            f"-H 'Content-Type: application/json' {data} {forgejo}/api/v1{path}"
        )
        return json.loads(out) if out.strip() else None

    def refs(url):
        return sorted(l for l in sh(f"git ls-remote {url}").splitlines() if "refs/pull" not in l)

    machine.wait_for_unit("gitea.service")
    machine.wait_for_unit("forgejo.service")

    with subtest("Without Gitea's token, forgejo-repos runs but creates no empty repo"):
        # Gitea has no user to make the token for yet.
        machine.wait_until_succeeds("journalctl -u forgejo-repos -o cat | grep -q 'failed: gitea import'")
        for repo in ["declared", "lfs-repo"]:
            machine.fail(f"curl -sf -H \"Authorization: token $(cat /var/lib/forgejo/nix-repos-token)\" {forgejo}/api/v1/repos/tmx/{repo}")

    with subtest("Gitea has repos: LFS and private, branches and tags, empty"):
        sh("su gitea -s /bin/sh -c 'GITEA_WORK_DIR=/var/lib/gitea gitea admin user create --username tmx --password ${password} --email tmx@test --admin --must-change-password=false'")
        gitea_api("POST", "/user/repos", {"name": "lfs-repo", "private": True, "description": "Has LFS"})
        gitea_api("POST", "/user/repos", {"name": "plain"})
        gitea_api("POST", "/user/repos", {"name": "empty"})
        gitea_api("POST", "/user/repos", {"name": "push-target"})
        # plain (which tmx/pulled mirrors) has no LFS objects, so the only copy
        # of big.bin Forgejo can get is the private lfs-repo's.
        sh(
            "git lfs install && cd /tmp && git init -b main src && cd src "
            "&& git config user.email t@t && git config user.name t "
            "&& echo hi > README && git add . && git commit -m one "
            "&& git checkout -b feature && echo two >> README && git commit -am two && git tag v1 && git checkout main "
            "&& git push http://tmx:${password}@localhost:3535/tmx/plain.git main feature v1 "
            "&& git lfs track '*.bin' && head -c 100000 /dev/urandom > big.bin && git add . && git commit -m lfs "
            "&& git push http://tmx:${password}@localhost:3535/tmx/lfs-repo.git main feature v1"
        )

    with subtest("forgejo-repos imports Gitea and creates the declared repos"):
        machine.succeed("systemctl restart forgejo-gitea-token forgejo-repos")
        print(machine.succeed("journalctl -u forgejo-repos -o cat"))
        token = sh("cat /var/lib/forgejo/nix-repos-token").strip()
        fj = f"http://tmx:{token}@localhost:3536"
        gt = "http://tmx:${password}@localhost:3535"

        assert refs(f"{gt}/tmx/lfs-repo.git") == refs(f"{fj}/tmx/lfs-repo.git")
        assert refs(f"{gt}/tmx/plain.git") == refs(f"{fj}/tmx/plain.git")
        repo = forgejo_api("GET", "/repos/tmx/lfs-repo")
        assert repo["private"] and repo["description"] == "Has LFS" and repo["default_branch"] == "main", repo
        assert forgejo_api("GET", "/repos/tmx/empty")["empty"]
        # /media serves the LFS object behind the pointer.
        sh(f"curl -sSf {fj}/api/v1/repos/tmx/lfs-repo/media/big.bin | cmp - /tmp/src/big.bin")

        declared = forgejo_api("GET", "/repos/tmx/declared")
        assert declared["private"] and declared["description"] == "Declared" and not declared["has_wiki"], declared
        pulled = forgejo_api("GET", "/repos/tmx/pulled")
        assert pulled["mirror"] and pulled["description"] == "Pulled", pulled
        assert refs(f"{gt}/tmx/plain.git") == refs(f"{fj}/tmx/pulled.git")

    with subtest("The push mirror pushes to Gitea"):
        mirrors = forgejo_api("GET", "/repos/tmx/declared/push_mirrors")
        assert [m["remote_address"] for m in mirrors] == [f"{gitea}/tmx/push-target.git"], mirrors
        sh(f"cd /tmp/src && git push {fj}/tmx/declared.git main")
        forgejo_api("POST", "/repos/tmx/declared/push_mirrors-sync")
        machine.wait_until_succeeds(f"git ls-remote {gt}/tmx/push-target.git | grep -q refs/heads/main", timeout=60)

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
        sh(f"curl -sSf -u tmx:forgejo-password {forgejo}/api/v1/user")
        forgejo_api("PATCH", "/admin/users/tmx", {"login_name": "tmx", "source_id": 0, "password": "changed-in-ui"})
        sh(f"curl -sSf -u tmx:changed-in-ui {forgejo}/api/v1/user")
        machine.succeed("systemctl restart forgejo-repos")
        sh(f"curl -sSf -u tmx:forgejo-password {forgejo}/api/v1/user")
        machine.fail("journalctl -u forgejo-repos -o cat | grep -i password")
  '';
}
