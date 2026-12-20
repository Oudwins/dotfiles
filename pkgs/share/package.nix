{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "share";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      ./main.go
      ./main_test.go
    ];
  };

  vendorHash = null;

  meta = {
    description = "Publishes sets of files at temporary public URLs, through a Cloudflare Quick Tunnel that runs only while something is shared";
    mainProgram = "share";
    platforms = lib.platforms.linux;
  };
}
