{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "caldav-mcp";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      ./go.sum
      (lib.fileset.fileFilter (file: file.hasExt "go") ./.)
    ];
  };

  vendorHash = "sha256-E4l/W/P2qvzhe75x0/ZL4z9/HotODmzrGa5yl7b20P0=";

  meta = {
    description = "Serves CalDAV calendars over MCP, taking the server and account from each request's headers";
    mainProgram = "caldav-mcp";
  };
}
