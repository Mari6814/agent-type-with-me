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
    notifications.jsonl  -> human events: edits, requests, session
    requests.json        -> [{id, prompt, region?, cursor, open, ...}]
    changes.json         -> [{id, buffer, first, last, text, open, ...}] human edits

Ops (text is the address; the agent never sends a position):
    push    {expect, text, buf?, request?, note?}  replace text that must match once
    type    {text, buf?, note?}                    keep typing where a write ended
    handled {id | all, note?}                      mark a human change processed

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
from typing import TYPE_CHECKING, Any, Literal

if TYPE_CHECKING:
    from collections.abc import Callable

log = logging.getLogger("atm")

STATE = "state.json"
NOTIFICATIONS = "notifications.jsonl"
REQUESTS = "requests.json"
CHANGES = "changes.json"
APP_DIRNAME = "type-with-me"
SERVER_NAME = "agent-type"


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
    extra: dict[str, Any] | None = None,
    timeout: float = 15.0,
) -> dict[str, Any]:
    """Replace `expect` (must be in the buffer exactly once) with `text`.

    `extra` narrows the call: {"buf": nr} picks the buffer, {"request": id}
    requires the match to lie inside that request's text, and {"note": str}
    is a short comment nvim flashes to the human while the write runs.
    """
    if not expect:
        raise AtmError("edit rejected: bad_arg_expect — quote the text to replace with --expect")
    return raise_on_reject(
        submit(d, "push", {"expect": expect, "text": text, **(extra or {})}, timeout=timeout)
    )


def type_text(
    d: Path,
    text: str,
    *,
    buf: int | None = None,
    note: str | None = None,
    timeout: float = 15.0,
) -> dict[str, Any]:
    """Keep typing word-sized `text` where the last write ended."""
    if not text:
        raise AtmError("edit rejected: bad_arg_text (empty)")
    args: dict[str, Any] = {"text": text}
    if buf is not None:
        args["buf"] = buf
    if note is not None:
        args["note"] = note
    return raise_on_reject(submit(d, "type", args, timeout=timeout))


def handled(
    d: Path,
    *,
    change: int | Literal["all"] | None = None,
    request: int | None = None,
    note: str | None = None,
    timeout: float = 15.0,
) -> dict[str, Any]:
    """Mark one human change or request (by id), or everything open ("all"), as processed.

    `note` is a short comment shown to the human — on its own, a whole answer.
    """
    args: dict[str, Any] = {}
    if change == "all":
        args["all"] = True
    elif change is not None:
        args["id"] = int(change)
    if request is not None:
        args["request"] = int(request)
    if note is not None:
        args["note"] = note
    return raise_on_reject(submit(d, "handled", args, timeout=timeout))


def changes(d: Path, *, include_closed: bool = False) -> list[dict[str, Any]]:
    """Return the human's buffer changes, oldest first (open ones by default)."""
    path = d / CHANGES
    if not path.is_file():
        return []
    out = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(out, list):
        return []
    return [c for c in out if include_closed or c.get("open")]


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

    Every human event counts: an edit, a request,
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
