{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  bitwarden-cli,
}:

buildNpmPackage (finalAttrs: {
  pname = "bitwarden-mcp-server";
  version = "2026.7.0";

  src = fetchFromGitHub {
    owner = "bitwarden";
    repo = "mcp-server";
    tag = "v${finalAttrs.version}";
    hash = "sha256-IYXRpqcJBPE9iZFZeTqZGhJUgUjgO8Di93IapXmDmFo=";
  };

  npmDepsHash = "sha256-rCK8vaZdsyOLgWRub54exa8TTgB7NeXjDnhlz5DBTOY=";

  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    wrapProgram $out/bin/mcp-server-bitwarden \
      --set BW_CLI_PATH ${lib.getExe bitwarden-cli}
  '';

  meta = {
    description = "Bitwarden MCP server, driving the bw CLI";
    homepage = "https://github.com/bitwarden/mcp-server";
    license = lib.licenses.gpl3Only;
    mainProgram = "mcp-server-bitwarden";
  };
})
