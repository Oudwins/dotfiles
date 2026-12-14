# `setup-repos` clones missing projects; existing checkouts are never modified.
# Clones fetch old file versions and Git LFS files only when asked (`git lfs
# pull`), and four run at a time.
{
  configLib,
  lib,
  pkgs,
  ...
}:
let
  # Keep private repository names and URLs out of the public dotfiles repo.
  repositories = import (configLib.secretFile "soft/macos-repositories.nix");
in
{
  home.packages = [
    (pkgs.writeShellApplication {
      name = "setup-repos";
      runtimeInputs = [
        pkgs.git
        pkgs.openssh
      ];
      text = ''
        export GIT_LFS_SKIP_SMUDGE=1 GIT_TERMINAL_PROMPT=0
        export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=10"
        failures=$(mktemp)
        trap 'rm -f "$failures"' EXIT

        clone() {
          local destination="$HOME/$1" output
          echo "Cloning $1"
          mkdir -p -- "$(dirname -- "$destination")"
          if ! output=$(git -c credential.interactive=false clone --quiet --filter=blob:none -- "$2" "$destination" 2>&1); then
            printf 'Failed to clone %s:\n%s\n' "$1" "$output" >&2
            return 1
          fi
          echo "Cloned $1"
        }

        start() {
          if [[ -e $HOME/$1 || -L $HOME/$1 ]]; then
            return
          fi
          while (($(jobs -rp | wc -l) >= 4)); do
            wait -n || true
          done
          { clone "$@" || echo "$1" >>"$failures"; } &
        }

        ${lib.concatLines (
          lib.mapAttrsToList (
            directory: url:
            "start ${
              lib.escapeShellArgs [
                directory
                url
              ]
            }"
          ) repositories
        )}
        wait

        if [[ -s $failures ]]; then
          echo "Failed to clone:" >&2
          cat "$failures" >&2
          exit 1
        fi
      '';
    })
  ];
}
