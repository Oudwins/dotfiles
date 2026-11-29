# Review Nix code

## Errors

- **Swaps a package outside an overlay.** A module that sets `package = inputs.<pin>.legacyPackages.…` or builds its own package inline should instead override `pkgs.<name>` in an overlay, so modules keep using plain `pkgs.<name>` and option defaults.
- **Adds a nixpkgs pin without a reason.** An extra nixpkgs flake input needs a comment saying why it exists and when to remove it.

## Flags

- **Permits an insecure package.** `permittedInsecurePackages` makes CI and hosts compile the package from source, because Hydra doesn't cache insecure packages (libreoffice took about 4 hours). Ask whether an overlay pinning a nixpkgs rev where cache.nixos.org has built it would work instead.
