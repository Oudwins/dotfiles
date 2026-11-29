# This file defines overlays
{inputs, ...}: {
  # This one brings our custom packages from the 'pkgs' directory
  additions = final: _prev: import ../pkgs final.pkgs;

  # This one contains whatever you want to overlay
  # You can change versions, add patches, set compilation flags, anything really.
  # https://nixos.wiki/wiki/Overlays
  modifications = final: prev: {
    # himalaya 3, the first with `himalaya mcp`; nixpkgs has 2.2.1 at most.
    # Drop once nixpkgs ships 3.x.
    himalaya = final.callPackage ../pkgs/himalaya/package.nix { };
    # Cached build; see the nixpkgs-collabora input in flake.nix
    collabora-online =
      inputs.nixpkgs-collabora.legacyPackages.${final.stdenv.hostPlatform.system}.collabora-online;
    # example = prev.example.overrideAttrs (oldAttrs: rec {
    # ...
    # });

    # Per-client user allowlist (modules/nixos/services/sso).
    tsidp = prev.tsidp.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../pkgs/tsidp/allowed-emails.patch ];
    });
  };

  # When applied, the unstable nixpkgs set (declared in the flake inputs) will
  # be accessible through 'pkgs.unstable'
  unstable-packages = final: _prev: {
    unstable = import inputs.nixpkgs-unstable {
      system = final.stdenv.hostPlatform.system;
      config.allowUnfree = true;
    };
  };
}
