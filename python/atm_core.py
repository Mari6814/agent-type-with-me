"""Core logic for the agent-side CLI of agent-type-with-me.

Everything is file based: the nvim plugin publishes the live buffers in a
session dir and consumes write requests from the same directory, so this
module works from any process with stdlib only.

Session dir (lua/agent_type/util.lua computes the identical path):
    ${ATM_DIR:-${TMPDIR:-/tmp}/type-with-me/<basename>-<sha256(root)[:8]>}
where root is the git work tree containing the directory, or the directory
itself outside a repository. When no session exists there, the single active
session anywhere under type-with-me/ is used instead.

    state.json           -> {active, buffers: [{nr, name, ...}], revision, writing, ...}
    buffers/<nr>.txt     -> live text of each shared buffer (unsaved edits too)
    req-<id>.json        <- {op, args}   (answered in arrival order: ids sort by time)
    resp-<id>.json       -> {ok, revision?, error?, detail?}
    notifications.jsonl  -> human events: edits, asks, session
    changes.json         -> [{id, buffer, first, last, text, prompt?, unread, version}]

Ops (text is the address; the agent never sends a position):
    claim   {expect, buf?, change?, insert_after?}  anchor the region the
                                      agent may write into (interruption border)
    push    {claim, expect, text, note?}  write inside one claimed region
    release {claim}                   give a claim back, unwritten
    consume {id}                      take an ask in: delete that change,
                                      never edit its text
    note    {note}                    a comment for the human, nothing typed
    read    {changes: [{id, version}]}    the agent read these (their dots go)

The quoted text is the only check a write needs: if the human changed it
since the agent read it, the quote no longer matches (stale_text). Reads wait
until the agent's own typing is done, so they always see the finished text.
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
from datetime import datetime, timezone
from pathlib import Path
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from collections.abc import Callable

log = logging.getLogger("atm")

STATE = "state.json"
NOTIFICATIONS = "notifications.jsonl"
CHANGES = "changes.json"
APP_DIRNAME = "type-with-me"
SERVER_NAME = "agent-type"
NOTE_BYTES = 80


class AtmError(Exception):
    """A rejected or failed write; the agent sees this as a failed tool call."""

    exit_code = 1


class NoSessionError(AtmError):
    """No active collaboration session (nvim side not running/stopped)."""

    exit_code = 3


class SubmitTimeoutError(AtmError):
    """nvim did not answer in time (stopped or busy)."""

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
        except (OSError, json.JSONDecodeError, UnicodeDecodeError):
            continue
        out.append((d, state))
    return out


def stale_heartbeat(state: dict[str, Any], max_age_s: float = 30.0) -> bool:
    """Return True when the state's heartbeat is too old (or untrustworthy).

    `updated_at` is republished about once a second by a live nvim. A stamp
    that is present but unparseable, or implausibly in the future, cannot be
    trusted either — fail closed on those, open only when absent (state
    files written before heartbeats existed).
    """
    raw = state.get("updated_at")
    if raw is None or raw == "":
        return False
    if not isinstance(raw, str):
        return True
    stamp = None
    for fmt in ("%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%dT%H:%M:%S.%fZ"):
        try:
            stamp = datetime.strptime(raw, fmt).replace(tzinfo=timezone.utc)
            break
        except ValueError:
            continue
    if stamp is None:
        try:
            stamp = datetime.fromisoformat(raw.replace("Z", "+00:00"))
        except ValueError:
            return True
    age = (datetime.now(timezone.utc) - stamp).total_seconds()
    return age > max_age_s or age < -max_age_s


def find_dir(explicit: str | os.PathLike[str] | None = None) -> Path:
    """Locate the session dir: explicit path, $ATM_DIR, this project, or the single active one."""
    if explicit is not None:
        d = Path(explicit).resolve()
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
        "no active session — start one with :AgentType in the nvim window "
        "(or pass --dir / set $ATM_DIR)"
    )


def load_state(d: Path) -> dict[str, Any]:
    """Read state.json; raise when the session is missing or not active."""
    path = d / STATE
    try:
        raw = path.read_text(encoding="utf-8")
    except FileNotFoundError as exc:
        raise NoSessionError(f"no session state at {path}") from exc
    except UnicodeDecodeError as exc:
        raise AtmError(f"corrupt state file {path}: {exc}") from exc
    except OSError as exc:
        raise AtmError(f"cannot read {path}: {exc}") from exc
    try:
        state = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise AtmError(f"corrupt state file {path}: {exc}") from exc
    if not isinstance(state, dict):
        raise AtmError(f"corrupt state file {path}: not a JSON object")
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
    if want.isdigit():
        by_nr = [b for b in buffers if str(b.get("nr")) == want]
        if len(by_nr) == 1:
            return int(by_nr[0]["nr"])
    exact = [b for b in buffers if want in (str(b.get("nr")), b.get("bufname"), b.get("name"))]
    if not exact:
        suffix = want if want.startswith("/") else "/" + want
        exact = [b for b in buffers if (b.get("name") or "").endswith(suffix)]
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
    if resp.get("reverted"):
        msg += " (reverted)"
    raise AtmError(msg)


def _effective_timeout(state: dict[str, Any], op: str, timeout: float) -> float:
    """Return the submit timeout, extended past the published typing cap for pushes."""
    if op != "push":
        return timeout
    cap = state.get("typing_cap_ms")
    if isinstance(cap, (int, float)):
        return max(timeout, cap / 1000 + 5)
    return timeout


def _read_resp(resp_path: Path) -> tuple[dict[str, Any] | None, bool]:
    """Return (response, was_undecodable) for a response file, if readable yet."""
    if not resp_path.is_file():
        return None, False
    try:
        resp = json.loads(resp_path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError):
        return None, True  # still being written (or corrupt: caller tracks it)
    return (resp, False) if isinstance(resp, dict) else (None, True)


def _raise_if_stale(state: dict[str, Any], *, mid_request: bool) -> None:
    """Raise NoSessionError when the session heartbeat has gone stale."""
    if not stale_heartbeat(state):
        return
    where = (
        "mid-request; the request may still land — check with atm cat"
        if mid_request
        else "nvim may have crashed or be blocked on a prompt"
    )
    raise NoSessionError(f"session is not responding (stale heartbeat — {where})")


def submit(
    d: Path,
    op: str,
    args: dict[str, Any] | None = None,
    *,
    timeout: float | None = None,
) -> dict[str, Any]:
    """Hand one op to nvim and wait for its answer.

    nvim answers requests in the order they arrived, one at a time, and
    holds the rest while a write is being typed.
    """
    state = load_state(d)  # fails fast when no session is running
    _raise_if_stale(state, mid_request=False)
    if timeout is None:
        timeout = _effective_timeout(state, op, 15.0)
    rid = f"{time.time_ns():020d}-{secrets.token_hex(4)}"
    # the session token fences a restarted session's ids from a stale agent
    req = {"op": op, "args": args or {}}
    if state.get("session") is not None:
        req["session"] = state["session"]
    _atomic_write(d / f"req-{rid}.json", json.dumps(req))
    resp_path = d / f"resp-{rid}.json"
    req_path = d / f"req-{rid}.json"
    deadline = time.monotonic() + timeout
    saw_bad_resp = False
    last_check = time.monotonic()
    while time.monotonic() < deadline:
        if time.monotonic() - last_check >= 1.0:
            # death mid-submit should fail fast, not burn the whole timeout;
            # a still-queued request is taken back so it cannot land late
            last_check = time.monotonic()
            if stale_heartbeat(load_state(d)):
                if req_path.is_file():
                    req_path.unlink(missing_ok=True)
                    raise NoSessionError(
                        "session stopped responding mid-request (stale heartbeat); "
                        "the request was taken back and will not be applied"
                    )
                raise NoSessionError(
                    "session stopped responding mid-request (stale heartbeat); "
                    "the request may still land — check with atm cat"
                )
        resp, bad = _read_resp(resp_path)
        saw_bad_resp = saw_bad_resp or bad
        if resp is not None:
            resp_path.unlink(missing_ok=True)
            return resp
        time.sleep(0.02)
    if req_path.is_file():
        req_path.unlink(missing_ok=True)  # never applied late
        raise SubmitTimeoutError(
            f"nvim did not answer {op} within {timeout}s (is nvim running and "
            "responsive? check for a Press-ENTER prompt in its window — queued "
            "requests are answered once it is dismissed; this one was taken back)"
        )
    if saw_bad_resp:
        raise AtmError(f"corrupt response for {op}: {resp_path} is not valid JSON")
    raise SubmitTimeoutError(
        f"nvim did not answer {op} within {timeout}s, but it had already "
        "started the request: the write may still land — check with atm cat "
        "before retrying (a Press-ENTER prompt in nvim also delays the answer)"
    )


def wait_idle(d: Path, timeout: float = 60.0) -> None:
    """Wait until the agent is not typing, so a read sees the finished text."""
    cap = load_state(d).get("typing_cap_ms")
    if isinstance(cap, (int, float)):
        timeout = max(timeout, cap / 1000 + 5)
    deadline = time.monotonic() + timeout
    while True:
        state = load_state(d)
        if stale_heartbeat(state):
            raise NoSessionError(
                "session is not responding (stale heartbeat — nvim may have "
                "crashed or be blocked on a prompt)"
            )
        if not state.get("writing"):
            return
        if time.monotonic() >= deadline:
            raise SubmitTimeoutError(f"still typing after {timeout}s")
        time.sleep(0.05)


def push(
    d: Path,
    expect: str,
    text: str,
    *,
    extra: dict[str, Any] | None = None,
    timeout: float | None = None,
) -> dict[str, Any]:
    """Replace `expect` with `text`, inside one claimed region.

    The agent may only write inside a region it claimed first: `extra` must
    carry {"claim": id} (plus optional {"note": str} shown to the human).
    `expect` must occur exactly once inside the claim — or be empty for an
    insertion claim (zero width, anchored after quoted text), where the
    text is typed at the claim point.
    """
    opts = dict(extra or {})
    claim = opts.get("claim")
    if claim is None:
        raise AtmError(
            "edit rejected: bad_arg_claim — claim a region first "
            "(atm claim --expect ...), then push --claim <id>"
        )
    opts["claim"] = int(claim)
    _check_note_text(opts.get("note"))
    # omit expect when not given: the plugin then uses the claimed text
    # (a JSON null would arrive as vim.NIL, not nil, and be rejected)
    args = {"text": text, **opts}
    if expect is not None:
        args["expect"] = expect
    return raise_on_reject(submit(d, "push", args, timeout=timeout))


def claim(
    d: Path,
    expect: str,
    *,
    extra: dict[str, Any] | None = None,
    timeout: float | None = None,
) -> dict[str, Any]:
    """Claim the region the agent may write into, quoting current text.

    `expect` must occur exactly once in the buffer (or once inside one
    change's lines, via extra {"change": id}; extra may also carry
    {"buf": nr} and {"insert_after": true}). By default the claim covers
    that text (a replacement region); with insert_after it is a zero-width
    point just after it, for typing an answer below a line. Claiming
    changes no buffer text. The response carries the claim id for `push`.
    An empty `expect` is allowed only with insert_after on an empty buffer
    (its single insert point); the plugin enforces that case.
    """
    if not expect and not (extra or {}).get("insert_after"):
        raise AtmError(
            "edit rejected: bad_arg_expect — quote the text to claim with --expect "
            '(on an empty buffer, claim --expect "" --insert-after instead)'
        )
    args = {"expect": expect, **(extra or {})}
    if "change" in args:
        args["change"] = int(args["change"])
    return raise_on_reject(submit(d, "claim", args, timeout=timeout))


def release(d: Path, claim_id: int, *, timeout: float | None = None) -> dict[str, Any]:
    """Give a claim back without writing into it."""
    return raise_on_reject(submit(d, "release", {"claim": int(claim_id)}, timeout=timeout))


def consume(
    d: Path, change_id: int, *, expect: str | None = None, timeout: float | None = None
) -> dict[str, Any]:
    """Take an input in and open the turn in which to act on it.

    The whole change is consumed, or only the part quoted with `expect`
    (which must appear exactly once in the change text); the rest stays on
    offer. A consumed part is never offered again. Inside the turn the
    agent may claim several areas or send one note.
    """
    args: dict[str, Any] = {"id": int(change_id)}
    if expect is not None:
        args["expect"] = expect
    return raise_on_reject(submit(d, "consume", args, timeout=timeout))


def end_turn(d: Path, *, timeout: float | None = None) -> dict[str, Any]:
    """Close the step's turn; refused while the consumed input is unhandled."""
    return raise_on_reject(submit(d, "turn", {}, timeout=timeout))


def _check_note_text(note: object) -> None:
    """Reject notes that are not one line of at most NOTE_BYTES bytes."""
    if note is None:
        return
    if not isinstance(note, str) or "\n" in note or "\r" in note:
        raise AtmError(
            "edit rejected: bad_arg_note — one line only: keep the note to a single line"
        )
    if len(note.encode("utf-8")) > NOTE_BYTES:
        raise AtmError(f"edit rejected: too_large — at most {NOTE_BYTES} bytes per note")


def note(d: Path, text: str, *, timeout: float | None = None) -> dict[str, Any]:
    """Show the human a comment (at most 80 bytes) without touching the text."""
    if not text:
        raise AtmError("edit rejected: bad_arg_note — pass the comment")
    _check_note_text(text)
    return raise_on_reject(submit(d, "note", {"note": text}, timeout=timeout))


def changes(d: Path, *, include_read: bool = False) -> list[dict[str, Any]]:
    """Return the human's changes, oldest first (the unread ones by default)."""
    path = d / CHANGES
    if not path.is_file():
        return []
    try:
        out = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, UnicodeDecodeError) as exc:
        raise AtmError(
            f"corrupt changes file {path}: {exc} "
            "(the plugin rewrites it on the next human edit — retry then; "
            "atm cat still works)"
        ) from exc
    if not isinstance(out, list):
        raise AtmError(
            f"corrupt changes file {path}: expected a list, got {type(out).__name__} "
            "(the plugin rewrites it on the next human edit — retry then; "
            "atm cat still works)"
        )
    return [c for c in out if isinstance(c, dict) and (include_read or c.get("unread"))]


def mark_read(d: Path, found: list[dict[str, Any]], *, timeout: float | None = None) -> None:
    """Tell nvim the agent read these changes, so their dots go.

    Best effort: the agent has the text either way, so a session that does
    not answer in time costs nothing but the dots.
    """
    unread = [{"id": c["id"], "version": c.get("version")} for c in found if c.get("unread")]
    if not unread:
        return
    try:
        submit(d, "read", {"changes": unread}, timeout=timeout)
    except (AtmError, OSError) as exc:
        log.debug("could not mark changes read: %s", exc)


def _event_n(obj: object) -> int | None:
    """Return the notification index of a parsed line, or None when it has none."""
    if not isinstance(obj, dict):
        return None
    raw = obj.get("n", 0)
    return raw if type(raw) is int else None


def notifications(d: Path, after: int = 0) -> list[dict[str, Any]]:
    """All notifications with n > after, in order."""
    out: list[dict[str, Any]] = []
    path = d / NOTIFICATIONS
    if not path.is_file():
        return out
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return out
    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        n = _event_n(obj)
        if n is not None and n > after:
            out.append(obj)
    return out


def notification_count(d: Path) -> int:
    """Highest notification index so far (0 when none)."""
    got = notifications(d)
    if not got:
        return 0
    n = _event_n(got[-1])
    return n if n is not None else 0


def _session_at(d: Path) -> tuple[str, object]:
    """Return (status, session id): live, ended, stale, or unknown (corrupt blip)."""
    try:
        state = load_state(d)
    except NoSessionError:
        return "ended", None
    except AtmError:
        return "unknown", None  # corrupt blip: caller keeps its last known id
    if stale_heartbeat(state):
        return "stale", None
    return "live", state.get("session")


def _poll_feed(path: Path, offset: int, after: int) -> tuple[dict[str, Any] | None, int]:
    """Read complete new feed lines; return (first event past `after`, new offset)."""
    try:
        with path.open("rb") as fh:
            fh.seek(0, os.SEEK_END)
            if fh.tell() < offset:
                offset = 0  # feed was truncated/restarted under us
            fh.seek(offset)
            chunk = fh.read()
    except OSError:
        return None, offset
    last_nl = chunk.rfind(b"\n")
    if last_nl < 0:
        return None, offset
    complete = chunk[: last_nl + 1]
    offset += last_nl + 1
    for line in complete.decode("utf-8", errors="replace").splitlines():
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        n = _event_n(obj)
        if n is not None and n > after:
            return obj, offset
    return None, offset


def wait(d: Path, after: int, timeout: float | None = None) -> dict[str, Any]:
    """Block until a notification with n > after appears and return it.

    Every human event counts: an edit, an ask, the session stopping.
    Without `timeout` this waits indefinitely — unless the session ends or
    is replaced underneath the wait, which returns a synthetic
    `session_stop` event instead of hanging forever. Reads only the new
    tail of the feed each poll (a long session's feed is not reparsed).
    """
    _, session_id = _session_at(d)
    if after > notification_count(d):
        # a cursor from beyond this feed's end belongs to an older session
        return {"kind": "session_stop", "reason": "session_changed", "n": 0}
    path = d / NOTIFICATIONS
    offset = 0
    deadline = time.monotonic() + timeout if timeout else None
    while True:
        status, current = _session_at(d)
        if status == "ended":
            return {"kind": "session_stop", "reason": "session_ended", "n": after}
        if status == "stale":
            return {"kind": "session_stop", "reason": "stale_heartbeat", "n": after}
        if session_id is None:
            session_id = current
        elif current is not None and current != session_id:
            return {"kind": "session_stop", "reason": "session_changed", "n": 0}
        event, offset = _poll_feed(path, offset, after)
        if event is not None:
            return event
        if deadline is not None and time.monotonic() >= deadline:
            raise SubmitTimeoutError(f"no notification after n={after} within {timeout}s")
        time.sleep(0.05)


def _read_json_object(path: Path) -> dict[str, Any]:
    """Read a JSON object from path; {} when the file does not exist yet."""
    if not path.is_file():
        return {}
    try:
        obj = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise AtmError(f"cannot read {path}: {exc} — edit it by hand instead") from exc
    if not isinstance(obj, dict):
        raise AtmError(f"{path} does not hold a JSON object; edit it by hand instead")
    return obj


def _write_json_object(path: Path, obj: dict[str, Any]) -> None:
    """Write a JSON object with stable formatting, atomically."""
    path.parent.mkdir(parents=True, exist_ok=True)
    _atomic_write(path, json.dumps(obj, indent=2) + "\n")


def install_mcp(root: Path, binary: Path, harness: str = "all") -> dict[str, Any]:
    """Write MCP configs for the chosen harnesses into the project `root`.

    `harness` is "claude", "opencode" or "all". Idempotent: existing files are
    merged, unrelated servers and settings are preserved, and the
    `agent-type` entry always points at this binary. Both harnesses start
    `atm mcp` from the project root, so session discovery scopes the agent
    to this project without --dir.

      .mcp.json                claude code, project scope (stdio server)
      .claude/settings.json    claude code, tool allowlist (no confirmations)
      .opencode/opencode.json  opencode, in its own file so hand-written
                               root configs (possibly jsonc) stay untouched
    """
    if harness not in ("claude", "opencode", "all"):
        raise AtmError(f"unknown harness {harness!r}: claude, opencode or all")
    root = Path(root)
    binary = Path(binary).resolve()
    if not binary.is_file():
        raise AtmError(f"agent CLI not found at {binary}")
    root.mkdir(parents=True, exist_ok=True)
    written: list[str] = []

    if harness in ("claude", "all"):
        mcp_json = _read_json_object(root / ".mcp.json")
        servers = mcp_json.get("mcpServers")
        if servers is None:
            servers = {}
            mcp_json["mcpServers"] = servers
        elif not isinstance(servers, dict):
            raise AtmError(f"{root / '.mcp.json'} has no mcpServers object; add the server by hand")
        servers[SERVER_NAME] = {"type": "stdio", "command": str(binary), "args": ["mcp"]}
        _write_json_object(root / ".mcp.json", mcp_json)
        written.append(".mcp.json")

        settings_path = root / ".claude" / "settings.json"
        settings = _read_json_object(settings_path)
        permissions = settings.setdefault("permissions", {})
        allow = permissions.setdefault("allow", [])
        if not isinstance(allow, list):
            raise AtmError(f"{settings_path} has no permissions.allow list; add rules by hand")
        rule = f"mcp__{SERVER_NAME}"
        if rule not in allow:
            allow.append(rule)
            _write_json_object(settings_path, settings)
            written.append(".claude/settings.json")

    if harness in ("opencode", "all"):
        oc_path = root / ".opencode" / "opencode.json"
        oc_json = _read_json_object(oc_path)
        oc_servers = oc_json.setdefault("mcp", {}).setdefault("servers", {})
        oc_servers[SERVER_NAME] = {
            "type": "local",
            "command": [str(binary), "mcp"],
            "protocol": "legacy",
        }
        _write_json_object(oc_path, oc_json)
        written.append(".opencode/opencode.json")

    return {"root": str(root), "harness": harness, "files": written, "command": str(binary)}


def _prune_empty(obj: dict[str, Any], *keys: str) -> None:
    """Drop the nested containers along `keys` that ended up empty."""
    if not keys:
        return
    child = obj.get(keys[0])
    if isinstance(child, dict):
        _prune_empty(child, *keys[1:])
    if child in ({}, []):
        del obj[keys[0]]


def _save_or_remove(path: Path, obj: dict[str, Any]) -> None:
    """Write `obj` back, or remove the file (and its now-empty dir) when empty."""
    if obj:
        _write_json_object(path, obj)
        return
    path.unlink()
    parent = path.parent
    if parent.name in (".claude", ".opencode") and not any(parent.iterdir()):
        parent.rmdir()


def _dig(obj: object, *keys: str) -> object:
    """Follow `keys` through nested dicts; None when any step is not a dict."""
    for key in keys:
        if not isinstance(obj, dict):
            return None
        obj = obj.get(key)
    return obj


def _drop_server(path: Path, *keys: str) -> bool:
    """Remove the agent-type server under `keys` in `path`; True when removed."""
    obj = _read_json_object(path)
    servers = _dig(obj, *keys)
    if not (isinstance(servers, dict) and SERVER_NAME in servers):
        return False
    del servers[SERVER_NAME]
    _prune_empty(obj, *keys)
    _save_or_remove(path, obj)
    return True


def _drop_rule(path: Path) -> bool:
    """Remove the agent-type allowlist rule from `path`; True when removed."""
    obj = _read_json_object(path)
    allow = _dig(obj, "permissions", "allow")
    rule = f"mcp__{SERVER_NAME}"
    if not (isinstance(allow, list) and rule in allow):
        return False
    allow[:] = [r for r in allow if r != rule]
    _prune_empty(obj, "permissions", "allow")
    _save_or_remove(path, obj)
    return True


def _attempt(step: Callable[[], bool], rel: str, changed: list[str], errors: list[str]) -> None:
    """Run one removal step, recording a change or the error instead of raising."""
    try:
        if step():
            changed.append(rel)
    except (AtmError, OSError) as exc:
        errors.append(f"{rel}: {exc}")


def uninstall_mcp(root: Path, harness: str = "all") -> dict[str, Any]:
    """Undo install_mcp: remove the `agent-type` entries from the project `root`.

    Only what install_mcp adds is removed — the server entry and the tool
    allowlist rule; unrelated servers and settings stay. A file left holding
    nothing (and a .claude/.opencode dir left empty) is deleted. Files that do
    not exist or hold no entry are skipped, so this is idempotent. A file that
    cannot be read does not stop the others from being cleaned; the error is
    raised once every file was tried.
    """
    if harness not in ("claude", "opencode", "all"):
        raise AtmError(f"unknown harness {harness!r}: claude, opencode or all")
    root = Path(root)
    changed: list[str] = []
    errors: list[str] = []

    if harness in ("claude", "all"):
        _attempt(
            lambda: _drop_server(root / ".mcp.json", "mcpServers"), ".mcp.json", changed, errors
        )
        _attempt(
            lambda: _drop_rule(root / ".claude" / "settings.json"),
            ".claude/settings.json",
            changed,
            errors,
        )
    if harness in ("opencode", "all"):
        _attempt(
            lambda: _drop_server(root / ".opencode" / "opencode.json", "mcp", "servers"),
            ".opencode/opencode.json",
            changed,
            errors,
        )

    if errors:
        raise AtmError("could not remove the agent-type entry from " + "; ".join(errors))
    return {"root": str(root), "harness": harness, "files": changed}
