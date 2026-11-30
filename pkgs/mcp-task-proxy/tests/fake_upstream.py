"""A plain blocking MCP server for the tests. State lives in $FAKE_STATE so restarts keep it."""

import asyncio
import json
import os
import sys
from pathlib import Path

from mcp.server.fastmcp import FastMCP

STATE = Path(os.environ["FAKE_STATE"])
mcp = FastMCP("fake", host="127.0.0.1", port=int(sys.argv[2]) if len(sys.argv) > 2 else 8000)


def read(name: str):
    path = STATE / name
    return json.loads(path.read_text()) if path.exists() else []


def append(name: str, value):
    (STATE / name).write_text(json.dumps([*read(name), value]))


@mcp.tool()
def echo(text: str) -> str:
    return text


@mcp.tool()
async def sleep(seconds: float, label: str = "") -> str:
    try:
        await asyncio.sleep(seconds)
    except asyncio.CancelledError:
        append("cancelled.json", label)
        raise
    return f"slept {seconds}"


@mcp.tool()
def push(text: str) -> str:
    append("inbox.json", text)
    return "ok"


@mcp.tool()
def inbox(after: int | None = None) -> dict:
    messages = read("inbox.json")
    return {"messages": messages[after or 0 :] if after is not None else messages, "cursor": len(messages)}


@mcp.tool()
def cancelled() -> list:
    return read("cancelled.json")


if __name__ == "__main__":
    mcp.run("streamable-http" if sys.argv[1:2] == ["--http"] else "stdio")
