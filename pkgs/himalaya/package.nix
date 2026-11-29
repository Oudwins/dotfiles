# Himalaya 3, the first release with `himalaya mcp`; overlays/ swaps it in for
# nixpkgs' himalaya.
{
  lib,
  rustPlatform,
  fetchFromGitHub,
}:

rustPlatform.buildRustPackage (finalAttrs: {
  pname = "himalaya";
  version = "3.0.0";

  src = fetchFromGitHub {
    owner = "pimalaya";
    repo = "himalaya";
    tag = "v${finalAttrs.version}";
    hash = "sha256-cFWCnXgFFQ8ciyhGhJXRKaOvCRBDtuUMBjZSsgLAQio=";
  };

  cargoHash = "sha256-uMdU0l5A/BYPNyJt1Oh2MH+0xTxwwpZ9W6u/mH8a+Zk=";

  # The tests reach for a live mail server.
  doCheck = false;

  meta = {
    description = "CLI to manage emails";
    homepage = "https://github.com/pimalaya/himalaya";
    license = with lib.licenses; [
      asl20
      mit
    ];
    mainProgram = "himalaya";
  };
})
