{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "issue-inbox";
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
    description = "Files the problems a server finds in itself as issues in the homelab inbox";
    mainProgram = "issue-inbox";
    platforms = lib.platforms.linux;
  };
}
