{
  lib,
  buildGoModule,
  makeWrapper,
  sops,
}:

buildGoModule {
  pname = "mail-dns";
  version = "0.1.0";
  src = lib.cleanSource ./.;
  vendorHash = null;
  env.CGO_ENABLED = 0;

  # Reads the DKIM private keys from sops.
  nativeBuildInputs = [ makeWrapper ];
  postFixup = ''
    wrapProgram $out/bin/mail-dns --prefix PATH : ${lib.makeBinPath [ sops ]}
  '';

  meta = {
    description = "Publishes and checks the mail DNS records a mail host describes";
    mainProgram = "mail-dns";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
}
