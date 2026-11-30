"""Drive the plugin through real Hermes code against a running mcp-task-proxy.

Run with Hermes's own Python:
    <hermes python> test_with_hermes.py <mcp-task-proxy binary> <python with mcp, for the fake upstream>

Hermes's plugin discovery, MCP client, tool dispatch and post_tool_call hooks are real.
Only the gateway is replaced, by an injector that records what would start a turn.
"""

import json
import os
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SESSION = "agent:main:matrix:!room:example"


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def wait_until(check, timeout=15):
    end = time.time() + timeout
    while time.time() < end:
        if check():
            return
        time.sleep(0.1)
    raise TimeoutError


proxy_bin, upstream_python = sys.argv[1:3]
tmp = Path(tempfile.mkdtemp())
home = tmp / "hermes"
(home / "plugins").mkdir(parents=True)
(home / "plugins" / "mcp-tasks").symlink_to(HERE)
(tmp / "fake").mkdir()

port = free_port()
(tmp / "proxy.json").write_text(json.dumps({
    "listen": {"port": port},
    "state_file": str(tmp / "tasks.json"),
    "upstream": {
        "command": [upstream_python, str(HERE.parent / "mcp-task-proxy/tests/fake_upstream.py")],
        "env": {"FAKE_STATE": str(tmp / "fake")},
    },
    "tasks": {
        "sleep": {},
        "wait_inbox": {"poll": "inbox", "every_s": 0.3, "until": "messages", "cursor": {"arg": "after", "from": "cursor"}},
    },
}))
proxy = subprocess.Popen([proxy_bin, str(tmp / "proxy.json")])
wait_until(lambda: socket.socket().connect_ex(("127.0.0.1", port)) == 0)

(home / "config.yaml").write_text(json.dumps({
    "mcp_servers": {"fake": {"url": f"http://127.0.0.1:{port}/mcp"}},
    "plugins": {
        "enabled": ["mcp-tasks"],
        "entries": {"mcp-tasks": {"allow_gateway_injection": True, "settings": {"poll_interval_s": 0.5}}},
    },
}))
os.environ["HERMES_HOME"] = str(home)

try:
    import model_tools  # discovers plugins
    from hermes_cli.plugins import get_plugin_manager
    from tools.approval_context import set_current_session_key
    from tools.mcp_tool_discovery import discover_mcp_tools

    print("mcp tools:", discover_mcp_tools())
    injected = []
    get_plugin_manager().set_gateway_message_injector(object(), lambda **kw: injected.append(kw) or True)
    set_current_session_key(SESSION)

    def call(name, **args):
        out = model_tools.handle_function_call(f"mcp__fake__{name}", args)
        print(f"{name}{args} ->", out)
        return out

    assert "mcp-task-proxy/task" in call("sleep", seconds=1)
    wait_until(lambda: len(injected) == 1)
    assert injected[0]["session_key"] == SESSION
    assert "completed" in injected[0]["content"] and "slept 1" in injected[0]["content"], injected[0]

    call("wait_inbox")
    time.sleep(1.5)
    assert len(injected) == 1, "the wait finished before a message arrived"
    call("push", text="hello")
    wait_until(lambda: len(injected) == 2)
    assert "hello" in injected[1]["content"], injected[1]

    call("sleep", seconds=60, timeout_s=1)
    wait_until(lambda: len(injected) == 3)
    assert "timed_out" in injected[2]["content"], injected[2]

    # A task whose outcome the agent already read is not delivered again.
    get_plugin_manager().clear_gateway_message_injector(get_plugin_manager()._gateway_message_injector[0])
    task_id = json.loads(call("sleep", seconds=0.2))["_meta"]["mcp-task-proxy/task"]["id"]
    time.sleep(1)
    call("get_task", id=task_id)
    get_plugin_manager().set_gateway_message_injector(object(), lambda **kw: injected.append(kw) or True)
    time.sleep(1.5)
    assert len(injected) == 3, injected[3:]

    for message in injected:
        print("injected:", message)
    print("OK")
finally:
    proxy.terminate()
    proxy.wait(10)
