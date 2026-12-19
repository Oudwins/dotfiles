# Home-manager users on this host.
{ config, ... }:

let
  username = config.my.username;
in
{
  home-manager.users.${username} =
    {
      config,
      inputs,
      lib,
      ...
    }:
    {
      imports = [
        ./repositories.nix
        ../../users/tmx/home.nix
        ../../modules/home/darwin
        ../../modules/home/darwin/rustfs
        inputs.clips.homeManagerModules.default
      ];

      # Clips QA recordings, stored in a local RustFS bucket.
      sops.secrets."rustfs/access-key" = { };
      sops.secrets."rustfs/secret-key" = { };
      services.rustfs = {
        accessKeyFile = config.sops.secrets."rustfs/access-key".path;
        secretKeyFile = config.sops.secrets."rustfs/secret-key".path;
        buckets = [ "clips" ];
      };
      services.clips = {
        enable = true;
        environment = {
          CLIPS_TRANSCRIPTION_PROVIDER = "elevenlabs";
          S3_ENDPOINT = "http://${config.services.rustfs.address}";
          S3_BUCKET = "clips";
          S3_REGION = "us-east-1";
        };
        secretFiles = {
          ELEVENLABS_API_KEY = config.sops.secrets."elevenlabs/api_key".path;
          S3_ACCESS_KEY_ID = config.services.rustfs.accessKeyFile;
          S3_SECRET_ACCESS_KEY = config.services.rustfs.secretKeyFile;
        };
      };
      # Connect it once with OAuth in Executor.
      services.executor.mcpServers.clips = {
        name = "Clips";
        description = "QA recordings: transcripts, frames and browser context";
        endpoint = "http://127.0.0.1:${toString config.services.clips.port}/_agent-native/mcp";
        authentication = "oauth2";
      };
      my.dashboard.services.clips = {
        label = "Clips";
        description = "QA screen recordings";
        url = "http://127.0.0.1:${toString config.services.clips.port}";
        category = "apps";
        icon = "mdi-record-rec";
      };

      # This value determines the Home Manager release that your configuration is
      # compatible with. This helps avoid breakage when a new Home Manager release
      # introduces backwards incompatible changes.
      #
      # You should not change this value, even if you update Home Manager. If you do
      # want to update the value, then make sure to first check the Home Manager
      # release notes.

      home.file.".docker/config.json".text = builtins.toJSON {
        auths = { };
        cliPluginsExtraDirs = [ "/opt/homebrew/lib/docker/cli-plugins" ];
        credHelpers = {
          "us-central1-docker.pkg.dev" = "gcloud";
        };
        currentContext = "colima";
      };

      sops.secrets."executor/ahrefs-token" = { };
      sops.secrets."executor/firecrawl-token" = { };
      sops.secrets."executor/inngest-token" = { };
      sops.secrets."executor/payload-token" = { };

      services.executor.mcpServers = {
        ahrefs_mcp = {
          name = "Ahrefs MCP";
          endpoint = "https://api.ahrefs.com/mcp/mcp";
          authentication = "bearer";
          alternativeAuthentication = "oauth2";
          tokenTemplate = "header";
          tokenConnectionName = "localAhrefsMcp";
          tokenFile = config.sops.secrets."executor/ahrefs-token".path;
        };
        firecrawl_mcp = {
          name = "Firecrawl MCP";
          endpoint = "https://mcp.firecrawl.dev/v2/mcp";
          authentication = "bearer";
          alternativeAuthentication = "none";
          tokenTemplate = "header";
          tokenConnectionName = "rich";
          tokenFile = config.sops.secrets."executor/firecrawl-token".path;
        };
        grafana_mcp = {
          name = "Grafana MCP";
          description = "Grafana MCP";
          endpoint = "https://mcp.grafana.com/mcp";
          authentication = "oauth2";
        };
        inngest_mcp = {
          name = "Inngest MCP";
          endpoint = "https://api.inngest.com/mcp";
          authentication = "bearer";
          tokenTemplate = "header";
          tokenConnectionName = "production";
          tokenFile = config.sops.secrets."executor/inngest-token".path;
        };
        meticulous_mcp = {
          name = "Meticulous MCP";
          description = "Meticulous MCP";
          endpoint = "https://app.meticulous.ai/api/mcp";
          authentication = "oauth2";
        };
        payload = {
          # Agent Vault adds the IAP credential alongside Payload's bearer token.
          endpoint = "http://127.0.0.1:28760/payload-production";
          authentication = "bearer";
          tokenTemplate = "header";
          tokenConnectionName = "prodpayload";
          tokenFile = config.sops.secrets."executor/payload-token".path;
        };
        # Slack has no dynamic client registration; its OAuth client (a Slack app's
        # id and secret) is added once in Executor, since a secret can't go here.
        slack_mcp = {
          name = "Slack MCP";
          description = "Slack MCP";
          endpoint = "https://mcp.slack.com/mcp";
          authentication = "oauth2";
        };
      };

      services.executor.openapiSpecs.elevenlabs = {
        name = "ElevenLabs API";
        spec = "https://api.elevenlabs.io/openapi.json";
        # The spec has no `servers` entry.
        baseUrl = "https://api.elevenlabs.io";
        tokenHeader = "xi-api-key";
        tokenPrefix = "";
        tokenFile = config.sops.secrets."elevenlabs/api_key".path;
        healthCheck = {
          operation = "user.getUserInfo";
          identityField = "email";
        };
      };

      home.sessionVariables =
        let
          home = config.home.homeDirectory;
          projectDirs = [
            "Documents"
            "Documents2"
          ];
          projects = [
            "dotfiles"
            "nix-secrets"
          ];
        in
        {
          OPENCODE_CONFIG = "${home}/.config/opencode/opencode.jsonc";
          OPENCODE_CONFIG_DIR = "${home}/.config/opencode";
          DOCKER_CLI_PLUGIN_EXTRA_DIRS = "/opt/homebrew/lib/docker/cli-plugins";
          GOOGLE_CLOUD_PROJECT = "xi-playground";
          CLOUD_ML_REGION = "us-east5";
          TERMINAL = "ghostty";
          EDITOR = "nvim";
          # this creates a string of "/home/tmx/projects:/home/tmx/{other_project_dir}"
          # This is used by a rofi script to open the code editor in that project
          CODE_PROJECTS_PARENT_DIRS = builtins.concatStringsSep ":" (map (dir: "${home}/${dir}") projectDirs);
          CODE_PROJECTS = builtins.concatStringsSep ":" (map (dir: "${home}/${dir}") projects);
        };

      # Preserve JSON quotes instead of nesting them in sessionVariables' double quotes.
      home.sessionVariablesExtra = ''
        export OPENCODE_CONFIG_CONTENT=${
          lib.escapeShellArg (
            builtins.toJSON {
              agent.ui-developer.model = "cc-proxy/claude-opus-5-5";
            }
          )
        }
      '';

      # Let Home Manager install and manage itself.
      programs.home-manager.enable = true;
    };
}
