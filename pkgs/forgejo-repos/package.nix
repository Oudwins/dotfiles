{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "forgejo-repos";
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
    description = "Brings Forgejo in line with the repos services.forgejo.repos declares";
    mainProgram = "forgejo-repos";
    platforms = lib.platforms.linux;
  };
}
