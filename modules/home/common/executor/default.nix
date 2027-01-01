{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;
  cfg = config.services.executor;

  oauthClientType = types.submodule {
    options = {
      authorizationUrl = mkOption {
        type = types.str;
        description = "OAuth authorization endpoint.";
      };

      tokenUrl = mkOption {
        type = types.str;
        description = "OAuth token endpoint.";
      };

      clientId = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "OAuth client ID for a pre-registered client.";
      };

      clientSecret = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "OAuth client secret stored in the Nix store.";
      };

      registrationEndpoint = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "RFC 7591 dynamic client registration endpoint. When set, Executor registers its own client instead of using fixed credentials.";
      };

      clientName = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Client name sent during dynamic client registration.";
      };

      scopes = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "OAuth scopes requested during dynamic client registration.";
      };

      resource = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "OAuth resource indicator.";
      };
    };
  };

  # Executor's register-dynamic endpoint ignores the requested slug and derives
  # one from the registration endpoint's host, e.g. api.figma.com becomes
  # dcr-api-figma-com.
  dcrClientSlug =
    endpoint:
    let
      withoutScheme = lib.removePrefix "https://" (lib.removePrefix "http://" endpoint);
      host = lib.head (lib.splitString "/" withoutScheme);
    in
    "dcr-" + lib.concatStringsSep "-" (lib.splitString "." host);

  mcpServerType = types.submodule (
    { name, ... }:
    {
      options = {
        name = mkOption {
          type = types.str;
          default = name;
          description = "Display name shown by Executor.";
        };

        description = mkOption {
          type = types.str;
          default = name;
          description = "Description shown by Executor.";
        };

        transport = mkOption {
          type = types.enum [
            "remote"
            "stdio"
          ];
          default = "remote";
          description = "MCP transport used to connect to the server.";
        };

        endpoint = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Remote MCP endpoint.";
        };

        remoteTransport = mkOption {
          type = types.enum [
            "auto"
            "streamable-http"
            "sse"
          ];
          default = "auto";
          description = "Remote MCP transport preference.";
        };

        authentication = mkOption {
          type = types.enum [
            "none"
            "oauth2"
            "bearer"
          ];
          default = "none";
          description = "Authentication method offered when connecting the MCP server.";
        };

        tokenFile = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "File holding the token sent as `Authorization: Bearer <token>` when authentication = \"bearer\".";
        };

        tokenConnectionName = mkOption {
          type = types.strMatching "[a-zA-Z0-9_-]+";
          default = "default";
          description = "Name of the Executor connection managed with tokenFile.";
        };

        tokenTemplate = mkOption {
          type = types.strMatching "[a-zA-Z0-9_-]+";
          default = "bearer";
          description = "Bearer template slug. Use `header` for connections created by the Executor UI.";
        };

        alternativeAuthentication = mkOption {
          type = types.nullOr (
            types.enum [
              "none"
              "oauth2"
            ]
          );
          default = null;
          description = "Optional login method offered alongside the managed bearer connection.";
        };

        oauthScopes = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Scopes Executor requests when authorizing the MCP connection.";
        };

        oauthClients = mkOption {
          type = types.attrsOf oauthClientType;
          default = { };
          description = "Fixed OAuth clients registered for this MCP server.";
        };

        headers = mkOption {
          type = types.attrsOf types.str;
          default = { };
          description = "Non-secret HTTP headers stored in the Nix store.";
        };

        queryParams = mkOption {
          type = types.attrsOf types.str;
          default = { };
          description = "Non-secret query parameters stored in the Nix store.";
        };

        command = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Executable used by a stdio MCP server.";
        };

        args = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Arguments passed to a stdio MCP server.";
        };

        cwd = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Working directory for a stdio MCP server.";
        };

        environment = mkOption {
          type = types.attrsOf types.str;
          default = { };
          description = "Non-secret environment variables stored in the Nix store.";
        };

        secretEnvironmentVariables = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Environment variable names whose values are configured through Executor.";
        };

        secretHeaders = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "HTTP header names whose values are set on each Executor connection, so one remote server can serve several accounts.";
        };

        connections = mkOption {
          type = types.attrsOf (types.attrsOf types.str);
          default = { };
          description = "Connections managed with files, each mapping every secretHeaders name to the file holding its value. More can be added in Executor's UI.";
        };
      };
    }
  );

  healthCheckType = types.submodule {
    options = {
      operation = mkOption {
        type = types.str;
        description = "Tool operation to call, e.g. `user.getUserInfo`.";
      };

      args = mkOption {
        type = types.attrsOf types.anything;
        default = { };
        description = "Arguments passed to the operation.";
      };

      identityField = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Response field path shown as the connection's identity.";
      };
    };
  };

  openapiSpecType = types.submodule (
    { name, ... }:
    {
      options = {
        name = mkOption {
          type = types.str;
          default = name;
          description = "Display name shown by Executor.";
        };

        description = mkOption {
          type = types.str;
          default = name;
          description = "Description shown by Executor.";
        };

        spec = mkOption {
          type = types.str;
          description = "URL of the OpenAPI document.";
        };

        baseUrl = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "API base URL, for specs without a `servers` entry.";
        };

        headers = mkOption {
          type = types.attrsOf types.str;
          default = { };
          description = "Non-secret HTTP headers stored in the Nix store.";
        };

        tokenFile = mkOption {
          type = types.str;
          description = "File holding the API key sent in tokenHeader.";
        };

        tokenHeader = mkOption {
          type = types.str;
          default = "Authorization";
          description = "Header carrying the API key.";
        };

        tokenPrefix = mkOption {
          type = types.str;
          default = "Bearer ";
          description = "Text sent before the API key in tokenHeader.";
        };

        tokenConnectionName = mkOption {
          type = types.strMatching "[a-zA-Z0-9_-]+";
          default = "default";
          description = "Name of the Executor connection managed with tokenFile.";
        };

        tokenTemplate = mkOption {
          type = types.strMatching "[a-zA-Z0-9_-]+";
          default = "header";
          description = "API key template slug.";
        };

        healthCheck = mkOption {
          type = types.nullOr healthCheckType;
          default = null;
          description = "Read-only operation Executor calls to check the connection. Null clears it.";
        };
      };
    }
  );

  # Executor stores a bearer template as placements, but its add endpoint takes
  # the apiKey form; both read the connection value named "token".
  bearerTemplate = {
    kind = "apikey";
    placements = [
      {
        carrier = "header";
        name = "Authorization";
        prefix = "Bearer ";
      }
    ];
  };
  bearerAddTemplate = {
    type = "apiKey";
    headers.Authorization = [
      "Bearer "
      {
        type = "variable";
        name = "token";
      }
    ];
  };

  # Secret headers work the same way, each reading the connection value named
  # after its header.
  headersTemplate = server: {
    slug = "headers";
    kind = "apikey";
    placements = map (name: {
      carrier = "header";
      inherit name;
      variable = name;
    }) server.secretHeaders;
  };
  headersAddTemplate = server: {
    slug = "headers";
    type = "apiKey";
    headers = lib.genAttrs server.secretHeaders (name: [
      {
        type = "variable";
        inherit name;
      }
    ]);
  };

  authTemplate =
    server: bearer: headers:
    if server.authentication == "bearer" then
      lib.optional (server.alternativeAuthentication != null) {
        slug = server.alternativeAuthentication;
        kind = server.alternativeAuthentication;
      }
      ++ [ (bearer // { slug = server.tokenTemplate; }) ]
    else if server.secretHeaders != [ ] then
      [ (headers server) ]
    else if server.transport == "stdio" && server.secretEnvironmentVariables != [ ] then
      [
        {
          slug = "stdio_env";
          kind = "stdio_env";
          vars = server.secretEnvironmentVariables;
        }
      ]
    else
      [
        (
          {
            slug = server.authentication;
            kind = server.authentication;
          }
          // lib.optionalAttrs (server.oauthScopes != [ ]) { scopes = server.oauthScopes; }
        )
      ];

  fileIntegration =
    slug: server:
    {
      kind = "mcp";
      inherit (server) transport name;
      namespace = slug;
    }
    // lib.optionalAttrs (server.transport == "remote") {
      inherit (server)
        endpoint
        remoteTransport
        headers
        queryParams
        ;
    }
    // lib.optionalAttrs (server.transport == "stdio") {
      inherit (server) command args;
      env = server.environment;
    }
    // lib.optionalAttrs (server.transport == "stdio" && server.cwd != null) {
      inherit (server) cwd;
    };

  apiServer =
    slug: server:
    let
      authenticationTemplate = authTemplate server bearerTemplate headersTemplate;
      serverConfig =
        if server.transport == "remote" then
          {
            transport = "remote";
            inherit (server)
              endpoint
              remoteTransport
              headers
              queryParams
              ;
            inherit authenticationTemplate;
          }
        else
          {
            transport = "stdio";
            inherit (server) command args;
            env = server.environment;
            inherit authenticationTemplate;
          }
          // lib.optionalAttrs (server.cwd != null) { inherit (server) cwd; };
      addPayload = {
        inherit slug;
        inherit (server) transport name description;
      }
      // lib.optionalAttrs (server.transport == "remote") {
        inherit (server)
          endpoint
          remoteTransport
          headers
          queryParams
          ;
        authenticationTemplate = authTemplate server bearerAddTemplate headersAddTemplate;
      }
      // lib.optionalAttrs (server.transport == "stdio") {
        inherit (server) command args;
        env = server.environment;
        envVars = server.secretEnvironmentVariables;
      }
      // lib.optionalAttrs (server.transport == "stdio" && server.cwd != null) {
        inherit (server) cwd;
      };
      oauthClientPayloads = lib.mapAttrsToList (name: client: {
        owner = "org";
        slug = "${slug}-${name}";
        grant = "authorization_code";
        inherit (client)
          authorizationUrl
          tokenUrl
          clientId
          clientSecret
          resource
          ;
        originIntegration = slug;
      }) (lib.filterAttrs (_: client: client.registrationEndpoint == null) server.oauthClients);
      oauthDcrClientPayloads = lib.mapAttrsToList (_: client: {
        owner = "org";
        slug = dcrClientSlug client.registrationEndpoint;
        inherit (client)
          registrationEndpoint
          authorizationUrl
          tokenUrl
          clientName
          scopes
          resource
          ;
        originIntegration = slug;
      }) (lib.filterAttrs (_: client: client.registrationEndpoint != null) server.oauthClients);
    in
    {
      inherit
        slug
        addPayload
        serverConfig
        oauthClientPayloads
        oauthDcrClientPayloads
        ;
      inherit (server) tokenFile tokenConnectionName tokenTemplate;
      connections = lib.mapAttrsToList (name: files: { inherit name files; }) server.connections;
      needsDefaultConnection =
        server.authentication == "none"
        && server.secretEnvironmentVariables == [ ]
        && server.secretHeaders == [ ];
    };

  openapiFileIntegration =
    slug: spec:
    {
      kind = "openapi";
      inherit (spec) spec headers;
      namespace = slug;
    }
    // lib.optionalAttrs (spec.baseUrl != null) { inherit (spec) baseUrl; };

  # Both the add and config endpoints take the apiKey form and store it as
  # placements reading the connection value named "token".
  openapiSpec =
    slug: spec:
    let
      authenticationTemplate = [
        {
          slug = spec.tokenTemplate;
          type = "apiKey";
          headers.${spec.tokenHeader} = lib.optional (spec.tokenPrefix != "") spec.tokenPrefix ++ [
            {
              type = "variable";
              name = "token";
            }
          ];
        }
      ];
    in
    {
      inherit slug;
      inherit (spec)
        tokenFile
        tokenConnectionName
        tokenTemplate
        ;
      specUrl = spec.spec;
      addPayload = {
        inherit slug authenticationTemplate;
        inherit (spec)
          name
          description
          baseUrl
          headers
          ;
        spec = {
          kind = "url";
          url = spec.spec;
        };
      };
      configPayload = {
        mode = "replace";
        inherit (spec) baseUrl;
        inherit authenticationTemplate;
      };
      # Executor rejects null for the optional identityField.
      healthCheckPayload.spec =
        if spec.healthCheck == null then null else lib.filterAttrs (_: v: v != null) spec.healthCheck;
    };

  desiredServers = lib.mapAttrsToList apiServer cfg.mcpServers;
  desiredOpenapiSpecs = lib.mapAttrsToList openapiSpec cfg.openapiSpecs;
  executorConfig = pkgs.writeText "executor.jsonc" (
    builtins.toJSON {
      name = "home-manager";
      integrations =
        lib.mapAttrsToList fileIntegration cfg.mcpServers
        ++ lib.mapAttrsToList openapiFileIntegration cfg.openapiSpecs;
    }
  );
  reconcileConfig = pkgs.writeText "executor-managed-mcps.json" (
    builtins.toJSON {
      servers = desiredServers;
      openapiSpecs = desiredOpenapiSpecs;
    }
  );

  executorCommand = pkgs.writeShellScriptBin "executor" ''
    export EXECUTOR_DATA_DIR=${lib.escapeShellArg cfg.dataDir}
    export EXECUTOR_SCOPE_DIR=${lib.escapeShellArg cfg.scopeDir}
    export EXECUTOR_DISABLE_ANALYTICS=1
    export EXECUTOR_DISABLE_UPDATE_CHECK=1
    exec ${lib.getExe cfg.package} "$@"
  '';

  reconcile = pkgs.writeShellApplication {
    name = "executor-reconcile";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      api_base=${lib.escapeShellArg "http://${cfg.host}:${toString cfg.port}"}
      data_dir=${lib.escapeShellArg cfg.dataDir}
      desired=${lib.escapeShellArg reconcileConfig}
      managed_file="$data_dir/managed-mcps.json"

      ready=0
      for _ in {1..60}; do
        if curl --silent --fail "$api_base/api/health" >/dev/null; then
          ready=1
          break
        fi
        sleep 1
      done

      if [[ "$ready" != 1 ]]; then
        echo "Executor did not become ready at $api_base" >&2
        exit 1
      fi

      token="$(jq --exit-status --raw-output .token "$data_dir/server-control/auth.json")"

      request() {
        curl \
          --silent \
          --show-error \
          --fail-with-body \
          --header "Authorization: Bearer $token" \
          --header "Content-Type: application/json" \
          "$@"
      }

      # Connection values can't be updated, so a rotated token means recreating
      # the connection. Deleting it leaves the old value in Executor's secret
      # store, so only recreate when the token's hash changes.
      sync_token_connection() {
        local server="$1" slug token_file connection_name connection_url token_hash_file token_hash
        token_file="$(jq --raw-output '.tokenFile // empty' <<<"$server")"
        [[ -n "$token_file" ]] || return 0
        slug="$(jq --raw-output .slug <<<"$server")"
        connection_name="$(jq --raw-output .tokenConnectionName <<<"$server")"
        connection_url="$api_base/api/connections/org/$slug/$connection_name"
        token_hash_file="$data_dir/managed-tokens/$slug"
        token_hash="$(sha256sum "$token_file" | cut -d ' ' -f 1)"
        if [[ "$(cat "$token_hash_file" 2>/dev/null)" != "$token_hash" ]] \
          || ! request "$connection_url" >/dev/null 2>&1; then
          request --request DELETE "$connection_url" >/dev/null 2>&1 || true
          jq --compact-output --rawfile token "$token_file" \
            '{ owner: "org", name: .tokenConnectionName, integration: .slug, template: .tokenTemplate, value: ($token | rtrimstr("\n")) }' \
            <<<"$server" \
            | request --request POST --data-binary @- "$api_base/api/connections" >/dev/null
          mkdir -p "$data_dir/managed-tokens"
          echo "$token_hash" >"$token_hash_file"
        fi
      }

      # Secret-header connections are recreated the same way when any of
      # their header values change.
      sync_header_connections() {
        local server="$1" slug connection name connection_url hash_file hash values header file
        slug="$(jq --raw-output .slug <<<"$server")"
        while IFS= read -r connection; do
          name="$(jq --raw-output .name <<<"$connection")"
          connection_url="$api_base/api/connections/org/$slug/$name"
          hash_file="$data_dir/managed-connections/$slug/$name"
          values='{}'
          while IFS=$'\t' read -r header file; do
            values="$(jq --compact-output --arg header "$header" --rawfile value "$file" \
              '. + { ($header): ($value | rtrimstr("\n")) }' <<<"$values")"
          done < <(jq --raw-output '.files | to_entries[] | "\(.key)\t\(.value)"' <<<"$connection")
          hash="$(sha256sum <<<"$values" | cut -d ' ' -f 1)"
          if [[ "$(cat "$hash_file" 2>/dev/null)" != "$hash" ]] \
            || ! request "$connection_url" >/dev/null 2>&1; then
            request --request DELETE "$connection_url" >/dev/null 2>&1 || true
            jq --compact-output --arg slug "$slug" --arg name "$name" \
              '{ owner: "org", name: $name, integration: $slug, template: "headers", values: . }' \
              <<<"$values" \
              | request --request POST --data-binary @- "$api_base/api/connections" >/dev/null
            mkdir -p "$(dirname "$hash_file")"
            echo "$hash" >"$hash_file"
          fi
        done < <(jq --compact-output '.connections[]' <<<"$server")
      }

      while IFS= read -r server; do
        slug="$(jq --raw-output .slug <<<"$server")"
        current="$(request "$api_base/api/mcp/servers/$slug")"

        if [[ "$current" == null ]]; then
          payload="$(jq --compact-output .addPayload <<<"$server")"
          request \
            --request POST \
            --data-binary "$payload" \
            "$api_base/api/mcp/servers" >/dev/null
        else
          payload="$(jq --compact-output '{ config: .serverConfig }' <<<"$server")"
          request \
            --request POST \
            --data-binary "$payload" \
            "$api_base/api/mcp/servers/$slug/config" >/dev/null
        fi

        # Creating a connection that exists fails, and one without credentials
        # still takes an (empty) values map.
        if [[ "$(jq --raw-output .needsDefaultConnection <<<"$server")" == true ]] \
          && ! request "$api_base/api/connections/org/$slug/default" >/dev/null 2>&1; then
          payload="$(jq --compact-output '{ owner: "org", name: "default", integration: .slug, template: "none", values: {} }' <<<"$server")"
          request \
            --request POST \
            --data-binary "$payload" \
            "$api_base/api/connections" >/dev/null
        fi

        sync_token_connection "$server"
        sync_header_connections "$server"

        while IFS= read -r oauth_client; do
          request \
            --request POST \
            --data-binary "$oauth_client" \
            "$api_base/api/oauth/clients" >/dev/null
        done < <(jq --compact-output '.oauthClientPayloads[]' <<<"$server")

        while IFS= read -r oauth_client; do
          request \
            --request POST \
            --data-binary "$oauth_client" \
            "$api_base/api/oauth/clients/register-dynamic" >/dev/null
        done < <(jq --compact-output '.oauthDcrClientPayloads[]' <<<"$server")
      done < <(jq --compact-output '.servers[]' "$desired")

      while IFS= read -r spec; do
        slug="$(jq --raw-output .slug <<<"$spec")"
        current="$(request "$api_base/api/openapi/integrations/$slug/config")"

        if [[ "$current" == null ]]; then
          payload="$(jq --compact-output .addPayload <<<"$spec")"
          request \
            --request POST \
            --data-binary "$payload" \
            "$api_base/api/openapi/specs" >/dev/null
        else
          payload="$(jq --compact-output .configPayload <<<"$spec")"
          request \
            --request POST \
            --data-binary "$payload" \
            "$api_base/api/openapi/integrations/$slug/config" >/dev/null

          spec_url="$(jq --raw-output .specUrl <<<"$spec")"
          if [[ "$(jq --raw-output .specUrl <<<"$current")" != "$spec_url" ]]; then
            jq --null-input --compact-output --arg url "$spec_url" '{ spec: { kind: "url", url: $url } }' \
              | request --request POST --data-binary @- "$api_base/api/openapi/integrations/$slug/spec" >/dev/null
          fi
        fi

        jq --compact-output .healthCheckPayload <<<"$spec" \
          | request --request PUT --data-binary @- "$api_base/api/integrations/$slug/health-check" >/dev/null

        sync_token_connection "$spec"
      done < <(jq --compact-output '.openapiSpecs[]' "$desired")

      managed_servers='[]'
      managed_oauth_clients='[]'
      managed_openapi_specs='[]'
      legacy_managed=0
      if [[ -f "$managed_file" ]]; then
        if jq --exit-status 'type == "array"' "$managed_file" >/dev/null; then
          managed_servers="$(jq --compact-output '.' "$managed_file")"
          legacy_managed=1
        else
          managed_servers="$(jq --compact-output '.servers // []' "$managed_file")"
          managed_oauth_clients="$(jq --compact-output '.oauthClients // []' "$managed_file")"
          managed_openapi_specs="$(jq --compact-output '.openapiSpecs // []' "$managed_file")"
        fi
      fi

      while IFS= read -r slug; do
        if ! jq --exit-status --arg slug "$slug" 'any(.openapiSpecs[]; .slug == $slug)' "$desired" >/dev/null; then
          request --request DELETE "$api_base/api/openapi/integrations/$slug" >/dev/null
        fi
      done < <(jq --raw-output '.[]' <<<"$managed_openapi_specs")

      oauth_clients="$(request "$api_base/api/oauth/clients")"
      while IFS= read -r slug; do
        if ! jq --exit-status --arg slug "$slug" 'any(.servers[]; .slug == $slug)' "$desired" >/dev/null; then
          request --request DELETE "$api_base/api/mcp/servers/$slug" >/dev/null

          if [[ "$legacy_managed" == 1 ]]; then
            while IFS= read -r oauth_client_slug; do
              request \
                --request DELETE \
                --data-binary '{"owner":"org"}' \
                "$api_base/api/oauth/clients/$oauth_client_slug" >/dev/null
            done < <(jq --raw-output --arg prefix "$slug-" '.[] | select(.slug | startswith($prefix)) | .slug' <<<"$oauth_clients")
          fi
        fi
      done < <(jq --raw-output '.[]' <<<"$managed_servers")

      while IFS= read -r oauth_client_slug; do
        if ! jq --exit-status --arg slug "$oauth_client_slug" \
          'any(.servers[] | (.oauthClientPayloads[], .oauthDcrClientPayloads[]); .slug == $slug)' \
          "$desired" >/dev/null; then
          request \
            --request DELETE \
            --data-binary '{"owner":"org"}' \
            "$api_base/api/oauth/clients/$oauth_client_slug" >/dev/null
        fi
      done < <(jq --raw-output '.[]' <<<"$managed_oauth_clients")

      mkdir -p "$data_dir"
      next_managed="$(mktemp "$data_dir/.managed-mcps.XXXXXX")"
      jq '{
        servers: [.servers[].slug],
        openapiSpecs: [.openapiSpecs[].slug],
        oauthClients: [.servers[].oauthClientPayloads[].slug] + [.servers[].oauthDcrClientPayloads[].slug]
      }' "$desired" >"$next_managed"
      mv "$next_managed" "$managed_file"
    '';
  };

  # Executor reads its bearer token from auth.json, so seed it from the secret
  # before the daemon starts. The secret may still be decrypting at login.
  installAuthToken = pkgs.writeShellApplication {
    name = "executor-install-auth-token";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      token_file=${lib.escapeShellArg cfg.authTokenFile}
      auth_dir=${lib.escapeShellArg "${cfg.dataDir}/server-control"}

      for _ in {1..30}; do
        [[ -s "$token_file" ]] && break
        sleep 1
      done

      if [[ ! -s "$token_file" ]]; then
        echo "Executor auth token not found at $token_file" >&2
        exit 1
      fi

      umask 077
      mkdir -p "$auth_dir"
      next_auth="$(mktemp "$auth_dir/.auth.XXXXXX")"
      jq --null-input --rawfile token "$token_file" '{ token: ($token | rtrimstr("\n")) }' >"$next_auth"
      mv "$next_auth" "$auth_dir/auth.json"
    '';
  };

  serviceEnvironment = {
    # Stdio MCPs may be npm-installed; services don't inherit the shell's PATH.
    PATH = lib.concatStringsSep ":" [
      "${config.home.homeDirectory}/.npm/bin"
      (lib.makeBinPath [
        pkgs.nodejs
        pkgs.coreutils
      ])
      "${config.home.profileDirectory}/bin"
      "/usr/bin"
      "/bin"
    ];
    EXECUTOR_DATA_DIR = cfg.dataDir;
    EXECUTOR_SCOPE_DIR = cfg.scopeDir;
    EXECUTOR_SUPERVISED = "1";
    EXECUTOR_DISABLE_ANALYTICS = "1";
    EXECUTOR_DISABLE_UPDATE_CHECK = "1";
  }
  // cfg.environment;

  launchdCommand = pkgs.writeShellApplication {
    name = "executor-service";
    text = ''
      ${lib.optionalString (cfg.authTokenFile != null) (lib.getExe installAuthToken)}
      ${lib.getExe cfg.package} daemon run \
        --foreground \
        --hostname ${lib.escapeShellArg cfg.host} \
        --port ${toString cfg.port} &
      daemon_pid=$!

      # Invoked indirectly by the signal traps below.
      # shellcheck disable=SC2329
      cleanup() {
        kill "$daemon_pid" 2>/dev/null || true
        wait "$daemon_pid" 2>/dev/null || true
      }
      trap cleanup EXIT INT TERM

      ${lib.getExe reconcile}

      status=0
      wait "$daemon_pid" || status=$?
      trap - EXIT INT TERM
      exit "$status"
    '';
  };
in
{
  options.services.executor = {
    enable = mkEnableOption "Executor MCP gateway";

    package = mkOption {
      type = types.package;
      default = pkgs.executor;
      defaultText = lib.literalExpression "pkgs.executor";
      description = "Executor package to use.";
    };

    host = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = "Address on which Executor listens.";
    };

    # DEFAULT PORT
    port = mkOption {
      type = types.port;
      default = 4788;
      description = "Port on which Executor listens.";
    };

    dataDir = mkOption {
      type = types.str;
      default = "${config.xdg.dataHome}/executor";
      description = "Mutable Executor database and authentication directory.";
    };

    scopeDir = mkOption {
      type = types.str;
      default = "${config.xdg.configHome}/executor";
      description = "Directory identifying the Executor workspace.";
    };

    mcpServers = mkOption {
      type = types.attrsOf mcpServerType;
      default = { };
      description = "MCP servers managed declaratively by Executor.";
    };

    openapiSpecs = mkOption {
      type = types.attrsOf openapiSpecType;
      default = { };
      description = "OpenAPI integrations managed declaratively by Executor.";
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = {
        EXECUTOR_WEB_BASE_URL = "https://executor.example.com";
      };
      description = "Extra environment variables for the daemon, such as EXECUTOR_WEB_BASE_URL behind a reverse proxy.";
    };

    authTokenFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "File holding the bearer token, written to auth.json before the daemon starts. When null, Executor generates its own token.";
    };
  };

  config = mkIf cfg.enable {
    assertions = lib.flatten (
      lib.mapAttrsToList (
        slug: server:
        [
          {
            assertion = builtins.match "^[a-z0-9][a-z0-9_-]*$" slug != null;
            message = "services.executor.mcpServers.${slug}: the name must be a lowercase slug";
          }
          {
            assertion = server.transport != "remote" || server.endpoint != null;
            message = "services.executor.mcpServers.${slug}.endpoint must be set for a remote MCP server";
          }
          {
            assertion = server.transport != "stdio" || server.command != null;
            message = "services.executor.mcpServers.${slug}.command must be set for a stdio MCP server";
          }
          {
            assertion = server.transport != "stdio" || server.authentication == "none";
            message = "services.executor.mcpServers.${slug}.authentication is only supported for remote MCP servers";
          }
          {
            assertion =
              server.secretHeaders == [ ] || (server.transport == "remote" && server.authentication == "none");
            message = "services.executor.mcpServers.${slug}.secretHeaders needs a remote MCP server with authentication = \"none\"";
          }
          {
            assertion = lib.all (
              name:
              builtins.match "[a-zA-Z0-9_-]+" name != null
              && server.secretHeaders != [ ]
              && lib.attrNames server.connections.${name} == lib.sort lib.lessThan server.secretHeaders
            ) (lib.attrNames server.connections);
            message = "services.executor.mcpServers.${slug}.connections: each name must be a slug and set a file for every secretHeaders name, and secretHeaders must not be empty";
          }
          {
            assertion = (server.authentication == "bearer") == (server.tokenFile != null);
            message = "services.executor.mcpServers.${slug}: tokenFile must be set exactly when authentication = \"bearer\"";
          }
          {
            assertion = server.alternativeAuthentication == null || server.authentication == "bearer";
            message = "services.executor.mcpServers.${slug}.alternativeAuthentication requires authentication = \"bearer\"";
          }
          {
            assertion =
              (server.oauthClients == { } && server.oauthScopes == [ ]) || server.authentication == "oauth2";
            message = "services.executor.mcpServers.${slug}: oauthClients and oauthScopes require authentication = \"oauth2\"";
          }
        ]
        ++ lib.flatten (
          lib.mapAttrsToList (cname: client: [
            {
              assertion =
                (client.registrationEndpoint == null && client.clientId != null && client.clientSecret != null)
                || (client.registrationEndpoint != null && client.clientId == null && client.clientSecret == null);
              message = "services.executor.mcpServers.${slug}.oauthClients.${cname}: set exactly one of clientId/clientSecret (fixed client) or registrationEndpoint (dynamic registration)";
            }
          ]) server.oauthClients
        )
      ) cfg.mcpServers
      ++ lib.mapAttrsToList (slug: _: {
        assertion = builtins.match "^[a-z0-9][a-z0-9_-]*$" slug != null && !(cfg.mcpServers ? ${slug});
        message = "services.executor.openapiSpecs.${slug}: the name must be a lowercase slug not used by mcpServers";
      }) cfg.openapiSpecs
    );

    home.packages = [ executorCommand ];
    xdg.configFile."executor/executor.jsonc".source = executorConfig;

    systemd.user.services.executor = mkIf pkgs.stdenv.hostPlatform.isLinux {
      Unit = {
        Description = "Executor MCP gateway";
        After = [ "network-online.target" ] ++ lib.optional (cfg.authTokenFile != null) "sops-nix.service";
        Wants = [ "network-online.target" ] ++ lib.optional (cfg.authTokenFile != null) "sops-nix.service";
      };
      Service = {
        ExecStartPre = mkIf (cfg.authTokenFile != null) (lib.getExe installAuthToken);
        ExecStart = "${lib.getExe cfg.package} daemon run --foreground --hostname ${cfg.host} --port ${toString cfg.port}";
        ExecStartPost = "${lib.getExe reconcile}";
        Environment = lib.mapAttrsToList (name: value: "${name}=${value}") serviceEnvironment;
        Restart = "on-failure";
        RestartSec = 5;
      };
      Install.WantedBy = [ "default.target" ];
    };

    launchd.agents.executor = mkIf pkgs.stdenv.hostPlatform.isDarwin {
      enable = true;
      config = {
        ProgramArguments = [ (lib.getExe launchdCommand) ];
        EnvironmentVariables = serviceEnvironment;
        KeepAlive = true;
        ProcessType = "Background";
        RunAtLoad = true;
      };
    };
  };
}
