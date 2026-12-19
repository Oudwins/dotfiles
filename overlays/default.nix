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

    # claude-agent-acp from the fork that shows Claude's words between tool
    # calls (narration) as the reply instead of thinking, for graphvim's chat.
    # Drop once nixpkgs' claude-agent-acp has agentclientprotocol/claude-agent-acp#1866
    # and its claude-code is new enough to emit narration_block_indexes.
    # No CLAUDE_CODE_EXECUTABLE wrapper: the Claude Code its SDK ships is new
    # enough to mark narration, which nixpkgs' claude-code may not be.
    claude-agent-acp = prev.claude-agent-acp.overrideAttrs (old: rec {
      version = "0.118.1-narration";
      src = final.fetchFromGitHub {
        owner = "Oudwins";
        repo = "claude-agent-acp";
        rev = "e7f787231aa4f04b7487f2d22521458fb3944c8d";
        hash = "sha256-627khWddHlzLB9VB1A8Rhcmli1y9JiF5GDeqIfUsIaQ=";
      };
      npmDeps = final.fetchNpmDeps {
        inherit src;
        name = "${old.pname}-${version}-npm-deps";
        hash = "sha256-IbD6CibSSLDW53OGTUQ6uB+KZcuBzJhWoA4w0g3N4xY=";
      };
      postInstall = "";
    });

    # Unfree, so CI builds it and fetches this patch. gitweb.gentoo.org was
    # down (503) on 2026-12-19; GitHub's gentoo mirror serves the same commit.
    # Drop once nixpkgs fetches it from somewhere else.
    cnijfilter2 = prev.cnijfilter2.overrideAttrs (old: {
      patches = map (
        patch:
        if final.lib.hasInfix "fno-common" (toString patch) then
          final.fetchpatch2 {
            url = "https://raw.githubusercontent.com/gentoo/gentoo/24688d64544b43f2c14be54531ad8764419dde09/net-print/cnijfilter2/files/cnijfilter2-5.80-fno-common.patch";
            hash = "sha256-ygAfS68100ducWsxeA2Q2eoE8cBFMVO7KiXn/RGIHFw=";
          }
        else
          patch
      ) old.patches;
    });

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
