"""MCP server for agent-type-with-me over stdio (`atm mcp`), stdlib only.

One tool per CLI command. Every tool runs the same `atm` entry point this
server was started by, so the MCP surface cannot drift from the binary: what
a tool does is exactly `atm <command> ...`.

    atm_status, atm_buffers, atm_cat, atm_changes, atm_push, atm_type,
    atm_note, atm_wait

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
3. Why you have this access: not to go and do things, but to wait for
   edits in the buffer that are meant for you. When a wait returns, read
   what changed: atm_changes lists the human's changes since you last
   looked, with their text — and a prompt when they marked lines with
   :'<,'>AgentType (atm_cat has the whole live buffer). Reading clears the
   dots the human sees on lines you have not read yet; there is nothing to
   close or mark. A wait returns while the human may still be typing: when
   the text looks unfinished, wait again before acting. Comments have no
   fixed style: judge whether a change is meant for you — an instruction,
   a question, a note about the text — or just the human writing.
4. Act only when it is clear what to do, and do exactly that: atm_push
   replaces quoted text (it must appear exactly once; the old text goes at
   once and the new text is typed live), atm_type continues a write. Keep
   each write paragraph-sized. Answer the way that fits: in the text, with
   a short note (at most 80 chars) saying what you did — or, when nothing
   in the text needs to change, with only a comment: atm_note.
5. A failed call explains itself: stale_text means the human edited that
   text first (run atm_cat again); interrupted_by_human means they typed
   inside the text you were writing (re-read and write again). Reads
   (atm_changes, atm_cat) wait until your own typing is done.

This channel is for live back-and-forth in the human's open buffers. You
can still read any file for context and edit other files as usual; just do
not write the files open in these buffers behind the human's back — type
into the buffer instead, and leave saving to the human."""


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
        return f"next: read it (atm_changes), act if it is meant for you, then {background}."
    return None


_DIR = {"type": "string", "description": "session dir (default: the project's own session)"}
_BUFFER = {"type": "string", "description": "which buffer: its number, file name or path"}
_NOTE = {
    "type": "string",
    "description": "short comment shown to the human in the status line (at most 80 chars)",
}

TOOLS: list[dict[str, Any]] = [
    {
        "name": "atm_status",
        "description": "Live session state: buffers, unread changes, agent position. "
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
        "name": "atm_changes",
        "description": "What the human changed since you last looked, oldest first, "
        "with the text (and the prompt of a :'<,'>AgentType). Reading clears the "
        "human's dots on those lines; all=true lists the ones you read before too. "
        "Comments have no fixed style: judge whether a change is meant for you.",
        "inputSchema": {
            "type": "object",
            "properties": {"all": {"type": "boolean"}, "dir": _DIR},
        },
    },
    {
        "name": "atm_note",
        "description": "Show the human a comment in the status line; nothing is typed. "
        "Answer this way when nothing in the text needs to change.",
        "inputSchema": {
            "type": "object",
            "properties": {"note": _NOTE, "timeout": {"type": "number"}, "dir": _DIR},
            "required": ["note"],
        },
    },
    {
        "name": "atm_push",
        "description": "Replace text in a live buffer. `expect` must appear exactly once; "
        "it is removed at once and `text` is typed live. Answers in the text go the "
        "same way.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "expect": {"type": "string"},
                "text": {"type": "string"},
                "buffer": _BUFFER,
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
    "atm_changes": "changes",
    "atm_note": "note",
    "atm_push": "push",
    "atm_type": "type",
    "atm_wait": "wait",
}


def _tool_flags(name: str, args: dict[str, Any]) -> list[str]:
    """Return the flag-shaped part of a tool call: --json, --all."""
    if name == "atm_status":
        return ["--json"]
    if name == "atm_changes" and args.get("all"):
        return ["--all"]
    return []


def _tool_values(name: str, args: dict[str, Any]) -> list[str]:
    """Return the --key value part of a tool call, in the order the CLI accepts."""
    out: list[str] = []
    tail: list[str] = []
    positional = {"atm_cat": "buffer", "atm_note": "note", "atm_type": "text"}.get(name)
    if positional and positional in args:
        value = str(args[positional])
        # a value like "-h" or "--" would be parsed as an option: put it after "--"
        if value.startswith("-"):
            tail = ["--", value]
        else:
            out.append(value)
    for key in ("buffer", "expect", "text", "note"):
        if key in args and key != positional:
            value = str(args[key])
            # "--key=-x" keeps a dash-led value from being read as an option
            out += [f"--{key}={value}"] if value.startswith("-") else ["--" + key, value]
    for key in ("after",):
        if key in args:
            out += ["--" + key, str(int(args[key]))]
    for key in ("timeout", "dir"):
        if key in args:
            out += ["--" + key, str(args[key])]
    return out + tail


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
        try:
            code = cli_main(argv)
        except SystemExit as exc:  # argparse: a bad call must not end the server
            code = exc.code if isinstance(exc.code, int) else 2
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
