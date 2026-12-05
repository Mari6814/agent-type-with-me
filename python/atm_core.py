"""Core logic for the agent-side CLI of agent-type-with-me.

Everything is file based: the nvim plugin publishes the live buffer state in
.agent-type/ and consumes edit requests from the same directory, so this
module works from any process (host shell, docker-adjacent shell, MCP server)
with stdlib only.

Protocol summary (see README.md for the full contract):

    state.json      -> {active, revision, nonce, last_seq, mode, caret, ...}
    req-%06d.json   <- {seq, nonce, op, args, echo}   (one in flight at a time)
    resp-%06d.json  -> {seq, echo, ok, revision?, nonce?, caret?, error?}

A request must carry the CURRENT nonce, which only reading state.json
provides. Any buffer change (agent op or human edit) rotates the nonce, so
interrupted/stale submissions fail with `stale_nonce`. Each request also
carries a random `echo` id: a response only counts for the request whose echo
it matches, so replayed seqs or leftover response files can never be mistaken
for a fresh result.
"""

from __future__ import annotations

import hashlib
import json
import os
import secrets
import tempfile
import time
from pathlib import Path
from typing import Any

STATE = "state.json"
BUFFER = "buffer.txt"
NOTIFICATIONS = "notifications.jsonl"
APP_DIRNAME = "agent-type-with-me"


class AtmError(Exception):
    """A rejected or failed edit; the agent sees this as a failed tool call."""

    exit_code = 1


class NoSessionError(AtmError):
    """No active collaboration session (nvim side not running/stopped)."""

    exit_code = 3


class SubmitTimeoutError(AtmError):
    """nvim did not answer in time (stopped, or review mode is waiting)."""

    exit_code = 2


def state_root() -> Path:
    """Ephemeral runtime root for live sessions.

    Session dirs are runtime state, not durable app state: they live in
    $XDG_RUNTIME_DIR (per-login, wiped at logout on linux), else the OS temp
    dir (per-user on macOS, honoring $TMPDIR), under a private 0700 app dir.
    $ATM_DIR overrides.
    """
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    if runtime:
        return Path(runtime)
    return Path(tempfile.gettempdir())


def session_dir_for(project_root: Path) -> Path:
    """Where a session started in project_root keeps its protocol files.

    Mirrors lua/agent_type/session.lua default_dir() exactly:
        <state_root>/agent-type-with-me/<sha256(project_root)[:12]>
    """
    digest = hashlib.sha256(str(project_root).encode("utf-8")).hexdigest()[:12]
    return state_root() / APP_DIRNAME / digest


def find_dir(explicit: str | os.PathLike[str] | None = None) -> Path:
    """Locate the session dir: explicit path, $ATM_DIR, or walk up from cwd.

    The nvim side registers the session under the key of ITS working
    directory; the agent usually runs from the same directory (or a
    subdirectory of it), so walking up finds it.
    """
    if explicit is not None:
        d = Path(explicit)
        if not (d / STATE).is_file():
            raise NoSessionError(f"no session state in {d}")
        return d
    env = os.environ.get("ATM_DIR")
    if env:
        return find_dir(env)
    cur = Path.cwd()
    for cand in (cur, *cur.parents):
        d = session_dir_for(cand)
        if (d / STATE).is_file():
            return d
    raise NoSessionError(
        "no active session near the working directory — start one with "
        ":AgentTypeStart in the nvim window (or pass --dir / set $ATM_DIR)"
    )


def list_sessions(root: Path | None = None) -> list[tuple[Path, dict[str, Any]]]:
    """All sessions under the state root: [(dir, state), ...] in key order."""
    root = root or (state_root() / APP_DIRNAME)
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


def read_buffer(d: Path) -> str:
    """Return the LIVE buffer content (unsaved human edits included)."""
    try:
        return (d / BUFFER).read_text(encoding="utf-8")
    except FileNotFoundError as exc:
        raise NoSessionError("no buffer snapshot yet — is the session running?") from exc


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
    """Submit one edit op and wait for nvim's response.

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
            "was read; re-read state (atm status) before submitting again"
        )
    seq = expect.get("seq")
    if seq is None:
        seq = int(state["last_seq"]) + 1
    echo = secrets.token_hex(8)
    req = {"seq": seq, "nonce": nonce, "op": op, "args": args or {}, "echo": echo}
    req_path = d / f"req-{seq:06d}.json"
    _atomic_write(req_path, json.dumps(req))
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


def type_text(d: Path, text: str, *, timeout: float = 15.0) -> dict[str, Any]:
    """Type TEXT at the agent caret: one word-sized op, nonce-checked."""
    if not text:
        raise AtmError("edit rejected: bad_arg_text (empty)")
    return raise_on_reject(submit(d, "insert", {"text": text}, timeout=timeout))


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


def watch(d: Path, after: int, timeout: float = 30.0) -> dict[str, Any]:
    """Block until a notification with n > after appears (human typed, ...)."""
    deadline = time.monotonic() + timeout if timeout > 0 else None
    while True:
        got = notifications(d, after)
        if got:
            return got[0]
        if deadline is None:
            raise SubmitTimeoutError(f"no notification after n={after} right now")
        if time.monotonic() >= deadline:
            raise SubmitTimeoutError(f"no notification after n={after} within {timeout}s")
        time.sleep(0.05)


def wait_revision(d: Path, revision: int, timeout: float = 30.0) -> dict[str, Any]:
    """Wait until the live revision reaches at least `revision`."""
    deadline = time.monotonic() + timeout
    while True:
        try:
            state = load_state(d)
        except NoSessionError:
            state = None
        if state and int(state.get("revision", 0)) >= revision:
            return state
        if time.monotonic() >= deadline:
            raise SubmitTimeoutError(f"revision {revision} not reached within {timeout}s")
        time.sleep(0.05)
