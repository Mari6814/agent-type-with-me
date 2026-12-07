"""Core logic for the agent-side CLI of agent-type-with-me.

Everything is file based: the nvim plugin publishes the live buffers in a
session dir and consumes write requests from the same directory, so this
module works from any process with stdlib only.

Session dir (lua/agent_type/util.lua computes the identical path):
    ${ATM_DIR:-${TMPDIR:-/tmp}/type-with-me/<basename>-<sha256(root)[:8]>}
where root is the git work tree containing the directory, or the directory
itself outside a repository. When no session exists there, the single active
session anywhere under type-with-me/ is used instead.

    state.json           -> {active, buffers: [{nr, name, ...}], revision, nonce, ...}
    buffers/<nr>.txt     -> live text of each shared buffer (unsaved edits too)
    req-%06d.json        <- {seq, nonce, op, args, echo}   (one in flight at a time)
    resp-%06d.json       -> {seq, echo, ok, revision?, error?, detail?}
    notifications.jsonl  -> human events: edits, requests, session, review
    requests.json        -> [{id, prompt, region?, cursor, open, ...}]

Ops (text is the address; the agent never sends a position):
    push    {expect, text, buf?, request?}  replace text that must match once
    type    {text, buf?}                    keep typing where a write ended
    scratch {text, style}                   answer panel (empty text closes)

A request carries the CURRENT nonce (read here for the agent) and a random
`echo` id that the response must copy, so a response can only ever be matched
to the request that caused it.
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import secrets
import tempfile
import time
from pathlib import Path
from typing import Any

log = logging.getLogger("atm")

STATE = "state.json"
NOTIFICATIONS = "notifications.jsonl"
REQUESTS = "requests.json"
APP_DIRNAME = "type-with-me"


class AtmError(Exception):
    """A rejected or failed write; the agent sees this as a failed tool call."""

    exit_code = 1


class NoSessionError(AtmError):
    """No active collaboration session (nvim side not running/stopped)."""

    exit_code = 3


class SubmitTimeoutError(AtmError):
    """nvim did not answer in time (stopped, or review mode is waiting)."""

    exit_code = 2


def state_root() -> Path:
    """Return the runtime root for live sessions: the temp dir + type-with-me.

    Sessions are runtime state, not durable app state, so they live in the
    temp dir (tempfile.gettempdir(), $TMPDIR or /tmp). $ATM_DIR overrides the
    whole session dir.
    """
    return Path(tempfile.gettempdir()) / APP_DIRNAME


def project_root(start: Path) -> Path:
    """Return the git work tree containing `start` (.git file or dir), or `start`.

    `start` is resolved first: the key must not depend on how the directory
    was spelled (relative path, symlinks).
    """
    start = Path(start).resolve()
    for cand in (start, *start.parents):
        if (cand / ".git").exists():
            return cand
    return start


def session_key(root: Path) -> str:
    """Readable + unique name of a project's session dir."""
    name = re.sub(r"[^A-Za-z0-9._-]", "_", root.name) or "root"
    digest = hashlib.sha256(str(root).encode("utf-8")).hexdigest()[:8]
    return f"{name}-{digest}"


def session_dir_for(cwd: Path) -> Path:
    """Where a session started in `cwd` keeps its protocol files."""
    return state_root() / session_key(project_root(cwd))


def list_sessions(root: Path | None = None) -> list[tuple[Path, dict[str, Any]]]:
    """Return every session under the runtime root as [(dir, state), ...].

    Sessions are listed in name order; unreadable state files are skipped.
    """
    root = root or state_root()
    out: list[tuple[Path, dict[str, Any]]] = []
    if not root.is_dir():
        return out
    for d in sorted(root.iterdir()):
        path = d / STATE
        if not d.is_dir() or not path.is_file():
            continue
        try:
            state = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        out.append((d, state))
    return out


def find_dir(explicit: str | os.PathLike[str] | None = None) -> Path:
    """Locate the session dir: explicit path, $ATM_DIR, this project, or the single active one."""
    if explicit is not None:
        d = Path(explicit)
        if not (d / STATE).is_file():
            raise NoSessionError(f"no session state in {d}")
        return d
    env = os.environ.get("ATM_DIR")
    if env:
        return find_dir(env)
    d = session_dir_for(Path.cwd())
    if (d / STATE).is_file():
        return d
    active = [(p, s) for p, s in list_sessions() if s.get("active")]
    if len(active) == 1:
        return active[0][0]
    if len(active) > 1:
        listing = ", ".join(str(p) for p, _ in active)
        raise NoSessionError(f"several sessions are active ({listing}); pass --dir to choose one")
    raise NoSessionError(
        "no active session — start one with :AgentTypeStart in the nvim window "
        "(or pass --dir / set $ATM_DIR)"
    )


def load_state(d: Path) -> dict[str, Any]:
    """Read state.json; raise when the session is missing or not active."""
    path = d / STATE
    try:
        raw = path.read_text(encoding="utf-8")
    except FileNotFoundError as exc:
        raise NoSessionError(f"no session state at {path}") from exc
    except OSError as exc:
        raise AtmError(f"cannot read {path}: {exc}") from exc
    try:
        state = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise AtmError(f"corrupt state file {path}: {exc}") from exc
    if not state.get("active"):
        reason = state.get("reason", "stopped")
        raise NoSessionError(f"session is not active (reason: {reason})")
    return state


def buffers_of(state: dict[str, Any]) -> list[dict[str, Any]]:
    """Return the shared buffers as published in state.json."""
    return list(state.get("buffers") or [])


def resolve_buffer(state: dict[str, Any], name: str | int) -> int:
    """Return the buffer number a name refers to (nr, file name, or path suffix)."""
    want = str(name)
    buffers = buffers_of(state)
    exact = [b for b in buffers if want in (str(b.get("nr")), b.get("bufname"), b.get("name"))]
    if not exact:
        exact = [b for b in buffers if (b.get("name") or "").endswith("/" + want)]
    if len(exact) == 1:
        return int(exact[0]["nr"])
    if not exact:
        raise AtmError(f"no shared buffer is called {want!r}; see atm buffers")
    listing = ", ".join(f"[{b.get('nr')}] {b.get('name')}" for b in exact)
    raise AtmError(f"{want!r} matches several buffers: {listing}")


def read_buffer(d: Path, nr: int) -> str:
    """Return the LIVE text of one shared buffer (unsaved human edits included)."""
    path = d / "buffers" / f"{nr}.txt"
    try:
        return path.read_text(encoding="utf-8")
    except FileNotFoundError as exc:
        raise NoSessionError(f"no snapshot of buffer {nr} — was it closed?") from exc


def _atomic_write(path: Path, text: str) -> None:
    """Atomically replace path's content (write to tmp, rename into place)."""
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    tmp.replace(path)


def raise_on_reject(resp: dict[str, Any]) -> dict[str, Any]:
    """Turn an `ok: false` response into a failed tool call (exception)."""
    if resp.get("ok"):
        return resp
    err = resp.get("error", "unknown_error")
    detail = resp.get("detail")
    msg = f"edit rejected: {err}" + (f" — {detail}" if detail else "")
    raise AtmError(msg)


def submit(
    d: Path,
    op: str,
    args: dict[str, Any] | None = None,
    *,
    expect: dict[str, Any] | None = None,
    timeout: float = 15.0,
) -> dict[str, Any]:
    """Submit one op and wait for nvim's response.

    `expect` is what the caller believes the current state to be:
    {"nonce": ...} and/or {"seq": ...}. An explicit nonce is checked
    immediately, so an interrupted agent fails fast instead of writing a
    doomed request. Without `expect`, the current state is read fresh.
    """
    state = load_state(d)
    if expect is None:
        expect = {}
    nonce = expect.get("nonce")
    if nonce is None:
        nonce = state["nonce"]
    elif nonce != state["nonce"]:
        raise AtmError(
            "edit rejected: stale_nonce — the buffer changed since this nonce "
            "was read; re-read state before submitting again"
        )
    seq = expect.get("seq")
    if seq is None:
        seq = int(state["last_seq"]) + 1
    echo = secrets.token_hex(8)
    req = {"seq": seq, "nonce": nonce, "op": op, "args": args or {}, "echo": echo}
    _atomic_write(d / f"req-{seq:06d}.json", json.dumps(req))
    resp = _wait_response(d, seq, echo, timeout)
    # consume our receipt so a later replay of this seq cannot confuse anyone
    (d / f"resp-{seq:06d}.json").unlink(missing_ok=True)
    return resp


def _wait_response(d: Path, seq: int, echo: str, timeout: float) -> dict[str, Any]:
    resp_path = d / f"resp-{seq:06d}.json"
    deadline = time.monotonic() + timeout
    while True:
        if resp_path.is_file():
            resp = json.loads(resp_path.read_text(encoding="utf-8"))
            if resp.get("seq") == seq and resp.get("echo") == echo:
                return resp
        if time.monotonic() >= deadline:
            raise SubmitTimeoutError(
                f"no response for seq {seq} within {timeout}s "
                "(is nvim running? is review mode waiting for the human?)"
            )
        time.sleep(0.02)


def push(
    d: Path,
    expect: str,
    text: str,
    *,
    where: dict[str, Any] | None = None,
    timeout: float = 15.0,
) -> dict[str, Any]:
    """Replace `expect` (must be in the buffer exactly once) with `text`.

    `where` narrows the search: {"buf": nr} picks the buffer and
    {"request": id} requires the match to lie inside that request's text.
    """
    if not expect:
        raise AtmError("edit rejected: bad_arg_expect — quote the text to replace with --expect")
    return raise_on_reject(
        submit(d, "push", {"expect": expect, "text": text, **(where or {})}, timeout=timeout)
    )


def type_text(
    d: Path, text: str, *, buf: int | None = None, timeout: float = 15.0
) -> dict[str, Any]:
    """Keep typing word-sized `text` where the last write ended."""
    if not text:
        raise AtmError("edit rejected: bad_arg_text (empty)")
    args: dict[str, Any] = {"text": text}
    if buf is not None:
        args["buf"] = buf
    return raise_on_reject(submit(d, "type", args, timeout=timeout))


def scratch(
    d: Path, text: str, *, style: str | None = None, timeout: float = 15.0
) -> dict[str, Any]:
    """Show `text` in the answer panel (empty text closes it)."""
    args: dict[str, Any] = {"text": text}
    if style is not None:
        args["style"] = style
    return raise_on_reject(submit(d, "scratch", args, timeout=timeout))


def requests(d: Path, *, include_closed: bool = False) -> list[dict[str, Any]]:
    """Return the human's requests, oldest first (open ones only by default)."""
    path = d / REQUESTS
    if not path.is_file():
        return []
    out = json.loads(path.read_text(encoding="utf-8"))
    return [r for r in out if include_closed or r.get("open")]


def notifications(d: Path, after: int = 0) -> list[dict[str, Any]]:
    """All notifications with n > after, in order."""
    out: list[dict[str, Any]] = []
    path = d / NOTIFICATIONS
    if not path.is_file():
        return out
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if int(obj.get("n", 0)) > after:
            out.append(obj)
    return out


def notification_count(d: Path) -> int:
    """Highest notification index so far (0 when none)."""
    got = notifications(d)
    return got[-1]["n"] if got else 0


def wait(d: Path, after: int, timeout: float | None = None) -> dict[str, Any]:
    """Block until a notification with n > after appears and return it.

    Every human event counts: an edit, a request, an answered review prompt,
    the session stopping. Without `timeout` this waits indefinitely.
    """
    deadline = time.monotonic() + timeout if timeout else None
    while True:
        got = notifications(d, after)
        if got:
            return got[0]
        if deadline is not None and time.monotonic() >= deadline:
            raise SubmitTimeoutError(f"no notification after n={after} within {timeout}s")
        time.sleep(0.05)
