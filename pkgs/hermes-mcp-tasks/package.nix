{ lib, runCommand }:

# Hermes links this directory into its plugins folder (services.hermes-agent.extraPlugins).
runCommand "hermes-mcp-tasks"
  {
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./plugin.yaml
        ./__init__.py
      ];
    };
    meta.description = "Hermes plugin that delivers mcp-task-proxy task results as new messages";
  }
  ''
    cp -r $src $out
  ''
