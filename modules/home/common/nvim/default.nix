{
  config,
  pkgs,
  lib,
  ...
}:

let
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  # isDarwin = pkgs.stdenv.isDarwin;
  # On NixOS we use unstable overlay, on Darwin pkgs is already unstable
  neovimPkg = if pkgs ? unstable then pkgs.unstable.neovim else pkgs.neovim;
in
{
  home.packages =
    with pkgs;
    [
      # agents
      gh # used to auto create PRs
      # nvim
      neovimPkg
      nil
      # conform formats Nix with this; `just lint` checks with the same package
      nixfmt
      fd
      unzip
      ripgrep
      gnumake
      # nvim-treesitter (main) builds parsers with this
      tree-sitter
      # marksman lsp requires this
      icu

      # compilers
      gcc
      # Dev
      go
      gotools
      gopls
      nodejs
      # Note: corepack is included in nodejs
      bun
      python3
      typescript
      vscode-langservers-extracted
      markdownlint-cli
      # Rust (require for some nvim pkgs)
      rustc
      cargo
    ]
    ++ lib.optionals isLinux [ xclip ];

  programs.neovim.extraPackages = [
    "gcc"
    "git"
    "make"
    "gnumake"
    "unzip"
    "ripgrep"
    "fd"
    "python3"
    "typescript"
    "markdownlint-cli"
    "icu"
    "nixd"
  ]
  ++ lib.optionals isLinux [ "xclip" ];

  # This makes it so telescope never ignores env files in search
  home.file.".ignore" = {
    text = ''
      !thoughts/*
      !.env*
      !*/.env*
      !NOTES.md
      !*/NOTES.md
      !playground/*
      !*/playground/*
    '';
  };
  # same as above but for ripgrep just in case
  home.file.".rgignore" = {
    text = ''
      !.env*
      !*/.env*
    '';
  };

  home.sessionVariables = lib.mkMerge [
    { CODE_EDITOR = "ghostty -e nvim"; }
    (lib.mkIf isLinux {
      # this is needed for marksman to find the lib on Linux
      LD_LIBRARY_PATH = "${pkgs.icu}/lib:$LD_LIBRARY_PATH";
    })
  ];
}
