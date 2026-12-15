{
  lib,
  buildGo127Module,
  fetchFromGitHub,
}:

buildGo127Module rec {
  pname = "cli-proxy-api";
  version = "8.1.27";

  src = fetchFromGitHub {
    owner = "router-for-me";
    repo = "CLIProxyAPI";
    tag = "v${version}";
    hash = "sha256-4nhuKLSXxOGsvG6fo2JjPFkygLrebp+VoMbThZmCE1s=";
  };

  vendorHash = "sha256-WUbMD30d1CU1KWFey8dIG0K/lO4TCObiuDJowITRwk8=";
  subPackages = [ "cmd/server" ];
  ldflags = [
    "-s"
    "-w"
    "-X main.Version=${version}"
  ];

  postInstall = ''
    mv "$out/bin/server" "$out/bin/cli-proxy-api"
    install -Dm644 config.example.yaml "$out/share/cli-proxy-api/config.example.yaml"
  '';

  meta = {
    description = "OpenAI, Gemini and Claude compatible proxy for CLI subscriptions";
    homepage = "https://github.com/router-for-me/CLIProxyAPI";
    license = lib.licenses.mit;
    mainProgram = "cli-proxy-api";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
}
