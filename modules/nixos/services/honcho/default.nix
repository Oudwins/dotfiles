# Self-hosted Honcho memory server: its API, the deriver that reasons over
# messages in the background, and a pgvector Postgres. Embeddings come from
# this host's Ollama. Every container shares the host network and listens on
# loopback only, so Honcho runs without auth.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.honcho;
  toml = pkgs.formats.toml { };
  # v3.6.0, the release of the commit pkgs.hermes-plugin-honcho pins.
  image = "ghcr.io/plastic-labs/honcho@sha256:eb906a2d251aa48b22347e4465b40785ea7a84e2bfd1105780416bf1f0121099";
  dataDir = "/var/lib/honcho";
  dbPort = 5432;
  embeddingModel = "qwen3-embedding:0.6b";
  dbEnv = config.sops.templates."honcho-db.env".path;
  # The extensions upstream's database/init.sql creates.
  initSql = pkgs.writeText "honcho-init.sql" ''
    CREATE EXTENSION IF NOT EXISTS vector;
    CREATE EXTENSION IF NOT EXISTS pg_trgm;
    CREATE EXTENSION IF NOT EXISTS btree_gin;
  '';
  honcho = {
    inherit image;
    environmentFiles = cfg.environmentFiles ++ [ dbEnv ];
    volumes = [ "${toml.generate "honcho-config.toml" cfg.settings}:/app/config.toml:ro" ];
    dependsOn = [ "honcho-postgres" ];
    extraOptions = [ "--network=host" ];
  };
in
{
  imports = [
    (configLib.relativeToRoot "modules/nixos/services/containers")
    ./backup.nix
  ];

  options.services.honcho = {
    enable = lib.mkEnableOption "self-hosted Honcho memory server";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8000;
      description = "Loopback port of the Honcho API.";
    };

    settings = lib.mkOption {
      inherit (toml) type;
      default = { };
      description = "Honcho's config.toml; see config.toml.example upstream. Environment variables override it.";
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = "Env files with the LLM provider keys, such as LLM_OPENAI_API_KEY.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Generate it as hex: it goes into the connection URI unescaped.
    sops.secrets."honcho/db-password" = { };
    sops.templates."honcho-db.env".content =
      let
        password = config.sops.placeholder."honcho/db-password";
      in
      ''
        POSTGRES_PASSWORD=${password}
        DB_CONNECTION_URI=postgresql+psycopg://postgres:${password}@127.0.0.1:${toString dbPort}/postgres
      '';

    services.ollama = {
      enable = true;
      loadModels = [ embeddingModel ];
    };

    services.honcho.settings.embedding = {
      VECTOR_DIMENSIONS = 1024;
      # Ollama truncates input past its 4096-token context without an error.
      # Honcho counts with tiktoken, not the model's tokenizer, so chunk well
      # below that.
      MAX_INPUT_TOKENS = 3072;
      model_config = {
        transport = "openai";
        model = embeddingModel;
        # 1024 is the model's native size, so there is nothing to truncate.
        dimensions_mode = "never";
        overrides = {
          base_url = "http://127.0.0.1:${toString config.services.ollama.port}/v1";
          # Ollama ignores the key, but the OpenAI client needs one.
          api_key = "ollama";
        };
      };
    };

    virtualisation.oci-containers.containers = {
      # Migrations create vector(1536) columns; configure_embeddings resizes
      # them to VECTOR_DIMENSIONS, which Honcho checks at startup.
      honcho-api = honcho // {
        entrypoint = "/bin/sh";
        cmd = [
          "-c"
          "/app/.venv/bin/python scripts/provision_db.py && /app/.venv/bin/python scripts/configure_embeddings.py --yes && exec /app/.venv/bin/fastapi run --host 127.0.0.1 --port ${toString cfg.port} src/main.py"
        ];
      };

      honcho-deriver = honcho // {
        entrypoint = "/app/.venv/bin/python";
        cmd = [
          "-m"
          "src.deriver"
        ];
        dependsOn = honcho.dependsOn ++ [ "honcho-api" ];
      };

      honcho-postgres = {
        image = "pgvector/pgvector@sha256:b513c48566e4777cd3370451400000c78eda6a08131d68f4c31d4a76f27bd8fd"; # pg17
        cmd = [
          "postgres"
          "-c"
          "listen_addresses=127.0.0.1"
          "-c"
          "port=${toString dbPort}"
        ];
        environmentFiles = [ dbEnv ];
        volumes = [
          "${dataDir}/postgres:/var/lib/postgresql/data"
          "${initSql}:/docker-entrypoint-initdb.d/init.sql:ro"
        ];
        extraOptions = [ "--network=host" ];
      };
    };
  };
}
