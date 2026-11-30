{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "whatsapp-mcp";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      ./go.sum
      (lib.fileset.fileFilter (file: file.hasExt "go") ./.)
    ];
  };

  vendorHash = "sha256-0kjPAN6uxq6Z/akbLp7UCY4feUr2Hmi4+C+MRCc9GK4=";

  meta = {
    description = "Links WhatsApp accounts as companion devices and serves their messages over MCP";
    mainProgram = "whatsapp-mcp";
    platforms = lib.platforms.linux;
  };
}
