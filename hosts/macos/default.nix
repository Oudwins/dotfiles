{
  config,
  lib,
  pkgs,
  inputs,
  outputs,
  configLib,
  ...
}:

{
  imports = [
    inputs.home-manager-darwin.darwinModules.home-manager
    inputs.nix-homebrew.darwinModules.nix-homebrew
    ./home.nix
    ../../modules/darwin
    ../../roles/agents.nix
  ];

  # This Mac's account is still `tristan` (its short name and home were never
  # renamed). Drop this line once the old `tmx` Mac is retired and the account
  # is renamed.
  my.username = "tristan";

  services.cli-proxy-api.enable = true;
  services.cli-proxy-api.profile = "work";
  # Publishes to Claude Artifacts; log in once with `artifact -claude-login`.
  agents.artifacts = {
    enable = true;
    backend = "claude";
  };

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = { inherit inputs outputs configLib; };
  };

  nix-homebrew = {
    user = config.my.username;
    enable = true;
    enableRosetta = true;
    taps = {
      "homebrew/homebrew-core" = inputs.homebrew-core;
      "homebrew/homebrew-cask" = inputs.homebrew-cask;
      "homebrew/homebrew-bundle" = inputs.homebrew-bundle;
      "typesense/homebrew-tap" = inputs.homebrew-typesense;
      "ngrok/homebrew-ngrok" = inputs.homebrew-ngrok;
      "mongodb/homebrew-brew" = inputs.homebrew-mongodb;
    };
    mutableTaps = true;
    autoMigrate = true;
  };

  users.users.${config.my.username}.home = "/Users/${config.my.username}";
  home-manager.backupFileExtension = "backup";
  system.stateVersion = 6;
  system.primaryUser = config.my.username;
}
