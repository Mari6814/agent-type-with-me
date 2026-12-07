"""MCP server for agent-type-with-me over stdio (`atm mcp`), stdlib only.

One tool per CLI command. Every tool runs the same `atm` entry point this
server was started by, so the MCP surface cannot drift from the binary: what
a tool does is exactly `atm <command> ...`.

    atm_status, atm_buffers, atm_cat, atm_requests, atm_changes,
    atm_handled, atm_push, atm_type, atm_wait

Register it with your harness yourself if you want MCP (the session briefing
in AGENT.md names the tool path), or run `atm install-mcp` once to write the
configs for opencode and claude into the project root.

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

SERVER = {"name": "agent-type-with-me", "version": "0.3.0"}

INSTRUCTIONS = """agent-type-with-me: the human is editing live nvim buffers right now; these
tools read them and type into them. Files on disk are never written.

1. atm_status shows the live session. When it fails, no nvim session is
   running: tell the human to start one with :AgentTypeStart.
2. Listen first, act second: the human talks to you by editing the buffer,
   not by messaging you, and you only see their edits while you listen.
   As soon as atm_status shows a live session, call atm_wait right away —
   do not stop to report the status or ask whether to start listening.
   atm_wait blocks until the human edits, asks or stops; after you handled
   what it returned, call atm_wait again. Keep listening until the session
   stops, and never edit unasked.
3. Every human change is an unhandled change: atm_changes lists them with
   their text (atm_cat has the whole live buffer). Comments have no fixed
   style: read what they wrote and judge whether it is directed at you —
   an instruction, a question, a note about the text.
4. Act only when it is clear what to do, and do exactly that: atm_push
   replaces quoted text (it must appear exactly once; the old text goes at
   once and the new text is typed live — answers included, you reply in the
   buffer), atm_type continues a write. Keep each write paragraph-sized.
   A short note (at most 80 chars) is flashed to the human while you write.
5. Mark what you processed: atm_handled with the change id (or all) once you
   acted on a change or decided it needs no action. A push that replaces
   the changed text handles it automatically.
6. A failed call explains itself: stale_text means the human edited that
   text first (run atm_cat again); interrupted_by_human means they typed
   inside the text you were writing (re-read and write again).

Never save or write files: saving stays the human's job."""

_DIR = {"type": "string", "description": "session dir (default: the project's own session)"}
_BUFFER = {"type": "string", "description": "which buffer: its number, file name or path"}
_NOTE = {
    "type": "string",
    "description": "short comment flashed to the human in the status bar (at most 80 chars)",
}

TOOLS: list[dict[str, Any]] = [
    {
        "name": "atm_status",
        "description": "Live session state: mode, buffers, unhandled changes, agent position. "
        "When the session is live, handle open changes and then call atm_wait at once.",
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
        "description": "What the human marked and asked with :AgentTypeAsk. "
        "Open requests first unless all is true.",
        "inputSchema": {
            "type": "object",
            "properties": {"all": {"type": "boolean"}, "dir": _DIR},
        },
    },
    {
        "name": "atm_changes",
        "description": "The human's buffer changes, oldest first, with their text — "
        "unhandled ones only, unless all is true. Comments have no fixed style: "
        "read them and judge whether one is directed at you.",
        "inputSchema": {
            "type": "object",
            "properties": {"all": {"type": "boolean"}, "dir": _DIR},
        },
    },
    {
        "name": "atm_handled",
        "description": "Mark one change handled (pass id) or every open change (pass all). "
        "Use it once you acted on a change or decided it needs no action.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "id": {"type": "integer"},
                "all": {"type": "boolean"},
                "note": _NOTE,
                "dir": _DIR,
            },
        },
    },
    {
        "name": "atm_push",
        "description": "Replace text in a live buffer. `expect` must appear exactly once "
        "(or once inside `request`); it is removed at once and `text` is typed live. "
        "Answers go into the buffer the same way.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "expect": {"type": "string"},
                "text": {"type": "string"},
                "buffer": _BUFFER,
                "request": {"type": "integer"},
                "note": _NOTE,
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
                "note": _NOTE,
                "timeout": {"type": "number"},
                "dir": _DIR,
            },
            "required": ["text"],
        },
    },
    {
        "name": "atm_wait",
        "description": "Block until the human edits, asks, answers a review prompt or stops "
        "the session; returns that event. Waits indefinitely without timeout. "
        "Call it whenever you are idle in a live session — without asking first — "
        "and again after handling each event: edits are only seen while you listen.",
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
    "atm_changes": "changes",
    "atm_handled": "handled",
    "atm_push": "push",
    "atm_type": "type",
    "atm_wait": "wait",
}


def _tool_flags(name: str, args: dict[str, Any]) -> list[str]:
    """Return the flag-shaped part of a tool call: --json, --all, --id."""
    if name == "atm_status":
        return ["--json"]
    out: list[str] = []
    if name in ("atm_requests", "atm_changes", "atm_handled") and args.get("all"):
        out.append("--all")
    elif name == "atm_handled" and "id" in args:
        out += ["--id", str(int(args["id"]))]
    return out


def _tool_values(name: str, args: dict[str, Any]) -> list[str]:
    """Return the --key value part of a tool call, in the order the CLI accepts."""
    out: list[str] = []
    if name == "atm_cat" and "buffer" in args:
        out.append(str(args["buffer"]))
    for key in ("buffer", "expect", "text", "note"):
        if key in args and not (name == "atm_cat" and key == "buffer"):
            out += ["--" + key, str(args[key])]
    for key in ("request", "after"):
        if key in args:
            out += ["--" + key, str(int(args[key]))]
    for key in ("timeout", "dir"):
        if key in args:
            out += ["--" + key, str(args[key])]
    return out


def build_argv(name: str, args: dict[str, Any]) -> list[str]:
    """Build the argv a tool call becomes; KeyError when the tool is unknown."""
    return [TOOL_COMMANDS[name], *_tool_flags(name, args), *_tool_values(name, args)]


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
