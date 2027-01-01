{
  imports = [
    ./custom.nix
    ./arr-sso.nix
    ./music.nix
    ./navidrome-backup.nix
    ./soulbeet.nix
  ];
  config.my.media_server.enable = true;
}
