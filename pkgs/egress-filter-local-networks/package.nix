{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "egress-filter-local-networks";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      ./main.go
    ];
  };

  vendorHash = null;

  meta = {
    description = "Lists the networks this machine reaches directly, for services.egress-filter";
    mainProgram = "egress-filter-local-networks";
    platforms = lib.platforms.linux;
  };
}
