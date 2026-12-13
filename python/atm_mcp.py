"""MCP server for agent-type-with-me over stdio (`atm mcp`), stdlib only.

One tool per CLI command. Every tool runs the same `atm` entry point this
server was started by, so the MCP surface cannot drift from the binary: what
a tool does is exactly `atm <command> ...`.

    atm_status, atm_buffers, atm_cat, atm_changes, atm_consume, atm_claim,
    atm_push, atm_release, atm_note, atm_notifications, atm_wait

:AgentType registers it for the project (or run `atm install-mcp`). The
handshake instructions, the tool descriptions and the `next:` line on status
and wait results are everything an agent learns about this tool: it never
reads this repository.

Failed or rejected writes come back as tool errors (isError) carrying the
same message the CLI prints.
"""

from __future__ import annotations

import contextlib
import ctypes
import io
import json
import logging
import os
import queue
import shutil
import signal
import subprocess
import sys
import threading
import time
from contextlib import contextmanager, redirect_stderr, redirect_stdout
from pathlib import Path
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from collections.abc import Callable, Iterator

SERVER = {"name": "agent-type-with-me", "version": "0.5.0"}

INSTRUCTIONS = """agent-type-with-me: the human is editing live nvim buffers right now; these
tools read them and type into them.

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
   wait right away (with `after` set to the returned event's `n`, so queued
   events are not skipped). Keep exactly one wait running until the session stops
   (a session_stop event). Do not poll with short timeouts, and never edit
   unasked.
3. Why you have this access: not to go and do things, but to wait for
   edits in the buffer that are meant for you. When a wait returns, read
   what changed: atm_changes lists the human's changes since you last
   looked, with their text — and a prompt when they marked lines with
   :'<,'>AgentType (atm_cat has the whole live buffer, and counts as
   reading too, so list asks with atm_changes before a bare atm_cat).
   Reading clears the dots the human sees on lines you have not read yet;
   there is nothing to close or mark. A wait returns while the human may
   still be typing: when the text looks unfinished, wait again before
   acting. atm_notifications replays the feed (including approve outcomes)
   when a wait cursor may have skipped events. Comments have no fixed
   style: judge whether a change is meant
   for you — an instruction, a question, a note about the text — or just
   the human writing. Act on an input inside a turn. A :AgentType <prompt>
   ask already opened one (atm_status shows its prompt): claim directly.
   Otherwise take the change in with atm_consume. Consuming never edits
   text, and can quote only the part meant for you with expect — the rest
   stays on offer. One turn permits several claims or one note, in the same
   step; atm_wait ends the step and refuses while the turn is unfulfilled.
   Then decide whether you need to edit at all.
4. Act only when it is clear what to do, and do exactly that — only inside
   a region you claimed: atm_claim quotes current text (exactly once;
   insert_after claims the point right after it — include a leading newline
   to answer below the line) and gives you the claim id; atm_push with that
   claim writes inside it (the new text is typed live after the old text,
   which is then removed; the claim is spent by a successful push). To keep
   writing, claim the new
   tail again; release claims you will not use. Keep each write
   paragraph-sized. Answer the way that fits: in the text, with a short
   note (at most 80 bytes) saying what you did — or, when nothing in the
   text needs to change, with only a comment: atm_note. In approve mode an
   atm_push answer carries pending_approval and notifications_after: the
   text is in but not settled — the human approves/undoes it with the cursor
   in the region; pass notifications_after as `after` to your next wait to
   learn the outcome (edit_approved/edit_undone).
5. A failed call explains itself in its detail: stale_text means the human
   edited that text first (run atm_cat again); claim_lost/no_such_claim
   means the claim is gone — they typed inside it, or it was already spent
   or released (claim again); interrupted_by_human means the same during a
   write, which was undone (re-read and write again); consume_required
   means no turn is open (atm_consume first), turn_open that the current
   one is unsatisfied, turn_unfulfilled that atm_wait refused to end the
   step; ambiguous_text, too_large, buffer_required and session_stopped
   name themselves. Pass the returned event's `n` as `after` to your next wait
   so queued events are not skipped."""


def instructions(binary: str = "atm") -> str:
    """Return the handshake instructions, naming the CLI for a background wait."""
    return INSTRUCTIONS.replace("{atm}", binary)


def tools(binary: str = "atm") -> list[dict[str, Any]]:
    """Return the tool list, naming the CLI path where a description needs it."""
    return json.loads(json.dumps(TOOLS).replace("{atm}", binary))


def _json_obj(text: str) -> dict[str, Any]:
    """Parse a JSON object from a tool result text, or return {}."""
    try:
        obj = json.loads(text)
    except json.JSONDecodeError:
        return {}
    return obj if isinstance(obj, dict) else {}


_OUTCOME_KINDS = {
    "edit_pending",
    "edit_approved",
    "edit_undone",
    "edit_saved",
    "edit_takeover",
    "edit_dropped",
    "claim_lost",
    "claim_expired",
    "change_dropped",
    "request_consumed",
}


def _wait_hint(event: dict[str, Any], background: str) -> str:
    """Return the next-step hint after a completed wait."""
    if event.get("kind") == "session_stop":
        if event.get("reason") == "session_changed":
            return "next: the session changed — re-check atm_status and wait again with after=0."
        if event.get("reason") == "stale_heartbeat":
            return (
                "next: the session stopped responding — re-check atm_status; "
                "if it is live again, wait again."
            )
        return "next: the session stopped — re-check atm_status before waiting again."
    after = event.get("n")
    suffix = f" with after={after}" if type(after) is int else ""
    if event.get("kind") in _OUTCOME_KINDS:
        return f"next: that event is settled information — start the next background wait{suffix}."
    hint = f"read it (atm_changes), act if it is meant for you, then {background}{suffix}"
    return f"next: {hint}."


def _push_hint(resp: dict[str, Any], background: str) -> str | None:
    """Return the next-step hint after a push (pending outcome, or re-wait)."""
    after = resp.get("notifications_after")
    suffix = f" with after={after}" if type(after) is int else ""
    if resp.get("pending_approval"):
        if type(after) is int:
            return (
                "next: this edit is pending approval — wait with "
                f"after={after} to learn whether it was approved or undone."
            )
        return "next: this edit is pending approval — wait to learn the outcome."
    if type(after) is int:
        return f"next: keep listening — {background}{suffix}."
    return None


def _changes_hint(text: str) -> str | None:
    """Return a consume-first hint when a changes result carries an ask."""
    for line in text.splitlines():
        if _json_obj(line).get("prompt"):
            return "next: consume the ask (atm_consume) before claiming its region."
    return None


def _flow_hint(name: str, text: str, background: str) -> str | None:
    """Return next-step hints for the flow tools (changes/consume/claim/note/notifications)."""
    hint: str | None = None
    if name == "atm_changes":
        hint = _changes_hint(text)
    elif name == "atm_consume":
        hint = "next: claim a region (atm_claim) if you need to edit, then push inside it."
    elif name == "atm_claim":
        claim_id = _json_obj(text).get("claim_id")
        if type(claim_id) is int:
            hint = f"next: push inside claim {claim_id} (atm_push), or release it."
        else:
            hint = "next: push inside the claimed region (atm_push), or release it."
    elif name == "atm_note":
        hint = f"next: keep listening — {background}."
    elif name == "atm_notifications":
        latest = 0
        for line in text.splitlines():
            n = _json_obj(line).get("n")
            if type(n) is int:
                latest = max(latest, n)
        hint = f"next: wait with after={latest} to catch what comes next."
    return hint


def next_step(name: str, code: int, text: str, binary: str = "atm") -> str | None:
    """Return a one-line reminder of what to do next after a tool result."""
    background = (
        f"start a background wait now (`{binary} wait` as a background shell command, "
        "or atm_wait in the background)"
    )
    if code != 0:
        if name == "atm_status":
            return "next: tell the human to start a session with :AgentType."
        return None
    if name == "atm_status":
        stale_hint = (
            "next: the session heartbeat is stale (nvim crashed or is blocked) — "
            "do not claim or push; atm_wait will report stale_heartbeat. "
            "Tell the human; a fresh :AgentType in nvim recovers it."
        )
        return (
            stale_hint
            if _json_obj(text).get("stale_heartbeat")
            else f"next: {background} — do not ask first."
        )
    if name == "atm_wait":
        return _wait_hint(_json_obj(text), background)
    if name == "atm_push":
        return _push_hint(_json_obj(text), background)
    return _flow_hint(name, text, background)


_DIR = {"type": "string", "description": "session dir (default: the project's own session)"}
_BUFFER = {"type": "string", "description": "which buffer: its number, file name or path"}
_NOTE = {
    "type": "string",
    "description": (
        "short comment shown to the human on their editor's message line (at most 80 bytes)"
    ),
}

TOOLS: list[dict[str, Any]] = [
    {
        "name": "atm_status",
        "description": "Live session state: mode, buffers, unread changes, claimed regions "
        "and pending approvals. When the session is live, start a background wait "
        "at once (see atm_wait).",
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
        "with the text (and the prompt of a :'<,'>AgentType ask). Reading clears "
        "the human's dots on those lines; all=true lists the ones you read before "
        "too. Comments have no fixed style: judge whether a change is meant for "
        "you; consume an ask that is (atm_consume).",
        "inputSchema": {
            "type": "object",
            "properties": {"all": {"type": "boolean"}, "dir": _DIR},
        },
    },
    {
        "name": "atm_consume",
        "description": "Take an input in: the whole change, or only the part "
        "quoted in `expect` (the rest stays on offer). This opens the turn in "
        "which you claim areas or send one note. Do this before claiming.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "id": {"type": "integer"},
                "expect": {"type": "string"},
                "timeout": {"type": "number"},
                "dir": _DIR,
            },
            "required": ["id"],
        },
    },
    {
        "name": "atm_claim",
        "description": "Claim the region you may write into, quoting current text "
        "`expect` (exactly once, or once inside one change's lines via `change`). "
        "insert_after claims the point just after `expect` instead. Returns the "
        "claim id for atm_push.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "expect": {"type": "string"},
                "buffer": _BUFFER,
                "change": {"type": "integer"},
                "insert_after": {"type": "boolean"},
                "timeout": {"type": "number"},
                "dir": _DIR,
            },
            "required": ["expect"],
        },
    },
    {
        "name": "atm_notifications",
        "description": "The human event feed since `after` (human edits, asks, claim and "
        "approve outcomes, session start/stop), as JSON lines. Use it to recover "
        "events a wait may have started after.",
        "inputSchema": {
            "type": "object",
            "properties": {"after": {"type": "integer"}, "dir": _DIR},
        },
    },
    {
        "name": "atm_note",
        "description": "Show the human a comment on their editor's message line; "
        "nothing is typed. Answer this way when nothing in the text needs to change.",
        "inputSchema": {
            "type": "object",
            "properties": {"note": _NOTE, "timeout": {"type": "number"}, "dir": _DIR},
            "required": ["note"],
        },
    },
    {
        "name": "atm_push",
        "description": "Write inside a claimed region (`claim` from atm_claim). "
        "`text` is typed live after the old text, which is then removed. "
        "`expect` defaults to the text you claimed; pass it only to correct a "
        "stale quote. For an insertion claim text is typed at the claim point. "
        "Answers in the text go the same way.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "claim": {"type": "integer"},
                "expect": {"type": "string"},
                "text": {"type": "string"},
                "buffer": _BUFFER,
                "note": _NOTE,
                "timeout": {"type": "number"},
                "dir": _DIR,
            },
            "required": ["claim", "text"],
        },
    },
    {
        "name": "atm_release",
        "description": "Give a claim back without writing into it.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "claim": {"type": "integer"},
                "timeout": {"type": "number"},
                "dir": _DIR,
            },
            "required": ["claim"],
        },
    },
    {
        "name": "atm_wait",
        "description": "Block until the human edits, asks or stops "
        "the session; returns that event. Waits indefinitely without timeout. "
        "Keep one wait running in the background for the whole session, without "
        "asking first: edits are only seen while you listen. Running `{atm} wait` "
        "as a background shell command does the same and keeps you free.",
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
    "atm_consume": "consume",
    "atm_claim": "claim",
    "atm_push": "push",
    "atm_release": "release",
    "atm_note": "note",
    "atm_notifications": "notifications",
    "atm_wait": "wait",
}

_REQUIRED = {
    "atm_push": ("claim", "text"),
    "atm_claim": ("expect",),
    "atm_consume": ("id",),
    "atm_release": ("claim",),
    "atm_note": ("note",),
}
_INT_FIELDS = {"claim", "change", "id", "after"}
_STRING_FIELDS = {"expect", "text", "note", "dir"}


def _check_types(name: str, args: dict[str, Any]) -> None:
    """Reject wrongly-typed optional tool fields (booleans are not ints here)."""
    for field in _INT_FIELDS & args.keys():
        value = args[field]
        if isinstance(value, bool) or not isinstance(value, int):
            raise TypeError(f"{name} argument {field} must be an integer")
    for field in _STRING_FIELDS & args.keys():
        if not isinstance(args[field], str):
            raise TypeError(f"{name} argument {field} must be a string")
    if "buffer" in args and (
        isinstance(args["buffer"], bool) or not isinstance(args["buffer"], (str, int))
    ):
        raise TypeError(f"{name} argument buffer must be a string or integer")
    if "timeout" in args:
        value = args["timeout"]
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise TypeError(f"{name} argument timeout must be a number")
    for field in ("all", "insert_after"):
        if field in args and not isinstance(args[field], bool):
            raise TypeError(f"{name} argument {field} must be a boolean")


def _validate(name: str, args: dict[str, Any]) -> None:
    """Reject missing/wrongly-typed required tool fields before any CLI runs.

    The schema declares them required; without this a missing `text` would
    silently become the CLI's empty default (a deletion), and booleans
    would pass as ints.
    """
    for field in _REQUIRED.get(name, ()):
        if field not in args:
            raise ValueError(f"{name} missing required argument: {field}")
    _check_types(name, args)


def _tool_flags(name: str, args: dict[str, Any]) -> list[str]:
    """Return the flag-shaped part of a tool call: --json, --all, --id."""
    if name == "atm_status":
        return ["--json"]
    out: list[str] = []
    if name == "atm_changes" and args.get("all"):
        out.append("--all")
    if name == "atm_consume" and "id" in args:
        out += ["--id", str(int(args["id"]))]
    if name == "atm_claim" and args.get("insert_after"):
        out.append("--insert-after")
    return out


def _tool_values(name: str, args: dict[str, Any]) -> list[str]:
    """Return the --key value part of a tool call, in the order the CLI accepts."""
    out: list[str] = []
    tail: list[str] = []
    positional = {"atm_cat": "buffer", "atm_note": "note"}.get(name)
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
    for key in ("after", "claim", "change"):
        if key in args:
            out += ["--" + key, str(int(args[key]))]
    for key in ("timeout", "dir"):
        if key in args:
            out += ["--" + key, str(args[key])]
    return out + tail


def build_argv(name: str, args: dict[str, Any]) -> list[str]:
    """Build the argv a tool call becomes; KeyError when the tool is unknown."""
    command = TOOL_COMMANDS[name]
    _validate(name, args)
    return [command, *_tool_flags(name, args), *_tool_values(name, args)]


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
        except Exception as exc:  # noqa: BLE001 - tool error, never server death
            code = 1
            err.write(f"error: {exc}")
    text = out.getvalue()
    if err.getvalue():
        text += ("\n" if text else "") + err.getvalue()
    return code, text.rstrip("\n")


def _tool_result(name: str, code: int, text: str, binary: str) -> dict[str, Any]:
    """Shape a tool call's outcome (with its `next:` hint) as an MCP result."""
    result: dict[str, Any] = {"content": [{"type": "text", "text": text}]}
    hint = next_step(name, code, text, binary)
    if hint:
        result["content"].append({"type": "text", "text": hint})
    if code != 0:
        result["isError"] = True
    return result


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
        return {"tools": tools(binary)}
    if method == "tools/call":
        name = str(params.get("name", ""))
        args = params.get("arguments") or {}
        try:
            argv = build_argv(name, args)
        except (KeyError, TypeError, ValueError) as exc:
            return _err(f"bad tool call: {exc}")
        code, text = run_cli(cli_main, argv)
        return _tool_result(name, code, text, binary)
    raise KeyError(f"method not found: {method}")


def _msg_id(value: object) -> str | int | None:
    """Return a JSON-RPC id usable as a reply/pending key, else None."""
    if isinstance(value, bool):
        return None
    return value if isinstance(value, (str, int)) else None


def _send(obj: dict[str, Any]) -> None:
    """Write one JSON-RPC message to stdout; a vanished client ends the server."""
    try:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()
    except BrokenPipeError:
        raise SystemExit(0) from None


def _pdeathsig_for(ppid: int) -> Callable[[], None]:
    """Return a preexec hook asking the kernel to SIGKILL the child on parent death.

    The ppid check closes the race where the server dies between fork and
    prctl: the child then already has a new parent and kills itself.
    Linux-only (``libc.so.6``/prctl): on macOS this is a no-op and wait
    children rely on the server's SIGTERM/EOF cleanup instead.
    """

    def hook() -> None:
        try:
            libc = ctypes.CDLL("libc.so.6", use_errno=True)
            # SIGKILL, not SIGTERM: a stopped (SIGSTOPped) child stays
            # pending under SIGTERM forever; SIGKILL reaps it regardless
            libc.prctl(1, signal.SIGKILL)  # PR_SET_PDEATHSIG
        except (OSError, AttributeError):
            return
        if os.getppid() != ppid:
            os.kill(os.getpid(), signal.SIGKILL)

    return hook


def _send_result(msg_id: str | int | None, result: dict[str, Any]) -> None:
    """Send a result envelope for `msg_id` (notifications carry no reply)."""
    if msg_id is not None:
        _send({"jsonrpc": "2.0", "id": msg_id, "result": result})


def _start_wait(
    msg_id: object,
    params: dict[str, Any],
    binary: str,
    pending: dict[str | int, dict[str, Any]],
    counter: list[int],
) -> None:
    """Run one atm_wait as a subprocess and park it in `pending`."""
    try:
        argv = build_argv("atm_wait", params.get("arguments") or {})
    except (KeyError, TypeError, ValueError) as exc:
        _send_result(_msg_id(msg_id), _err(f"bad tool call: {exc}"))
        return
    try:
        # argv is built by build_argv from validated tool arguments;
        # binary is this server's own CLI path.
        # PDEATHSIG via preexec is the point (no orphan waits on server
        # death); the hook only calls prctl(2), nothing else.
        proc = subprocess.Popen(  # noqa: S603
            [binary, *argv],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            preexec_fn=_pdeathsig_for(os.getpid()),  # noqa: PLW1509 - hook only calls prctl(2)
        )
    except OSError as exc:
        _send_result(_msg_id(msg_id), _err(f"could not start wait: {exc}"))
        return
    counter[0] += 1
    # keyed by our own counter, never the client id: duplicate client ids
    # must not orphan a running wait subprocess by overwriting its entry
    finite = False
    for i, tok in enumerate(argv[:-1]):
        if tok == "--timeout":
            try:
                finite = float(argv[i + 1]) > 0
            except ValueError:
                finite = False
    pending[f"wait-{counter[0]}"] = {
        "id": _msg_id(msg_id),
        "name": "atm_wait",
        "proc": proc,
        "finite": finite,
    }


def _dispatch(
    msg: dict[str, Any],
    cli_main: Callable[[list[str] | None], int],
    binary: str,
    pending: dict[str | int, dict[str, Any]],
    counter: list[int],
) -> None:
    """Handle one parsed message: waits go async, everything else sync."""
    method = str(msg.get("method", ""))
    params = msg.get("params")
    if not isinstance(params, dict):
        params = {}
    msg_id = _msg_id(msg.get("id"))
    if method == "tools/call" and str(params.get("name", "")) == "atm_wait":
        _start_wait(msg.get("id"), params, binary, pending, counter)
        return
    if method.startswith("notifications/"):
        return
    try:
        result = handle(method, params, cli_main, binary)
    except KeyError as exc:
        if msg_id is not None:
            _send(
                {
                    "jsonrpc": "2.0",
                    "id": msg_id,
                    "error": {"code": -32601, "message": str(exc)},
                }
            )
        return
    except Exception as exc:  # noqa: BLE001 - one bad call must not kill the server
        _send_result(msg_id, _err(f"error: {exc}"))
        return
    _send_result(msg_id, result)


def _finish_ready(
    pending: dict[str | int, dict[str, Any]], binary: str, eof_at: float | None = None
) -> None:
    """Send answers for exited waits; terminate stragglers past the EOF grace."""
    if eof_at is not None and pending and time.monotonic() - eof_at > _EOF_GRACE_S:
        # drain grace over: terminate, then kill anything that ignores it
        # (a SIGSTOPped wait child would otherwise wedge shutdown forever)
        for entry in pending.values():
            if not entry.get("terminated"):
                entry["proc"].terminate()
                entry["terminated"] = True
                entry["term_at"] = time.monotonic()
            elif time.monotonic() - entry.get("term_at", 0.0) > 1.0:
                entry["proc"].kill()
    for key in list(pending):
        entry = pending[key]
        proc = entry["proc"]
        if proc.poll() is None:
            continue
        out, err = proc.communicate()
        text = out or ""
        if err:
            text += ("\n" if text else "") + err
        if not text and entry.get("terminated"):
            text = "wait ended (server shutdown)"
        _send_result(
            entry["id"],
            _tool_result(entry["name"], proc.returncode or 0, text.rstrip("\n"), binary),
        )
        del pending[key]


def _next_item(incoming: queue.Queue[str | None], tick: object) -> object:
    """Return the next stdin line, the tick sentinel on timeout, or None at EOF."""
    try:
        return incoming.get(timeout=0.05)
    except queue.Empty:
        return tick


def _parse_line(line: str) -> dict[str, Any] | None:
    """Parse one stdin line as a JSON object message, or None."""
    try:
        msg = json.loads(line)
    except json.JSONDecodeError:
        return None
    return msg if isinstance(msg, dict) else None


def _on_eof(pending: dict[str | int, dict[str, Any]], *, eof: bool) -> bool:
    """Terminate unbounded waits once (client gone); report the new EOF state."""
    if not eof:
        for entry in pending.values():
            if not entry["finite"]:
                entry["proc"].terminate()
                entry["terminated"] = True
                entry["term_at"] = time.monotonic()
    return True


def _dispatch_item(
    item: object,
    cli_main: Callable[[list[str] | None], int],
    binary: str,
    pending: dict[str | int, dict[str, Any]],
    counter: list[int],
) -> None:
    """Parse and dispatch one stdin line (waits go async, the rest sync)."""
    line = str(item).strip()
    msg = _parse_line(line) if line else None
    if msg is not None:
        _dispatch(msg, cli_main, binary, pending, counter)


_EOF_GRACE_S = 2.0  # seconds to drain finite waits after stdin EOF


def _reader_thread(incoming: queue.Queue[str | None]) -> None:
    """Feed stdin lines into the queue, then the EOF sentinel."""
    log = logging.getLogger("atm")
    try:
        for raw in sys.stdin:
            incoming.put(raw)
    except Exception as exc:  # noqa: BLE001 - stdin died; EOF sentinel below handles it
        log.debug("stdin reader ended: %s", exc)
    incoming.put(None)


def _serve_tail(
    pending: dict[str | int, dict[str, Any]], binary: str, *, eof: bool, eof_at: float
) -> bool:
    """Finish ready waits; return True when an EOF'd server should exit."""
    _finish_ready(pending, binary, eof_at if eof else None)
    return eof and not pending


def _resolve_binary(binary: str) -> str:
    """Resolve a bare `atm` to an absolute path for spawning wait subprocesses."""
    if binary != "atm":
        return binary
    # production passes this CLI's absolute path; a bare name only works
    # when atm is on PATH — fall back to argv[0] resolved, else keep it
    return shutil.which("atm") or str(Path(sys.argv[0]).resolve())


def _install_term_handler(pending: dict[str | int, dict[str, Any]]) -> None:
    """Terminate wait subprocesses on SIGTERM (not available off-main-thread)."""

    def _terminate_all() -> None:
        """Kill every pending wait subprocess (server going away).

        SIGKILL, not terminate: a SIGSTOPped child stays pending under
        SIGTERM and would outlive the server as an orphan.
        """
        for entry in pending.values():
            entry["proc"].kill()

    # os._exit, not sys.exit: run_cli catches SystemExit (meant for argparse)
    # and would turn a shutdown into a fake empty success mid-call.
    def _term_handler(signum: int, frame: object) -> None:  # noqa: ARG001 - signal signature
        _terminate_all()
        with contextlib.suppress(OSError):
            sys.stdout.flush()
        os._exit(0)

    with contextlib.suppress(ValueError, OSError):
        signal.signal(signal.SIGTERM, _term_handler)


def serve(cli_main: Callable[[list[str] | None], int], binary: str = "atm") -> int:
    """Read newline-delimited JSON-RPC from stdin until EOF; 0 on success.

    `binary` is the path of the `atm` this server runs as: the instructions
    name it for running a wait as a background shell command.

    An `atm_wait` call runs as a subprocess off the main loop: a wait held
    open for the next human event must not starve every other tool on this
    connection (the instructions tell the agent to keep one wait running).
    Other calls are answered in-process, in arrival order; wait answers are
    sent when their subprocess exits. On EOF, finite waits are drained and
    unbounded ones are terminated (the client is gone).
    """
    logging.getLogger().setLevel(logging.WARNING)
    binary = _resolve_binary(binary)
    incoming: queue.Queue[str | None] = queue.Queue()
    threading.Thread(target=_reader_thread, args=(incoming,), daemon=True).start()
    pending: dict[str | int, dict[str, Any]] = {}
    counter = [0]
    tick = object()
    eof = False
    eof_at = 0.0
    _install_term_handler(pending)
    while True:
        item = _next_item(incoming, tick)
        if item is None:
            if not eof:
                eof_at = time.monotonic()
            eof = _on_eof(pending, eof=eof)
            if not pending:
                break
        elif item is not tick:
            _dispatch_item(item, cli_main, binary, pending, counter)
        if _serve_tail(pending, binary, eof=eof, eof_at=eof_at):
            break
    return 0
