"""Serve an MCP server's tools and run selected ones as background tasks.

A task tool returns a task id at once. The proxy then holds the work itself, so no
client connection stays open while it waits:

- a blocking task makes the upstream call and waits for it. The upstream is reached
  over stdio, or over HTTP with no read timeout.
- a polling task calls an upstream tool every few seconds until a field of its
  result is truthy.

Clients read the outcome with get_task. Task state is kept on disk across restarts.
"""

from __future__ import annotations

import argparse
import asyncio
import contextlib
import json
import logging
import os
import secrets
import socket
import time
from pathlib import Path
from typing import Any

import httpx
import mcp.types as types
import uvicorn
from mcp import ClientSession, McpError, StdioServerParameters
from mcp.client.stdio import stdio_client
from mcp.client.streamable_http import streamable_http_client
from mcp.server.lowlevel import Server
from mcp.server.streamable_http_manager import StreamableHTTPSessionManager
from starlette.applications import Starlette
from starlette.routing import Route

log = logging.getLogger("mcp-task-proxy")

META_KEY = "mcp-task-proxy/task"
RETRY_DELAY_S = 5
DEFAULT_TASK_NOTE = (
    "\n\nRuns as a background task: the call returns a task id at once, and the result "
    "arrives later as a new message in this conversation. Do not poll get_task; end "
    "your turn."
)

CONTROL_TOOLS = [
    types.Tool(
        name="get_task",
        description="Status and, once finished, result of a background task.",
        inputSchema={"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]},
    ),
    types.Tool(
        name="cancel_task",
        description="Stop a background task.",
        inputSchema={"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]},
    ),
    types.Tool(
        name="list_tasks",
        description="Background tasks kept by this server, newest first.",
        inputSchema={"type": "object", "properties": {}},
    ),
]

# Probe idle upstream HTTP connections so dead peers are noticed while a call waits.
KEEPALIVE = [
    (socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1),
    *(
        (socket.IPPROTO_TCP, getattr(socket, name), value)
        for name, value in (("TCP_KEEPIDLE", 30), ("TCP_KEEPINTVL", 10), ("TCP_KEEPCNT", 3))
        if hasattr(socket, name)
    ),
]


def text(value: str):
    return types.TextContent(type="text", text=value)


def result_data(result: types.CallToolResult):
    """The JSON value of a result: structuredContent, else its first text block."""
    if result.structuredContent is not None:
        return result.structuredContent
    for block in result.content:
        if isinstance(block, types.TextContent):
            with contextlib.suppress(ValueError):
                return json.loads(block.text)
            return None
    return None


def lookup(data, path: str):
    """Follow a dotted path of keys and list indexes; None when it does not resolve."""
    for part in filter(None, path.split(".")):
        if isinstance(data, dict):
            data = data.get(part)
        elif isinstance(data, list) and part.lstrip("-").isdigit() and -len(data) <= int(part) < len(data):
            data = data[int(part)]
        else:
            return None
    return data


def is_connection_error(exc: Exception):
    return not isinstance(exc, McpError) or exc.error.code == types.CONNECTION_CLOSED


@contextlib.asynccontextmanager
async def http_streams(url: str, headers: dict[str, str]):
    client = httpx.AsyncClient(
        headers=headers,
        timeout=httpx.Timeout(30, read=None),
        transport=httpx.AsyncHTTPTransport(socket_options=KEEPALIVE),
        follow_redirects=True,
    )
    async with client, streamable_http_client(url, http_client=client) as streams:
        yield streams


class Upstream:
    """One reconnecting client session to the wrapped server."""

    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.session: ClientSession | None = None
        self.tools: dict[str, types.Tool] = {}
        self.stopping = False
        self._ready = asyncio.Event()

    def _transport(self):
        if "command" in self.cfg:
            command, *args = self.cfg["command"]
            env = {**os.environ, **self.cfg.get("env", {})}
            return stdio_client(StdioServerParameters(command=command, args=args, env=env))
        headers = {k: os.path.expandvars(v) for k, v in self.cfg.get("headers", {}).items()}
        return http_streams(self.cfg["url"], headers)

    async def run(self):
        delay = 1
        while not self.stopping:
            try:
                async with self._transport() as streams, ClientSession(streams[0], streams[1]) as session:
                    await session.initialize()
                    tools, cursor = [], None
                    while True:
                        page = await session.list_tools(cursor)
                        tools += page.tools
                        if not (cursor := page.nextCursor):
                            break
                    self.tools = {tool.name: tool for tool in tools}
                    self.session = session
                    self._ready.set()
                    log.info("upstream connected with %d tools", len(tools))
                    delay = 1
                    while True:
                        await asyncio.sleep(30)
                        await asyncio.wait_for(session.send_ping(), 30)
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                # anyio can turn a cancellation into an ExceptionGroup.
                if self.stopping:
                    return
                log.warning("upstream connection lost: %r", exc)
            finally:
                self._ready.clear()
                self.session = None
            await asyncio.sleep(delay)
            delay = min(delay * 2, 30)

    async def ready(self, timeout: float | None = None):
        await asyncio.wait_for(self._ready.wait(), timeout)
        assert self.session is not None
        return self.session

    async def call(self, name: str, arguments: dict):
        session = await self.ready(30)
        # call_tool takes this id without yielding first. The SDK does not tell the
        # server when a request is abandoned, so it is needed to cancel it below.
        request_id = session._request_id
        try:
            return await session.call_tool(name, arguments)
        except asyncio.CancelledError:
            with contextlib.suppress(Exception):
                notification = types.CancelledNotification(
                    params=types.CancelledNotificationParams(requestId=request_id, reason="task stopped"),
                )
                await asyncio.wait_for(session.send_notification(types.ClientNotification(notification)), 5)
            raise


class Proxy:
    def __init__(self, cfg: dict):
        self.specs: dict[str, dict] = cfg.get("tasks", {})
        self.upstream = Upstream(cfg["upstream"])
        self.state_file = Path(cfg.get("state_file") or Path(os.environ["STATE_DIRECTORY"]) / "tasks.json")
        self.retention_s = cfg.get("retention_s", 7 * 86400)
        self.task_note = cfg.get("task_note", DEFAULT_TASK_NOTE)
        self.tasks: dict[str, dict] = {}
        self.runners: dict[str, asyncio.Task] = {}

    # --- state

    def load(self):
        if self.state_file.exists():
            self.tasks = json.loads(self.state_file.read_text())
        for task in list(self.tasks.values()):
            if task["status"] != "working":
                continue
            spec = self.specs.get(task["tool"])
            if spec is not None and ("poll" in spec or spec.get("resume")):
                self._start(task)
            else:
                self._finish(task, "failed", error="interrupted by a proxy restart")
        self.save()

    def save(self):
        now = time.time()
        self.tasks = {
            id_: task
            for id_, task in self.tasks.items()
            if task["status"] == "working" or now - task["updated_at"] < self.retention_s
        }
        self.state_file.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.state_file.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.tasks))
        os.replace(tmp, self.state_file)

    def _finish(self, task: dict, status: str, result: types.CallToolResult | None = None, error: str | None = None):
        task.update(
            status=status,
            result=result.model_dump(mode="json", by_alias=True, exclude_none=True) if result else None,
            error=error,
            updated_at=time.time(),
        )
        self.runners.pop(task["id"], None)
        self.save()
        log.info("task %s (%s) %s", task["id"], task["tool"], status)

    # --- tools

    async def list_tools(self):
        with contextlib.suppress(TimeoutError):
            await self.upstream.ready(20)
        upstream = self.upstream.tools
        tools = [tool for name, tool in upstream.items() if name not in self.specs]
        for name, spec in self.specs.items():
            if base := upstream.get(spec.get("poll", name)):
                tools.append(self._task_tool(name, base, spec))
        return tools + CONTROL_TOOLS

    def _task_tool(self, name: str, base: types.Tool, spec: dict):
        schema = json.loads(json.dumps(base.inputSchema))
        default = spec.get("timeout_s", 0)
        schema.setdefault("properties", {})["timeout_s"] = {
            "type": "number",
            "description": f"Give up after this many seconds; 0 waits without limit. Default {default}.",
        }
        description = spec.get("description") or base.description or ""
        return types.Tool(name=name, description=description + self.task_note, inputSchema=schema)

    async def call_tool(self, name: str, arguments: dict | None):
        arguments = dict(arguments or {})
        match name:
            case "get_task":
                return self._get(arguments.get("id"))
            case "cancel_task":
                return self._cancel(arguments.get("id"))
            case "list_tasks":
                return self._list()
        if name in self.specs:
            return self._create(name, arguments)
        return await self.upstream.call(name, arguments)

    def _handle(self, task: dict):
        return {"id": task["id"], "tool": task["tool"], "status": task["status"]}

    def _create(self, name: str, arguments: dict):
        timeout = float(arguments.pop("timeout_s", self.specs[name].get("timeout_s", 0)) or 0)
        now = time.time()
        task = {
            "id": "t_" + secrets.token_hex(6),
            "tool": name,
            "arguments": arguments,
            "status": "working",
            "created_at": now,
            "updated_at": now,
            "deadline": now + timeout if timeout > 0 else None,
            "cursor": None,
            "result": None,
            "error": None,
        }
        self.tasks[task["id"]] = task
        self.save()
        self._start(task)
        return types.CallToolResult(
            content=[text(f"Started background task {task['id']} ({name}).")],
            _meta={META_KEY: self._handle(task)},
        )

    def _get(self, id_: str | None):
        task = self.tasks.get(id_ or "")
        if task is None:
            return types.CallToolResult(content=[text(f"Unknown task {id_!r}.")], isError=True)
        header = self._handle(task) | ({"error": task["error"]} if task["error"] else {})
        content: list = [text(json.dumps(header))]
        if task["result"]:
            result = types.CallToolResult.model_validate(task["result"])
            content += result.content
            if not result.content and result.structuredContent is not None:
                content.append(text(json.dumps(result.structuredContent)))
        return types.CallToolResult(content=content, _meta={META_KEY: self._handle(task)})

    def _cancel(self, id_: str | None):
        task = self.tasks.get(id_ or "")
        if task is None:
            return types.CallToolResult(content=[text(f"Unknown task {id_!r}.")], isError=True)
        if task["status"] == "working":
            runner = self.runners.get(task["id"])
            self._finish(task, "cancelled")
            if runner:
                runner.cancel()
        return types.CallToolResult(content=[text(json.dumps(self._handle(task)))], _meta={META_KEY: self._handle(task)})

    def _list(self):
        tasks = sorted(self.tasks.values(), key=lambda task: task["created_at"], reverse=True)
        rows = [self._handle(task) | {"created_at": task["created_at"]} for task in tasks]
        return types.CallToolResult(content=[text(json.dumps(rows))])

    # --- running tasks

    def _start(self, task: dict):
        self.runners[task["id"]] = asyncio.create_task(self._run(task))

    async def _run(self, task: dict):
        spec = self.specs[task["tool"]]
        deadline = asyncio.timeout(task["deadline"] - time.time() if task["deadline"] else None)
        try:
            async with deadline:
                result = await (self._poll(task, spec) if "poll" in spec else self._block(task, spec))
        except TimeoutError as exc:
            if deadline.expired():
                self._finish(task, "timed_out")
            else:
                self._finish(task, "failed", error=repr(exc))
            return
        except asyncio.CancelledError:
            # Shutdown leaves the task working so it resumes; cancel_task already finished it.
            if task["status"] == "working":
                raise
            return
        except Exception as exc:
            self._finish(task, "failed", error=f"{type(exc).__name__}: {exc}")
            return
        self._finish(task, "failed" if result.isError else "completed", result=result)

    async def _call(self, name: str, arguments: dict, retry: bool):
        while True:
            try:
                return await self.upstream.call(name, arguments)
            except Exception as exc:
                if not retry or not is_connection_error(exc):
                    raise
                log.warning("retrying %s after %r", name, exc)
                await asyncio.sleep(RETRY_DELAY_S)

    async def _block(self, task: dict, spec: dict):
        return await self._call(task["tool"], task["arguments"], retry=spec.get("resume", False))

    async def _poll(self, task: dict, spec: dict):
        cursor = spec.get("cursor")
        arguments = dict(task["arguments"])
        if cursor and task["cursor"] is None and cursor["arg"] not in arguments:
            # Without a starting cursor, wait for what arrives after now.
            first = await self._call(spec["poll"], arguments, retry=True)
            if first.isError:
                return first
            task["cursor"] = lookup(result_data(first), cursor["from"])
            self.save()
        while True:
            if cursor and task["cursor"] is not None:
                arguments[cursor["arg"]] = task["cursor"]
            result = await self._call(spec["poll"], arguments, retry=True)
            if result.isError:
                return result
            data = result_data(result)
            if lookup(data, spec["until"]):
                return result
            if cursor and (new := lookup(data, cursor["from"])) is not None and new != task["cursor"]:
                task["cursor"] = new
                self.save()
            await asyncio.sleep(spec.get("every_s", 10))


class Endpoint:
    """The MCP endpoint, behind an optional bearer token."""

    def __init__(self, manager: StreamableHTTPSessionManager, token: str | None):
        self.manager = manager
        self.expected = f"Bearer {token}".encode() if token else None

    async def __call__(self, scope, receive, send):
        if self.expected is not None:
            given = dict(scope["headers"]).get(b"authorization", b"")
            if not secrets.compare_digest(given, self.expected):
                await send({"type": "http.response.start", "status": 401, "headers": []})
                await send({"type": "http.response.body", "body": b"unauthorized"})
                return
        await self.manager.handle_request(scope, receive, send)


def build_app(cfg: dict):
    proxy = Proxy(cfg)
    server = Server("mcp-task-proxy")

    @server.list_tools()
    async def _list_tools():
        return await proxy.list_tools()

    # The upstream validates its own arguments; task tools add timeout_s.
    @server.call_tool(validate_input=False)
    async def _call_tool(name: str, arguments: dict):
        return await proxy.call_tool(name, arguments)

    manager = StreamableHTTPSessionManager(app=server, stateless=True)
    token_file = cfg.get("token_file")
    token = Path(os.path.expandvars(token_file)).read_text().strip() if token_file else None

    @contextlib.asynccontextmanager
    async def lifespan(_app):
        upstream = asyncio.create_task(proxy.upstream.run())
        proxy.load()
        async with manager.run():
            yield
        proxy.upstream.stopping = True
        running = [*proxy.runners.values(), upstream]
        for task in running:
            task.cancel()
        await asyncio.wait(running, timeout=5)

    path = cfg.get("listen", {}).get("path", "/mcp")
    return Starlette(routes=[Route(path, endpoint=Endpoint(manager, token))], lifespan=lifespan)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("config", type=Path, help="JSON config file")
    cfg = json.loads(parser.parse_args().config.read_text())
    logging.basicConfig(level=os.environ.get("LOG_LEVEL", "INFO"), format="%(levelname)s %(name)s: %(message)s")
    listen = cfg.get("listen", {})
    uvicorn.run(
        build_app(cfg),
        host=listen.get("host", "127.0.0.1"),
        port=listen.get("port", 8811),
        log_level="warning",
    )


if __name__ == "__main__":
    main()
