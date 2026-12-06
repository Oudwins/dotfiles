{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "exit-node-control";
  version = "0.1.0";
  src = lib.cleanSource ./.;
  vendorHash = "sha256-NbuvbsmNbz3aKdjyyfpkbi52yRhXl473j3LvAUDn3L8=";
  env.CGO_ENABLED = 0;

  meta = {
    description = "Switches a tailscaled's exit node from a web page and over MCP";
    mainProgram = "exit-node-control";
    platforms = lib.platforms.linux;
  };
}
