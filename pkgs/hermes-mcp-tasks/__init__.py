"""Deliver the results of mcp-task-proxy background tasks as new messages.

A tool result carrying a task handle (``_meta["mcp-task-proxy/task"]``) starts tracking
that task, together with the session that started it. A background thread calls the
same server's get_task, and once the task ends it injects the result into that
session, which starts a new turn.
"""

import json
import logging
import threading
import time

META_KEY = "mcp-task-proxy/task"
STATE_KEY = "tasks"
MAX_RESULT_CHARS = 20_000

log = logging.getLogger(__name__)


def task_handle(result):
    try:
        data = json.loads(result) if isinstance(result, str) else result
    except ValueError:
        return None
    meta = data.get("_meta") if isinstance(data, dict) else None
    return meta.get(META_KEY) if isinstance(meta, dict) else None


class Tracker:
    def __init__(self, ctx):
        self.ctx = ctx
        self.lock = threading.Lock()
        # Tasks started outside the gateway, delivered only by this process.
        self.local: dict[str, dict] = {}

    def on_post_tool_call(self, tool_name="", result=None, **_):
        handle = task_handle(result)
        # Hermes names MCP tools mcp__<server>__<tool>.
        if handle is None or not tool_name.startswith("mcp__"):
            return
        get_task = tool_name.rsplit("__", 1)[0] + "__get_task"
        key = f"{get_task}:{handle['id']}"
        if handle["status"] != "working":
            # The agent already saw the outcome.
            self.forget(key)
            return
        from tools.approval_context import get_current_session_key

        entry = {
            "get_task": get_task,
            "id": handle["id"],
            "tool": handle["tool"],
            "session_key": get_current_session_key(default=""),
        }
        with self.lock:
            if entry["session_key"]:
                tasks = self.ctx.state.get(STATE_KEY, {})
                self.ctx.state.set(STATE_KEY, tasks | {key: entry})
            else:
                self.local[key] = entry

    def forget(self, key: str):
        with self.lock:
            self.local.pop(key, None)
            tasks = self.ctx.state.get(STATE_KEY, {})
            if key in tasks:
                del tasks[key]
                self.ctx.state.set(STATE_KEY, tasks)

    def run(self):
        while True:
            time.sleep(float(self.ctx.get_config("poll_interval_s", default=5)))
            try:
                self.poll()
            except Exception:
                log.exception("mcp-tasks: poll failed")

    def poll(self):
        # Only the gateway delivers gateway tasks; other hermes processes leave them alone.
        in_gateway = getattr(self.ctx._manager, "has_gateway_message_injector", False)
        with self.lock:
            entries = dict(self.local)
            if in_gateway:
                entries |= self.ctx.state.get(STATE_KEY, {})
        for key, entry in entries.items():
            raw = self.ctx.dispatch_tool(entry["get_task"], {"id": entry["id"]})
            handle = task_handle(raw)
            if handle is None:
                if "Unknown task" in str(raw):
                    self.forget(key)
                # Otherwise the server is unreachable or not registered yet; try again later.
                continue
            if handle["status"] == "working":
                continue
            if self.ctx.inject_message(self.message(entry, handle, raw), session_key=entry["session_key"] or None):
                self.forget(key)

    @staticmethod
    def message(entry: dict, handle: dict, raw: str):
        try:
            body = json.loads(raw).get("result", raw)
        except (ValueError, AttributeError):
            body = raw
        body = body if isinstance(body, str) else json.dumps(body)
        if len(body) > MAX_RESULT_CHARS:
            body = body[:MAX_RESULT_CHARS] + "\n[truncated]"
        return f"[Background task {entry['id']} ({entry['tool']}) {handle['status']}]\n{body}"


_tracker: Tracker | None = None


def register(ctx):
    global _tracker
    # Discovery can run again in one process; keep a single polling thread.
    if _tracker is None:
        _tracker = Tracker(ctx)
        threading.Thread(target=_tracker.run, name="mcp-tasks", daemon=True).start()
    else:
        _tracker.ctx = ctx
    ctx.register_hook("post_tool_call", _tracker.on_post_tool_call)
