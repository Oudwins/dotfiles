# Honcho as Hermes's memory provider, served from this host. Honcho reasons
# over conversations with the model Hermes runs its background reviews on.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.hermes-agent;
  plugin = pkgs.hermes-plugin-honcho.override { python3Packages = cfg.package.python.pkgs; };
  inherit (cfg.settings.auxiliary.background_review) model base_url;
  model_config = {
    transport = "openai";
    inherit model;
    # Reasoning counts against Honcho's output caps (2500 tokens for the
    # deriver, 250 for minimal dialectic); deepseek's fills them and returns
    # nothing.
    thinking_effort = "none";
    # OpenCode Go rejects requests without it (MissingSessionID); other
    # providers ignore it.
    overrides.provider_params.extra_headers.x-opencode-session = "honcho";
  };
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/services/honcho") ];

  options.services.hermes-agent.honcho.enable =
    lib.mkEnableOption "Honcho as Hermes's memory provider, served from this host";

  config = lib.mkIf cfg.honcho.enable {
    # The key of Hermes's provider (OPENCODE_GO_API_KEY in hermes-env).
    sops.secrets."honcho/llm-api-key" = { };
    sops.templates."honcho-llm.env".content = "LLM_OPENAI_API_KEY=${
      config.sops.placeholder."honcho/llm-api-key"
    }\n";

    services.honcho = {
      enable = true;
      environmentFiles = [ config.sops.templates."honcho-llm.env".path ];
      settings = {
        llm.OPENAI_BASE_URL = base_url;
        deriver = { inherit model_config; };
        summary = { inherit model_config; };
        dream = {
          deduction_model_config = model_config;
          induction_model_config = model_config;
        };
        dialectic.levels = lib.genAttrs [ "minimal" "low" "medium" "high" "max" ] (_: {
          inherit model_config;
        });
      };
    };

    services.hermes-agent = {
      settings.memory.provider = "honcho";
      # A loopback URL needs no Honcho API key.
      environment.HONCHO_BASE_URL = "http://127.0.0.1:${toString config.services.honcho.port}";
      extraPythonPackages = [ plugin.honcho-ai ];
    };

    # Hermes finds a memory provider by its directory name, which extraPlugins
    # would make nix-managed-honcho. The link must belong to the hermes user:
    # the container's entrypoint chowns everything else, which would follow
    # the link into the read-only store.
    system.activationScripts.hermes-honcho-plugin = lib.stringAfter [ "hermes-agent-setup" ] ''
      ln -sfn ${plugin} ${cfg.stateDir}/.hermes/plugins/honcho
      chown -h ${cfg.user}:${cfg.group} ${cfg.stateDir}/.hermes/plugins/honcho
    '';
  };
}
