# Hermes uses this host's Executor, at <subdomain>.<location>.<domain>/mcp. The
# host puts EXECUTOR_MCP_TOKEN, Executor's token, in Hermes's environment.
{ config, ... }:

let
  executorHost = "${config.my.services.executor.subdomain}.${config.my.server.location}.${config.my.domain}";
in
{
  services.hermes-agent.mcpServers.executor = {
    url = "https://${executorHost}/mcp";
    headers.Authorization = "Bearer \${EXECUTOR_MCP_TOKEN}";
  };
}
