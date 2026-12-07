"""MCP server for agent-type-with-me over stdio (`atm mcp`), stdlib only.

One tool per CLI command. Every tool runs the same `atm` entry point this
server was started by, so the MCP surface cannot drift from the binary: what
a tool does is exactly `atm <command> ...`.

    atm_status, atm_buffers, atm_cat, atm_requests,
    atm_push, atm_type, atm_scratch, atm_wait

Register it with your harness yourself if you want MCP (the session briefing
in AGENT.md names the tool path), for example:

    {"mcpServers": {"agent-type": {"command": "/path/to/bin/atm", "args": ["mcp"]}}}

Failed or rejected writes come back as tool errors (isError) carrying the
same message the CLI prints.
"""

from __future__ import annotations

import io
import json
import logging
import sys
from contextlib import contextmanager, redirect_stderr, redirect_stdout
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from collections.abc import Callable, Iterator

SERVER = {"name": "agent-type-with-me", "version": "0.2.0"}

INSTRUCTIONS = """agent-type-with-me: the human is editing in nvim right now and these tools
talk to their live buffers. Files on disk are never written.
1. atm_requests lists what the human asked: the text they marked, or the line
   their cursor was on. They can also just type an `agent:` line in a buffer.
2. atm_cat returns the live text of every buffer (unsaved edits included).
3. atm_push replaces text: `expect` must appear exactly once in the buffer
   (or once inside the request given as `request`); it is removed at once and
   `text` is typed live. atm_type keeps typing where a push ended.
4. A failed call explains itself: stale_text means the human edited that text
   first (read again); interrupted_by_human means they typed inside the text
   being written and the write was undone.
5. Answer questions with atm_scratch instead of editing text; remove an
   `agent:` line once handled (push with empty text). Never save files."""

_DIR = {"type": "string", "description": "session dir (default: the project's own session)"}
_BUFFER = {"type": "string", "description": "which buffer: its number, file name or path"}

TOOLS: list[dict[str, Any]] = [
    {
        "name": "atm_status",
        "description": "Live session state: mode, shared buffers, open requests, agent position.",
        "inputSchema": {"type": "object", "properties": {"dir": _DIR}},
    },
    {
        "name": "atm_buffers",
        "description": "List the buffers shared with you (number, name, modified).",
        "inputSchema": {"type": "object", "properties": {"dir": _DIR}},
    },
    {
        "name": "atm_cat",
        "description": "The live text of one buffer (pass buffer), or of every shared "
        "buffer with headers (no argument). Unsaved edits included.",
        "inputSchema": {"type": "object", "properties": {"buffer": _BUFFER, "dir": _DIR}},
    },
    {
        "name": "atm_requests",
        "description": "What the human asked: the marked text (region) or the cursor line, "
        "plus their prompt. Open requests first unless all is true.",
        "inputSchema": {
            "type": "object",
            "properties": {"all": {"type": "boolean"}, "dir": _DIR},
        },
    },
    {
        "name": "atm_push",
        "description": "Replace text in a live buffer. `expect` must appear exactly once "
        "(or once inside `request`); it is removed at once and `text` is typed live.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "expect": {"type": "string"},
                "text": {"type": "string"},
                "buffer": _BUFFER,
                "request": {"type": "integer"},
                "timeout": {"type": "number"},
                "dir": _DIR,
            },
            "required": ["expect", "text"],
        },
    },
    {
        "name": "atm_type",
        "description": "Keep typing word-sized text where the last push ended.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {"type": "string"},
                "buffer": _BUFFER,
                "timeout": {"type": "number"},
                "dir": _DIR,
            },
            "required": ["text"],
        },
    },
    {
        "name": "atm_scratch",
        "description": "Show text in the answer panel (style bottom or split); "
        "empty text closes it.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {"type": "string"},
                "style": {"type": "string", "enum": ["bottom", "split"]},
                "dir": _DIR,
            },
            "required": ["text"],
        },
    },
    {
        "name": "atm_wait",
        "description": "Block until the human edits, asks, answers a review prompt or stops "
        "the session; returns that event. Waits indefinitely without timeout.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "after": {"type": "integer"},
                "timeout": {"type": "number"},
                "dir": _DIR,
            },
        },
    },
]

TOOL_COMMANDS = {
    "atm_status": "status",
    "atm_buffers": "buffers",
    "atm_cat": "cat",
    "atm_requests": "requests",
    "atm_push": "push",
    "atm_type": "type",
    "atm_scratch": "scratch",
    "atm_wait": "wait",
}


def build_argv(name: str, args: dict[str, Any]) -> list[str]:
    """Build the argv a tool call becomes; KeyError when the tool is unknown."""
    argv = [TOOL_COMMANDS[name]]
    if name == "atm_status":
        argv.append("--json")
    if name == "atm_requests" and args.get("all"):
        argv.append("--all")
    if name == "atm_cat" and "buffer" in args:
        argv.append(str(args["buffer"]))
    for key in ("buffer", "expect", "text", "style"):
        if key in args and not (name == "atm_cat" and key == "buffer"):
            argv += ["--" + key, str(args[key])]
    for key in ("request", "after"):
        if key in args:
            argv += ["--" + key, str(int(args[key]))]
    if "timeout" in args:
        argv += ["--timeout", str(args["timeout"])]
    if "dir" in args:
        argv += ["--dir", str(args["dir"])]
    return argv


@contextmanager
def _diagnostics(stream: io.StringIO) -> Iterator[None]:
    """Route the CLI's log output into `stream` for the duration."""
    root = logging.getLogger()
    saved = root.handlers[:]
    handler = logging.StreamHandler(stream)
    root.handlers = [handler]
    try:
        yield
    finally:
        root.handlers = saved


def run_cli(cli_main: Callable[[list[str] | None], int], argv: list[str]) -> tuple[int, str]:
    """Run `atm <argv>` in-process; return its exit code and everything it printed."""
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err), _diagnostics(err):
        code = cli_main(argv)
    text = out.getvalue()
    if err.getvalue():
        text += ("\n" if text else "") + err.getvalue()
    return code, text.rstrip("\n")


def _err(message: str) -> dict[str, Any]:
    return {
        "content": [{"type": "text", "text": json.dumps({"ok": False, "error": message})}],
        "isError": True,
    }


def handle(
    method: str, params: dict[str, Any], cli_main: Callable[[list[str] | None], int]
) -> dict[str, Any]:
    """Dispatch one JSON-RPC method to its result (KeyError when unknown)."""
    if method == "initialize":
        return {
            "protocolVersion": params.get("protocolVersion", "2024-11-05"),
            "capabilities": {"tools": {}},
            "serverInfo": SERVER,
            "instructions": INSTRUCTIONS,
        }
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": TOOLS}
    if method == "tools/call":
        name = str(params.get("name", ""))
        args = params.get("arguments") or {}
        try:
            argv = build_argv(name, args)
        except (KeyError, TypeError, ValueError) as exc:
            return _err(f"bad tool call: {exc}")
        code, text = run_cli(cli_main, argv)
        result: dict[str, Any] = {"content": [{"type": "text", "text": text}]}
        if code != 0:
            result["isError"] = True
        return result
    raise KeyError(f"method not found: {method}")


def serve(cli_main: Callable[[list[str] | None], int]) -> int:
    """Read newline-delimited JSON-RPC from stdin until EOF; 0 on success."""
    logging.getLogger().setLevel(logging.WARNING)
    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(msg, dict):
            continue
        method = str(msg.get("method", ""))
        if method.startswith("notifications/"):
            continue
        msg_id = msg.get("id")
        params = msg.get("params")
        if not isinstance(params, dict):
            params = {}
        try:
            result = handle(method, params, cli_main)
            reply: dict[str, Any] = {"jsonrpc": "2.0", "id": msg_id, "result": result}
        except KeyError as exc:
            reply = {"jsonrpc": "2.0", "id": msg_id, "error": {"code": -32601, "message": str(exc)}}
        if msg_id is not None:
            sys.stdout.write(json.dumps(reply) + "\n")
            sys.stdout.flush()
    return 0
