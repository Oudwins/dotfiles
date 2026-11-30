import asyncio
import json
import os
import socket
import subprocess
import sys
import time
from pathlib import Path

import httpx
import pytest
from mcp import ClientSession
from mcp.client.streamable_http import streamable_http_client

FAKE = Path(__file__).parent / "fake_upstream.py"
TASKS = {
    "sleep": {},
    "wait_inbox": {
        "poll": "inbox",
        "every_s": 0.2,
        "until": "messages",
        "cursor": {"arg": "after", "from": "cursor"},
    },
}


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def wait_for_port(port: int, timeout: float = 20):
    end = time.time() + timeout
    while time.time() < end:
        with socket.socket() as sock:
            if sock.connect_ex(("127.0.0.1", port)) == 0:
                return
        time.sleep(0.1)
    raise TimeoutError(f"port {port} did not open")


class Proxy:
    def __init__(self, tmp_path: Path, upstream: dict, **extra):
        self.port = free_port()
        self.config = tmp_path / "config.json"
        self.config.write_text(json.dumps({
            "listen": {"port": self.port},
            "state_file": str(tmp_path / "tasks.json"),
            "upstream": upstream,
            "tasks": TASKS,
            **extra,
        }))
        self.proc = None
        self.headers = {}

    def start(self):
        self.proc = subprocess.Popen([sys.executable, "-m", "mcp_task_proxy", str(self.config)])
        wait_for_port(self.port)

    def stop(self):
        self.proc.terminate()
        self.proc.wait(10)

    async def _session(self, fn):
        client = httpx.AsyncClient(headers=self.headers, timeout=httpx.Timeout(30))
        async with client, streamable_http_client(f"http://127.0.0.1:{self.port}/mcp", http_client=client) as (r, w, _):
            async with ClientSession(r, w) as session:
                await session.initialize()
                return await fn(session)

    def call(self, name: str, **arguments):
        return asyncio.run(self._session(lambda s: s.call_tool(name, arguments)))

    def tools(self):
        return asyncio.run(self._session(lambda s: s.list_tools())).tools

    def start_task(self, name: str, **arguments):
        result = self.call(name, **arguments)
        handle = result.meta["mcp-task-proxy/task"]
        assert handle["status"] == "working"
        return handle["id"]

    def task(self, id_: str):
        result = self.call("get_task", id=id_)
        return result.meta["mcp-task-proxy/task"]["status"], [b.text for b in result.content]

    def wait(self, id_: str, timeout: float = 10):
        end = time.time() + timeout
        while time.time() < end:
            status, texts = self.task(id_)
            if status != "working":
                return status, texts
            time.sleep(0.1)
        raise TimeoutError(f"task {id_} still working")


@pytest.fixture
def state(tmp_path):
    path = tmp_path / "fake"
    path.mkdir()
    return path


@pytest.fixture
def proxy(tmp_path, state):
    proxy = Proxy(tmp_path, {"command": [sys.executable, str(FAKE)], "env": {"FAKE_STATE": str(state)}})
    proxy.start()
    yield proxy
    proxy.stop()


def test_lists_and_passes_through(proxy):
    tools = {tool.name: tool for tool in proxy.tools()}
    assert {"echo", "push", "inbox", "sleep", "wait_inbox", "get_task", "cancel_task", "list_tasks"} <= tools.keys()
    assert "timeout_s" in tools["sleep"].inputSchema["properties"]
    assert "after" in tools["wait_inbox"].inputSchema["properties"]
    assert "timeout_s" not in tools["echo"].inputSchema["properties"]
    assert proxy.call("echo", text="hi").content[0].text == "hi"


def test_blocking_task_completes(proxy):
    id_ = proxy.start_task("sleep", seconds=1)
    assert proxy.task(id_)[0] == "working"
    status, texts = proxy.wait(id_)
    assert status == "completed"
    assert "slept 1" in texts[-1]


def test_timeout_cancels_upstream_call(proxy):
    id_ = proxy.start_task("sleep", seconds=60, label="slow", timeout_s=1)
    assert proxy.wait(id_)[0] == "timed_out"
    time.sleep(0.5)
    assert "slow" in proxy.call("cancelled").content[0].text


def test_cancel_task(proxy):
    id_ = proxy.start_task("sleep", seconds=60, label="stopped")
    assert json.loads(proxy.call("cancel_task", id=id_).content[0].text)["status"] == "cancelled"
    assert proxy.task(id_)[0] == "cancelled"
    time.sleep(0.5)
    assert "stopped" in proxy.call("cancelled").content[0].text


def test_poll_task_waits_for_new_messages(proxy):
    proxy.call("push", text="old")
    id_ = proxy.start_task("wait_inbox")
    time.sleep(1)
    assert proxy.task(id_)[0] == "working"
    proxy.call("push", text="new")
    status, texts = proxy.wait(id_)
    assert status == "completed"
    assert json.loads(texts[-1])["messages"] == ["new"]


def test_poll_task_survives_restart(proxy):
    id_ = proxy.start_task("wait_inbox", timeout_s=60)
    time.sleep(0.5)
    proxy.stop()
    (Path(json.loads(proxy.config.read_text())["upstream"]["env"]["FAKE_STATE"]) / "inbox.json").write_text('["while down"]')
    proxy.start()
    status, texts = proxy.wait(id_)
    assert status == "completed"
    assert json.loads(texts[-1])["messages"] == ["while down"]


def test_blocking_task_fails_after_restart(proxy):
    id_ = proxy.start_task("sleep", seconds=60)
    proxy.stop()
    proxy.start()
    status, texts = proxy.task(id_)
    assert status == "failed"
    assert "restart" in texts[0]


def test_http_upstream(tmp_path, state):
    port = free_port()
    upstream = subprocess.Popen([sys.executable, str(FAKE), "--http", str(port)], env={**os.environ, "FAKE_STATE": str(state)})
    try:
        wait_for_port(port)
        proxy = Proxy(tmp_path, {"url": f"http://127.0.0.1:{port}/mcp"})
        proxy.start()
        try:
            status, texts = proxy.wait(proxy.start_task("sleep", seconds=1))
            assert status == "completed"
            assert "slept 1" in texts[-1]
        finally:
            proxy.stop()
    finally:
        upstream.terminate()
        upstream.wait(10)


def test_bearer_token(tmp_path, state):
    token = tmp_path / "token"
    token.write_text("s3cret\n")
    proxy = Proxy(
        tmp_path,
        {"command": [sys.executable, str(FAKE)], "env": {"FAKE_STATE": str(state)}},
        token_file=str(token),
    )
    proxy.start()
    try:
        with pytest.raises(Exception):
            proxy.call("echo", text="hi")
        proxy.headers = {"Authorization": "Bearer s3cret"}
        assert proxy.call("echo", text="hi").content[0].text == "hi"
    finally:
        proxy.stop()
