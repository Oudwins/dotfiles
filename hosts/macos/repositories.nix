# Clone missing projects on activation; existing checkouts are never modified.
{
  config,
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
  home.activation.cloneRepositories = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    export PATH="${
      lib.makeBinPath [
        pkgs.git
        pkgs.openssh
      ]
    }:$PATH"
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        directory: url:
        let
          destination = "${config.home.homeDirectory}/${directory}";
        in
        ''
          if [[ ! -e ${lib.escapeShellArg destination} && ! -L ${lib.escapeShellArg destination} ]]; then
            run mkdir -p -- ${lib.escapeShellArg (builtins.dirOf destination)}
            run env GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=10" \
              git -c credential.interactive=false clone -- ${lib.escapeShellArg url} ${lib.escapeShellArg destination} \
              || warnEcho ${lib.escapeShellArg "Failed to clone ${directory}; retrying on next activation."}
          fi
        ''
      ) repositories
    )}
  '';
}
