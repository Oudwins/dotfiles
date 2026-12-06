{
  fetchFromGitHub,
  runCommand,
  python3Packages,
}:

let
  # The commit Hermes's plugin catalog pins (plugin-catalog/honcho.yaml). The
  # Honcho server image in modules/nixos/services/honcho is its release, v3.6.0.
  src = fetchFromGitHub {
    owner = "plastic-labs";
    repo = "honcho";
    rev = "894b88321872e01702a1aa638ddfdde6ad60f173";
    hash = "sha256-lt5WK8Fx2IIC5f6OMpTpcHIydw1V3Ryoytt6WBzsfkY=";
  };
in
# Hermes's Honcho memory provider. Override python3Packages with Hermes's own
# (services.hermes-agent.package.python.pkgs) to use honcho-ai with it.
runCommand "hermes-plugin-honcho"
  {
    passthru.honcho-ai = python3Packages.buildPythonPackage {
      pname = "honcho-ai";
      version = "2.9.0";
      pyproject = true;
      inherit src;
      sourceRoot = "${src.name}/sdks/python";
      build-system = [ python3Packages.setuptools ];
      # httpx, pydantic and certifi come from Hermes's venv; listing them here
      # would collide with it.
      dontCheckRuntimeDeps = true;
    };
    meta.description = "Hermes memory provider backed by Honcho";
  }
  ''
    cp -r ${src}/hermes-plugin-honcho $out
  ''
