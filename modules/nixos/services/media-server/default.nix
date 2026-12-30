{
  imports = [
    ./custom.nix
    ./arr-sso.nix
    ./music.nix
    ./musicgrabber.nix
  ];
  config.my.media_server.enable = true;
}
