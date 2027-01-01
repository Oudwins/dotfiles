{
  imports = [
    ./custom.nix
    ./arr-sso.nix
    ./backup.nix
    ./music.nix
    ./navidrome-backup.nix
    ./soulbeet.nix
  ];
  config.my.media_server.enable = true;
}
