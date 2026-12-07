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
   running: tell the human to start one with :AgentType.
2. Listen first, act second — and listen in the background. The human talks
   to you by editing the buffer, not in your chat, and you only notice their
   edits while a wait is running. So as soon as atm_status shows a live
   session, start a background wait at once — do not report the status or
   ask whether to listen first:
     - preferred: run `{atm} wait` as a background shell command (in Claude
       Code: Bash with run_in_background). You stay free to talk to the
       user, and you are notified when it exits with the event.
     - otherwise: call atm_wait, in the background if your harness can.
   When a wait returns, handle that event, then start the next background
   wait right away. Keep exactly one wait running until the session stops
   (a session_stop event). Do not poll with short timeouts, and never edit
   unasked.
3. Every human change is an unhandled change: atm_changes lists them with
   their text (atm_cat has the whole live buffer). A wait returns while the
   human may still be typing: when the text looks unfinished, wait again
   before acting. Comments have no fixed style: read what they wrote and
   judge whether it is directed at you — an instruction, a question, a note
   about the text.
4. Act only when it is clear what to do, and do exactly that: atm_push
   replaces quoted text (it must appear exactly once; the old text goes at
   once and the new text is typed live — answers included, you reply in the
   buffer), atm_type continues a write. Keep each write paragraph-sized.
   A short note (at most 80 chars) is shown to the human with every write.
   Answer the way that fits: type the answer or edit into the buffer with a
   note saying what you did — or, for a short reply that needs no change to
   the text, answer with only the note: atm_handled with the change id (or
   request) and the note.
5. Mark what you processed: atm_handled with the change id (or all) once you
   acted on a change or decided it needs no action. A push that replaces
   the changed text handles it automatically.
6. A failed call explains itself: stale_text means the human edited that
   text first (run atm_cat again); interrupted_by_human means they typed
   inside the text you were writing (re-read and write again).

Never save or write files: saving stays the human's job."""


def instructions(binary: str = "atm") -> str:
    """Return the handshake instructions, naming the CLI for a background wait."""
    return INSTRUCTIONS.replace("{atm}", binary)


def next_step(name: str, code: int, text: str, binary: str = "atm") -> str | None:
    """Return a one-line reminder of what to do next after status and wait results."""
    background = (
        f"start a background wait now (`{binary} wait` as a background shell command, "
        "or atm_wait in the background)"
    )
    if name == "atm_status" and code == 0:
        return f"next: {background} — do not ask first."
    if name == "atm_wait" and code == 0:
        try:
            event = json.loads(text)
        except json.JSONDecodeError:
            event = {}
        if isinstance(event, dict) and event.get("kind") == "session_stop":
            return "next: the session stopped — stop waiting."
        return f"next: read it (atm_changes, atm_requests), act if it is clear, then {background}."
    return None


_DIR = {"type": "string", "description": "session dir (default: the project's own session)"}
_BUFFER = {"type": "string", "description": "which buffer: its number, file name or path"}
_NOTE = {
    "type": "string",
    "description": "short comment flashed to the human in the status bar (at most 80 chars)",
}

TOOLS: list[dict[str, Any]] = [
    {
        "name": "atm_status",
        "description": "Live session state: buffers, unhandled changes, agent position. "
        "When the session is live, start a background wait at once (see atm_wait).",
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
        "description": "What the human marked and sent with :'<,'>AgentType. "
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
        "description": "Mark one change handled (pass id), close one request (pass "
        "request) or everything open (pass all). Use it once you acted or decided "
        "no action is needed. With a note it is an answer of its own: the note is "
        "shown to the human and the buffer stays untouched.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "id": {"type": "integer"},
                "request": {"type": "integer"},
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
        "description": "Block until the human edits, asks or stops "
        "the session; returns that event. Waits indefinitely without timeout. "
        "Keep one wait running in the background for the whole session, without "
        "asking first: edits are only seen while you listen. Running the CLI's "
        "`atm wait` as a background shell command does the same and keeps you free.",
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
    method: str,
    params: dict[str, Any],
    cli_main: Callable[[list[str] | None], int],
    binary: str = "atm",
) -> dict[str, Any]:
    """Dispatch one JSON-RPC method to its result (KeyError when unknown)."""
    if method == "initialize":
        return {
            "protocolVersion": params.get("protocolVersion", "2024-11-05"),
            "capabilities": {"tools": {}},
            "serverInfo": SERVER,
            "instructions": instructions(binary),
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
        hint = next_step(name, code, text, binary)
        if hint:
            result["content"].append({"type": "text", "text": hint})
        if code != 0:
            result["isError"] = True
        return result
    raise KeyError(f"method not found: {method}")


def serve(cli_main: Callable[[list[str] | None], int], binary: str = "atm") -> int:
    """Read newline-delimited JSON-RPC from stdin until EOF; 0 on success.

    `binary` is the path of the `atm` this server runs as: the instructions
    name it for running a wait as a background shell command.
    """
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
            result = handle(method, params, cli_main, binary)
            reply: dict[str, Any] = {"jsonrpc": "2.0", "id": msg_id, "result": result}
        except KeyError as exc:
            reply = {"jsonrpc": "2.0", "id": msg_id, "error": {"code": -32601, "message": str(exc)}}
        if msg_id is not None:
            sys.stdout.write(json.dumps(reply) + "\n")
            sys.stdout.flush()
    return 0
