{ pkgs, ... }:

{
  imports = [
    ../common
    ./desktop
    ./packages
    ./services
  ];

  programs.git = {
    package = pkgs.gitFull;
    settings.credential.helper = "libsecret";
  };
}
