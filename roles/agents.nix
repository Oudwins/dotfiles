# Coding agents on a workstation: the LLM proxy (CLIProxyAPI), the Executor MCP
# gateway, Agent Vault, the PR review server and agent CLIs. This role is the
# only place these modules are imported and wired together. Import it from a
# host and, to use another machine's service instead of the local one, set:
#
#   services.cli-proxy-api.address = "https://tubby.<tailnet>.ts.net:8317"; # remote proxy
#   agents.executor.address = "https://executor.<tailnet>.ts.net/mcp"; # remote Executor
#
# Skills and commands live in agents/ and are linked by updateSymlinks.sh.
{
  config,
  configLib,
  lib,
  pkgs,
  isDarwin,
  ...
}:

let
  cfg = config.agents;
  user = config.my.username;
  inherit (config.my) forgejo;
  n8nHost = config.my.domains.n8n or null;
  # The profile of the proxy this host's agents use, local or remote.
  proxySecretsFile = config.services.cli-proxy-api.secretsFile;
  ownerEmail = "${user}@${config.my.domain}";
  # Agent Vault rejects IP-based service hosts, so the host must contain a letter.
  host = "[A-Za-z0-9.-]*[A-Za-z][A-Za-z0-9.-]*(:[0-9]+)?";
  address =
    pattern: example:
    lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "https?://${host}${pattern}");
      default = null;
      inherit example;
      description = "Remote endpoint to use instead of the local service, which is then disabled. Must be a hostname such as a Tailscale MagicDNS name, not an IP.";
    };
  # Agents reach each service through Agent Vault's router at
  # http://127.0.0.1:28760/<name>, which injects its credential. The entries in
  # home-files/tmx/.config/agent-vault/config.json read these variables.
  services = {
    # The port matches home-files/tmx/.cli-proxy-api/{personal,work}.yaml.
    llmproxy = {
      local = "http://llmproxy.localhost:8317";
      variable = "LLM_PROXY_URL";
      inherit (config.services.cli-proxy-api) address;
    };
    executor = {
      local = "http://executor.localhost:4788/mcp";
      variable = "EXECUTOR_MCP_URL";
      inherit (cfg.executor) address;
    };
  };
  endpoint =
    name: if services.${name}.address == null then services.${name}.local else services.${name}.address;
  origin = url: builtins.head (builtins.match "(https?://[^/]+).*" url);
  agentVaultConfig = lib.importJSON ../home-files/tmx/.config/agent-vault/config.json;
  # The artifacts site agents publish to: this host's own, or another's.
  artifactsUrl = lib.removeSuffix "/" (
    if cfg.artifacts.address == null then
      config.services.artifacts.url
        or (throw "agents.artifacts.address is null, so this host must import modules/nixos/services/artifacts")
    else
      cfg.artifacts.address
  );
  s3 = cfg.artifacts.backend == "s3";
  # The default backend; ARTIFACT_BACKEND overrides it. On s3, `artifact`
  # uploads through the router (agents.artifacts), which forwards to the site's
  # /_upload/.
  artifact = pkgs.runCommand "artifact" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    makeWrapper ${lib.getExe pkgs.artifact} $out/bin/artifact ${
      lib.escapeShellArgs (
        [
          "--set-default"
          "ARTIFACT_BACKEND"
          cfg.artifacts.backend
        ]
        ++ lib.optionals s3 [
          "--set-default"
          "ARTIFACT_UPLOAD_URL"
          "http://127.0.0.1:28760/artifacts/_upload"
          "--set-default"
          "ARTIFACT_PUBLIC_URL"
          artifactsUrl
        ]
      )
    }
  '';
in
{
  imports = [ ../modules/shared/cli-proxy-api ];

  options.agents = {
    # The router forwards subpaths only to targets without a path.
    executor.address = address "(/[^?#]*)?" "https://executor.example.ts.net/mcp";
    # Needs executor/cloudflare-token in the user's sops file.
    executor.cloudflare.enable = lib.mkEnableOption "the Cloudflare MCP in Executor, authenticated with an API token";
    # Needs a token in nix-secrets sops/shared/github.yaml.
    github.enable = lib.mkEnableOption "gh and git over https for every program, signed in with the shared GitHub token";
    # The s3 backend needs a token in nix-secrets sops/shared/artifacts.yaml, the
    # one the upload server checks. The claude backend needs `artifact -claude-login`.
    artifacts = {
      enable = lib.mkEnableOption "`artifact publish`, with Agent Vault injecting the upload server's token on s3";
      backend = lib.mkOption {
        type = lib.types.enum [
          "s3"
          "claude"
        ];
        default = "s3";
        description = "Default backend of `artifact`: s3 (an artifacts site) or claude (Claude Artifacts). ARTIFACT_BACKEND overrides it.";
      };
      # Null publishes to this host's own artifacts site, so the host must import
      # modules/nixos/services/artifacts.
      address = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "https?://${host}/?");
        default = null;
        example = "https://artifacts.r.example.com";
        description = "Another machine's artifacts site to publish to, instead of this host's own. Must be a hostname, not an IP.";
      };
    };
  };

  config = {
    home-manager.users.${user} =
      { config, ... }:
      {
        imports = [
          ../modules/home/common/executor
          ../modules/home/common/agent-vault
          ../modules/home/common/pr-review-server
          ../modules/home/common/npm-global
          ../modules/home/common/t3code
        ];

        # Agent Vault
        services.agent-vault = {
          enable = true;
          inherit ownerEmail;
          ownerPasswordFile = config.sops.secrets."agent-vault/owner-password".path;
          environment = lib.mapAttrs' (
            name: service: lib.nameValuePair service.variable (endpoint name)
          ) services;
          # MagicDNS names (remote services, the tailnet package registry) resolve
          # into Tailscale's CGNAT and IPv6 ranges, which Agent Vault blocks unless
          # allowlisted.
          networkAllowlist = [
            "100.64.0.0/10"
            "fd7a:115c:a1e0::/48"
          ];
        };
        sops.secrets."agent-vault/owner-password" = { };
        sops.secrets."elevenlabs/api_key" = { };
        # The same key CLIProxyAPI accepts; Agent Vault injects it into llmproxy requests.
        sops.secrets."cli-proxy-api/client-key" = {
          sopsFile = proxySecretsFile;
          key = "client-key";
        };

        # gh reads the token from hosts.yml whoever runs it (agents, the T3 Code
        # server, any service), and git over https gets it from gh.
        sops.secrets."github/token" = lib.mkIf cfg.github.enable {
          sopsFile = configLib.secretFile "sops/shared/github.yaml";
          key = "token";
        };
        sops.templates."gh-hosts.yml" = lib.mkIf cfg.github.enable {
          path = "${config.xdg.configHome}/gh/hosts.yml";
          content = ''
            github.com:
                oauth_token: ${config.sops.placeholder."github/token"}
                git_protocol: https
          '';
        };
        programs.git.settings.credential."https://github.com".helper =
          lib.mkIf cfg.github.enable "!${lib.getExe pkgs.gh} auth git-credential";

        # Artifacts: `artifact publish` holds no credentials; it uploads
        # through the router, which adds the token.
        services.agent-vault.settings = lib.mkIf (cfg.artifacts.enable && s3) {
          credentials.ARTIFACTS_TOKEN.file = config.sops.secrets."artifacts/token".path;
          services.artifacts = {
            target = artifactsUrl;
            headers.Authorization = "Bearer {{ ARTIFACTS_TOKEN }}";
          };
        };
        sops.secrets."artifacts/token" = lib.mkIf (cfg.artifacts.enable && s3) {
          sopsFile = configLib.secretFile "sops/shared/artifacts.yaml";
        };
        # Only hosts with `artifact` get its skill, in the same skills
        # directories updateSymlinks.sh links agents/skills into.
        home.file = lib.mkIf cfg.artifacts.enable (
          lib.genAttrs [ ".agents/skills/artifacts" ".claude/skills/artifacts" ] (_: {
            source = ../agents/nix-skills/artifacts;
          })
        );

        # Executor MCP gateway
        sops.secrets."executor/token" = { };
        sops.secrets."executor/cloudflare-token" = lib.mkIf cfg.executor.cloudflare.enable { };
        # The issues-only token servers file the homelab issue inbox with
        # (modules/nixos/services/issue-inbox).
        sops.secrets."forgejo-inbox/token" = {
          sopsFile = configLib.secretFile "sops/shared/forgejo-inbox.yaml";
          key = "token";
        };
        services.executor = {
          enable = lib.mkDefault (cfg.executor.address == null);
          authTokenFile = config.sops.secrets."executor/token".path;
          dataDir = "${config.home.homeDirectory}/.executor";
          scopeDir = "${config.home.homeDirectory}/.executor";
          mcpServers = {
            browse = {
              name = "Browse";
              description = "Control the user's browser through the Browse extension.";
              transport = "stdio";
              command = "browse";
              args = [ "mcp" ];
            };
            forgejo = {
              name = "Forgejo";
              description = "tubby's Forgejo. Its open issues labelled `inbox` in ${forgejo.inboxRepo} are the homelab issue inbox: problems servers found in themselves, labelled host/<name> and kind/<check>, to fix at your own pace. Fix one in the GitHub dotfiles repo, then link the PR in a comment and close the issue; it reopens if the problem comes back.";
              transport = "stdio";
              command = toString (
                pkgs.writeShellScript "forgejo-mcp" ''
                  FORGEJO_ACCESS_TOKEN=$(< ${config.sops.secrets."forgejo-inbox/token".path}) \
                    FORGEJO_URL=${forgejo.url} exec ${pkgs.forgejo-mcp}/bin/forgejo-mcp
                ''
              );
            };
            # Figma only allows MCP OAuth for allowlisted clients, and gates dynamic
            # client registration on the client_name string, so we register as
            # "Claude Code". This way Executor's own redirect URI gets registered,
            # which borrowing a static allowlisted client_id cannot do.
            figma_mcp = {
              name = "Figma MCP";
              description = "Figma MCP";
              endpoint = "https://mcp.figma.com/mcp";
              authentication = "oauth2";
              oauthClients.default = {
                authorizationUrl = "https://www.figma.com/oauth/mcp";
                tokenUrl = "https://api.figma.com/v1/oauth/token";
                registrationEndpoint = "https://api.figma.com/v1/oauth/mcp/register";
                clientName = "Claude Code";
                scopes = [ "mcp:connect" ];
                resource = "https://mcp.figma.com/mcp";
              };
            };
            linear_mcp = {
              name = "Linear MCP";
              description = "Linear MCP";
              endpoint = "https://mcp.linear.app/mcp";
              authentication = "oauth2";
            };
            posthog_mcp = {
              name = "Posthog MCP";
              description = "Posthog MCP";
              endpoint = "https://mcp.posthog.com/mcp";
              authentication = "oauth2";
            };
          }
          // lib.optionalAttrs (n8nHost != null) {
            n8n_mcp = {
              name = "n8n MCP";
              endpoint = "https://${n8nHost}/mcp-server/http";
              remoteTransport = "streamable-http";
              authentication = "oauth2";
            };
          }
          // lib.optionalAttrs cfg.executor.cloudflare.enable {
            cloudflare_mcp = {
              name = "Cloudflare MCP";
              description = "Cloudflare MCP";
              endpoint = "https://mcp.cloudflare.com/mcp";
              # Executor runs its own code mode, so take Cloudflare's tools directly.
              queryParams.codemode = "false";
              authentication = "bearer";
              tokenFile = config.sops.secrets."executor/cloudflare-token".path;
            };
          };
        };

        # PR review server
        services.pr-review-server.enable = true;

        # Dashboard links follow each service to its remote address when one is set.
        my.dashboard.services = {
          agent-vault = {
            label = "Agent Vault";
            description = "Credentials for coding agents";
            url = "http://127.0.0.1:${toString agentVaultConfig.serverPort}";
            category = "agents";
            icon = "mdi-safe";
          };
          executor = {
            label = "Executor";
            description = "MCP gateway";
            url = origin (endpoint "executor");
            category = "agents";
            icon = "mdi-hub";
          };
          llmproxy = {
            label = "LLM proxy";
            description = "CLIProxyAPI management";
            url = "${lib.removeSuffix "/" (endpoint "llmproxy")}/management.html";
            category = "agents";
            icon = "mdi-robot";
          };
        };

        # Agent CLIs update too often to pin, so npm installs them into ~/.npm when
        # missing; update with `npm update -g`.
        programs.npm-global.packages = {
          "@anthropic-ai/claude-code" = { };
          "@openai/codex" = { };
          # ACP adapter for graphvim's agent chat; claude-agent-acp is in home.packages.
          "@agentclientprotocol/codex-acp" = { };
          "@opencode/browse" = { };
          "opencode-ai" = { };
          "@earendil-works/pi-coding-agent".flags = [ "--ignore-scripts" ];
        };

        # OpenCode's stable runtime gates Responses WebSockets behind this flag.
        home.sessionVariables.OPENCODE_EXPERIMENTAL_WEBSOCKETS = "1";
        home.packages =
          with pkgs;
          [
            jq
            bun
            btca
            jsonc2json
            # Opencode for code linting
            typescript-language-server
            glab
            # graphvim's agent chat; the patched build in overlays/default.nix.
            claude-agent-acp
            # Pinned in nixpkgs to a build from before Cursor became Grok Build;
            # home-files/tmx/.cursor/grok-switch-opt-out.json stops it switching
            # itself to the Grok CLI.
            cursor-cli
            # Droner runs from its checkout; DRONER_CLI points at another one.
            (writeShellScriptBin "droner" ''
              exec node "''${DRONER_CLI:-$HOME/Documents/droner/pkgs/droner/pi/cli.mjs}" "$@"
            '')
          ]
          ++ lib.optional cfg.artifacts.enable artifact;

        # Local AI
        # ollama
        # ollama run qwen3:8b
        # ''
        #   ram  model
        #   8–16GB qwen3:4b
        #   16–24GB qwen3:8b
        #   32–36GB qwen3:14b or qwen3:32b
        #
        #   ---
        #   Setup
        #   -----
        #   OLLAMA_CONTEXT_LENGTH=32768 ollama serve
        #   ollama run qwen3:8b # only first time. To pull the model. You can also do ollama pull {model}
        #   ollama run qwen3-coder:30b
        # '';
      };
  }
  // lib.optionalAttrs (!isDarwin) {
    # Local endpoints use .localhost names; macOS resolves them itself.
    networking.extraHosts = lib.concatMapStrings (
      service: "127.0.0.1 ${builtins.head (builtins.match "https?://([^/:]+).*" service.local)}\n"
    ) (lib.attrValues services);
    # OpenCode's prebuilt binaries need a dynamic loader.
    programs.nix-ld.enable = true;
  };
}
