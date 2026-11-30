{
  lib,
  python3Packages,
}:

python3Packages.buildPythonApplication {
  pname = "mcp-task-proxy";
  version = "0.1.0";
  pyproject = true;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./pyproject.toml
      ./mcp_task_proxy.py
      ./tests
    ];
  };

  build-system = [ python3Packages.setuptools ];
  dependencies = with python3Packages; [
    mcp
    httpx
    uvicorn
    starlette
  ];

  nativeCheckInputs = [ python3Packages.pytestCheckHook ];

  meta = {
    description = "Serves an MCP server's tools and runs selected ones as background tasks";
    mainProgram = "mcp-task-proxy";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
}
