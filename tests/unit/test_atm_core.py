"""Unit tests for python/atm_core.py, python/atm_mcp.py and bin/atm.

Everything runs in-process against a FAKE nvim side (a thread that consumes
request files and writes responses), so no nvim/docker is needed here.
The docker-based end-to-end scenarios live in tests/integration/.
"""

from __future__ import annotations

import hashlib
import importlib.machinery
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from typing import TYPE_CHECKING, Any
from unittest import mock

if TYPE_CHECKING:
    from collections.abc import Callable

REPO = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(REPO / "python"))

import atm_core as core
import atm_mcp as mcp

# bin/atm has no .py suffix (it is an executable script), so load it by path
_loader = importlib.machinery.SourceFileLoader("atm_cli", str(REPO / "bin" / "atm"))
_spec = importlib.util.spec_from_loader("atm_cli", _loader)
atm_cli = importlib.util.module_from_spec(_spec)
_loader.exec_module(atm_cli)


def write_json(path: Path, obj: object) -> None:
    """Write a protocol file the way the plugin does (tmp + rename)."""
    core._atomic_write(path, json.dumps(obj) + "\n")


class FakePlugin:
    """A deterministic stand-in for the nvim plugin side of the protocol."""

    def __init__(self, d: Path, *, reject_next: str | None = None) -> None:
        self.d = d
        self.reject_next = reject_next
        self.reqs: list[dict[str, Any]] = []
        self.ready = threading.Event()
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()
        if not self.ready.wait(timeout=5):
            raise RuntimeError("fake plugin thread failed to start")

    def _respond(self, seq: int, obj: dict[str, Any], echo: str | None = None) -> None:
        obj["seq"] = seq
        if echo:
            obj["echo"] = echo
        write_json(self.d / f"resp-{seq:06d}.json", obj)

    def _run(self) -> None:
        state = core.load_state(self.d)
        self.ready.set()
        while not self.stop.is_set():
            for name in sorted(p.name for p in self.d.iterdir()):
                if not name.startswith("req-") or name.endswith(".tmp"):
                    continue
                seq = int(name[4:10])
                req = json.loads((self.d / name).read_text(encoding="utf-8"))
                echo = req.get("echo")
                self.reqs.append(req)
                (self.d / name).unlink()
                if seq <= int(state["last_seq"]):
                    self._respond(
                        seq,
                        {"ok": False, "error": "stale_seq", "revision": state["revision"]},
                        echo,
                    )
                    continue
                if req.get("nonce") != state["nonce"]:
                    self._respond(
                        seq,
                        {"ok": False, "error": "stale_nonce", "revision": state["revision"]},
                        echo,
                    )
                    continue
                if self.reject_next:
                    self._respond(seq, {"ok": False, "error": self.reject_next}, echo)
                    self.reject_next = None
                    continue
                state["revision"] += 1
                state["nonce"] = "f" * 16
                state["last_seq"] = seq
                write_json(self.d / "state.json", state)
                self._respond(
                    seq, {"ok": True, "revision": state["revision"], "nonce": state["nonce"]}, echo
                )
            time.sleep(0.01)

    def close(self) -> None:
        self.stop.set()
        self.thread.join(timeout=5)


class EnvIsolatedTestCase(unittest.TestCase):
    """Base: temp runtime root + fake session dir + saved cwd."""

    def setUp(self) -> None:
        self._saved_cwd = Path.cwd()
        self._tmp = tempfile.TemporaryDirectory(prefix="atm-test.")
        # resolved: on macOS the temp dir is a /var -> /private/var symlink
        self.root = Path(self._tmp.name).resolve()
        self.project = self.root / "project"
        (self.project / ".git").mkdir(parents=True)
        self._env = mock.patch.dict(
            os.environ,
            {"TMPDIR": str(self.root), "TEMP": "", "TMP": "", "ATM_DIR": ""},
        )
        self._env.start()
        # tempfile caches the temp dir: forget it so TMPDIR is honoured again
        self._cache = mock.patch.object(tempfile, "tempdir", None)
        self._cache.start()
        self.state_root = self.root / "type-with-me"
        self.session_dir = core.session_dir_for(self.project)
        self.session_dir.mkdir(parents=True)
        (self.session_dir / "buffers").mkdir()
        write_json(
            self.session_dir / "state.json",
            {
                "active": True,
                "revision": 0,
                "nonce": "a" * 16,
                "last_seq": 0,
                "buffers": [{"nr": 3, "name": "/p/README.md", "bufname": "README.md"}],
            },
        )
        (self.session_dir / "buffers" / "3.txt").write_text("hello live buffer\n", encoding="utf-8")

    def tearDown(self) -> None:
        self._cache.stop()
        self._env.stop()
        os.chdir(self._saved_cwd)
        self._tmp.cleanup()

    def chdir_elsewhere(self) -> Path:
        """Move to a directory with no session of its own."""
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir(exist_ok=True)
        os.chdir(elsewhere)
        return elsewhere


class TestPaths(EnvIsolatedTestCase):
    def test_session_dir_matches_formula(self) -> None:
        digest = hashlib.sha256(str(self.project).encode()).hexdigest()[:8]
        self.assertEqual(core.session_dir_for(self.project), self.state_root / f"project-{digest}")

    def test_session_key_sanitizes_the_name(self) -> None:
        digest = hashlib.sha256(b"/x/y/my proj (v2)").hexdigest()[:8]
        self.assertEqual(core.session_key(Path("/x/y/my proj (v2)")), f"my_proj__v2_-{digest}")

    def test_session_key_of_the_filesystem_root(self) -> None:
        self.assertTrue(core.session_key(Path("/")).startswith("root-"))

    def test_project_root_follows_a_git_file(self) -> None:
        worktree = self.root / "worktree"
        worktree.mkdir()
        (worktree / ".git").write_text("gitdir: /somewhere/else\n", encoding="utf-8")
        self.assertEqual(core.project_root(worktree / "src"), worktree)

    def test_project_root_outside_a_repository(self) -> None:
        plain = self.root / "plain"
        plain.mkdir()
        self.assertEqual(core.project_root(plain / "deep"), plain / "deep")

    def test_find_dir_by_project_from_a_subdirectory(self) -> None:
        child = self.project / "sub" / "dir"
        child.mkdir(parents=True)
        os.chdir(child)
        self.assertEqual(core.find_dir(None), self.session_dir)

    def test_find_dir_explicit(self) -> None:
        self.assertEqual(core.find_dir(self.session_dir), self.session_dir)
        with self.assertRaises(core.NoSessionError):
            core.find_dir(self.root)

    def test_find_dir_atm_dir_env(self) -> None:
        self.chdir_elsewhere()
        with mock.patch.dict(os.environ, {"ATM_DIR": str(self.session_dir)}):
            self.assertEqual(core.find_dir(None), self.session_dir)

    def test_find_dir_falls_back_to_the_single_active_session(self) -> None:
        self.chdir_elsewhere()
        self.assertEqual(core.find_dir(None), self.session_dir)

    def test_find_dir_refuses_to_guess_between_active_sessions(self) -> None:
        self.chdir_elsewhere()
        other = self.state_root / "other-00000000"
        other.mkdir()
        write_json(other / "state.json", {"active": True, "nonce": "b" * 16, "revision": 0})
        with self.assertRaisesRegex(core.NoSessionError, "several sessions"):
            core.find_dir(None)

    def test_find_dir_ignores_stopped_sessions(self) -> None:
        self.chdir_elsewhere()
        state = json.loads((self.session_dir / "state.json").read_text(encoding="utf-8"))
        state["active"] = False
        write_json(self.session_dir / "state.json", state)
        with self.assertRaises(core.NoSessionError):
            core.find_dir(None)

    def test_state_root_is_the_temp_dir(self) -> None:
        self.assertEqual(core.state_root(), self.state_root)

    def test_list_sessions(self) -> None:
        sessions = core.list_sessions()
        self.assertEqual(len(sessions), 1)
        self.assertEqual(sessions[0][0], self.session_dir)
        self.assertTrue(sessions[0][1]["active"])


class TestState(EnvIsolatedTestCase):
    def test_load_state_inactive(self) -> None:
        state = json.loads((self.session_dir / "state.json").read_text(encoding="utf-8"))
        state["active"] = False
        state["reason"] = "user_stop"
        write_json(self.session_dir / "state.json", state)
        with self.assertRaisesRegex(core.NoSessionError, "user_stop"):
            core.load_state(self.session_dir)

    def test_load_state_corrupt(self) -> None:
        (self.session_dir / "state.json").write_text("{not json", encoding="utf-8")
        with self.assertRaisesRegex(core.AtmError, "corrupt"):
            core.load_state(self.session_dir)

    def test_resolve_buffer(self) -> None:
        state = core.load_state(self.session_dir)
        self.assertEqual(core.resolve_buffer(state, "3"), 3)
        self.assertEqual(core.resolve_buffer(state, "README.md"), 3)
        self.assertEqual(core.resolve_buffer(state, "p/README.md"), 3)

    def test_resolve_buffer_ambiguous_and_missing(self) -> None:
        state = core.load_state(self.session_dir)
        state["buffers"].append({"nr": 4, "name": "/q/README.md", "bufname": "README.md"})
        with self.assertRaisesRegex(core.AtmError, "several buffers"):
            core.resolve_buffer(state, "README.md")
        with self.assertRaisesRegex(core.AtmError, "no shared buffer"):
            core.resolve_buffer(state, "nope.md")

    def test_read_buffer(self) -> None:
        self.assertEqual(core.read_buffer(self.session_dir, 3), "hello live buffer\n")
        with self.assertRaises(core.NoSessionError):
            core.read_buffer(self.session_dir, 9)


class TestSubmit(EnvIsolatedTestCase):
    def test_submit_happy_path(self) -> None:
        plugin = FakePlugin(self.session_dir)
        try:
            resp = core.submit(self.session_dir, "type", {"text": "x "})
        finally:
            plugin.close()
        self.assertTrue(resp["ok"])
        req = plugin.reqs[0]
        self.assertEqual(req["op"], "type")
        self.assertEqual(req["args"], {"text": "x "})
        self.assertEqual(req["nonce"], "a" * 16)
        self.assertEqual(req["echo"], resp["echo"])
        self.assertFalse((self.session_dir / "resp-000001.json").exists())

    def test_submit_stale_nonce_fails_fast_without_writing(self) -> None:
        plugin = FakePlugin(self.session_dir)
        try:
            with self.assertRaisesRegex(core.AtmError, "stale_nonce"):
                core.submit(self.session_dir, "type", {"text": "x "}, expect={"nonce": "0" * 16})
        finally:
            plugin.close()
        self.assertEqual(plugin.reqs, [])

    def test_plugin_side_rejects_stale_nonce(self) -> None:
        plugin = FakePlugin(self.session_dir)
        try:
            resp = core.submit(self.session_dir, "type", {"text": "x "}, expect={"seq": 1})
            state = core.load_state(self.session_dir)
            core._atomic_write(
                self.session_dir / "req-000002.json",
                json.dumps({"seq": 2, "nonce": "0" * 16, "op": "type", "args": {}, "echo": "e"}),
            )
            deadline = time.monotonic() + 5
            while (
                not (self.session_dir / "resp-000002.json").is_file()
                and time.monotonic() < deadline
            ):
                time.sleep(0.01)
        finally:
            plugin.close()
        self.assertTrue(resp["ok"])
        stale = json.loads((self.session_dir / "resp-000002.json").read_text(encoding="utf-8"))
        self.assertEqual(stale["error"], "stale_nonce")
        self.assertEqual(state["last_seq"], 1)

    def test_rejected_response_raises(self) -> None:
        plugin = FakePlugin(self.session_dir, reject_next="stale_text")
        try:
            with self.assertRaisesRegex(core.AtmError, "stale_text"):
                core.type_text(self.session_dir, "x ")
        finally:
            plugin.close()

    def test_submit_timeout(self) -> None:
        with self.assertRaises(core.SubmitTimeoutError):
            core.submit(self.session_dir, "type", {"text": "x "}, timeout=0.1)

    def test_replayed_seq_is_refused_by_the_plugin(self) -> None:
        plugin = FakePlugin(self.session_dir)
        try:
            core.submit(self.session_dir, "type", {"text": "x "}, expect={"seq": 1})
            resp = core.submit(self.session_dir, "type", {"text": "y "}, expect={"seq": 1})
        finally:
            plugin.close()
        self.assertFalse(resp["ok"])
        self.assertEqual(resp["error"], "stale_seq")


class TestWrites(EnvIsolatedTestCase):
    def _record(self, call: Callable[[], object]) -> list[dict[str, Any]]:
        plugin = FakePlugin(self.session_dir)
        try:
            call()
        finally:
            plugin.close()
        return plugin.reqs

    def test_push(self) -> None:
        reqs = self._record(lambda: core.push(self.session_dir, "old", "new", extra={"buf": 3}))
        self.assertEqual(reqs[0]["op"], "push")
        self.assertEqual(reqs[0]["args"], {"expect": "old", "text": "new", "buf": 3})

    def test_push_scoped_to_a_request(self) -> None:
        reqs = self._record(lambda: core.push(self.session_dir, "old", "", extra={"request": 7}))
        self.assertEqual(reqs[0]["args"], {"expect": "old", "text": "", "request": 7})

    def test_push_with_note(self) -> None:
        reqs = self._record(
            lambda: core.push(self.session_dir, "old", "new", extra={"note": "tightening"})
        )
        self.assertEqual(reqs[0]["args"], {"expect": "old", "text": "new", "note": "tightening"})

    def test_push_without_expect_is_refused_client_side(self) -> None:
        with self.assertRaisesRegex(core.AtmError, "bad_arg_expect"):
            core.push(self.session_dir, "", "new")

    def test_type_with_note(self) -> None:
        reqs = self._record(lambda: core.type_text(self.session_dir, "more ", note="continuing"))
        self.assertEqual(reqs[0]["args"], {"text": "more ", "note": "continuing"})

    def test_handled_one_and_all(self) -> None:
        reqs = self._record(
            lambda: [
                core.handled(self.session_dir, change=5),
                core.handled(self.session_dir, change="all", note="seen"),
            ]
        )
        self.assertEqual(reqs[0]["op"], "handled")
        self.assertEqual(reqs[0]["args"], {"id": 5})
        self.assertEqual(reqs[1]["args"], {"all": True, "note": "seen"})

    def test_handled_rejection_raises(self) -> None:
        plugin = FakePlugin(self.session_dir, reject_next="no_such_change")
        try:
            with self.assertRaisesRegex(core.AtmError, "no_such_change"):
                core.handled(self.session_dir, change=9)
        finally:
            plugin.close()

    def test_empty_type_is_refused_client_side(self) -> None:
        with self.assertRaisesRegex(core.AtmError, "bad_arg_text"):
            core.type_text(self.session_dir, "")


class TestChanges(EnvIsolatedTestCase):
    def test_changes_reads_open_ones_by_default(self) -> None:
        write_json(
            self.session_dir / "changes.json",
            [
                {"id": 1, "text": "old note", "open": False},
                {"id": 2, "text": "tighten this", "open": True},
            ],
        )
        self.assertEqual([c["id"] for c in core.changes(self.session_dir)], [2])
        self.assertEqual(len(core.changes(self.session_dir, include_closed=True)), 2)
        self.assertEqual(core.changes(self.root), [])

    def test_changes_tolerates_an_empty_object_file(self) -> None:
        (self.session_dir / "changes.json").write_text("{}", encoding="utf-8")
        self.assertEqual(core.changes(self.session_dir), [])

    def test_changes_without_file(self) -> None:
        self.assertEqual(core.changes(self.session_dir), [])


class TestInstallMcp(unittest.TestCase):
    """install_mcp wires opencode and claude into a project root, idempotently."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="atm-install.")
        self.root = Path(self._tmp.name) / "proj"
        self.root.mkdir()
        self.binary = REPO / "bin" / "atm"

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_fresh_root_gets_all_three_configs(self) -> None:
        summary = core.install_mcp(self.root, self.binary)
        self.assertEqual(summary["root"], str(self.root))
        self.assertEqual(summary["harness"], "all")
        self.assertEqual(
            summary["files"], [".mcp.json", ".claude/settings.json", ".opencode/opencode.json"]
        )
        mcp_json = json.loads((self.root / ".mcp.json").read_text(encoding="utf-8"))
        self.assertEqual(
            mcp_json["mcpServers"][core.SERVER_NAME],
            {"type": "stdio", "command": str(self.binary), "args": ["mcp"]},
        )
        oc = json.loads((self.root / ".opencode" / "opencode.json").read_text(encoding="utf-8"))
        self.assertEqual(
            oc["mcp"]["servers"][core.SERVER_NAME],
            {"type": "local", "command": [str(self.binary), "mcp"], "protocol": "legacy"},
        )
        settings = json.loads((self.root / ".claude" / "settings.json").read_text(encoding="utf-8"))
        self.assertIn(f"mcp__{core.SERVER_NAME}", settings["permissions"]["allow"])

    def test_existing_servers_and_settings_are_preserved(self) -> None:
        (self.root / ".claude").mkdir()
        write_json(
            self.root / ".mcp.json",
            {"mcpServers": {"other": {"command": "other-server"}}},
        )
        write_json(
            self.root / ".claude" / "settings.json",
            {"permissions": {"allow": ["Bash(ls:*)"]}, "extra": True},
        )
        core.install_mcp(self.root, self.binary)
        mcp_json = json.loads((self.root / ".mcp.json").read_text(encoding="utf-8"))
        self.assertIn("other", mcp_json["mcpServers"])
        self.assertIn(core.SERVER_NAME, mcp_json["mcpServers"])
        settings = json.loads((self.root / ".claude" / "settings.json").read_text(encoding="utf-8"))
        self.assertIn("Bash(ls:*)", settings["permissions"]["allow"])
        self.assertTrue(settings["extra"])

    def test_idempotent_and_root_opencode_json_untouched(self) -> None:
        root_config = {"$schema": "https://opencode.ai/config.json", "model": "x"}
        write_json(self.root / "opencode.json", root_config)
        core.install_mcp(self.root, self.binary)
        oc_path = self.root / ".opencode" / "opencode.json"
        before = oc_path.read_text(encoding="utf-8")
        core.install_mcp(self.root, self.binary)
        self.assertEqual(oc_path.read_text(encoding="utf-8"), before)
        # the hand-written root config keeps its own keys, untouched
        self.assertEqual(
            json.loads((self.root / "opencode.json").read_text(encoding="utf-8")), root_config
        )
        # running twice did not duplicate the claude allow rule
        settings = json.loads((self.root / ".claude" / "settings.json").read_text(encoding="utf-8"))
        self.assertEqual(settings["permissions"]["allow"].count(f"mcp__{core.SERVER_NAME}"), 1)

    def test_missing_binary_is_an_error(self) -> None:
        with self.assertRaisesRegex(core.AtmError, "agent CLI not found"):
            core.install_mcp(self.root, self.root / "nope")

    def test_harness_claude_only_wires_claude(self) -> None:
        summary = core.install_mcp(self.root, self.binary, harness="claude")
        self.assertEqual(summary["harness"], "claude")
        self.assertTrue((self.root / ".mcp.json").is_file())
        self.assertTrue((self.root / ".claude" / "settings.json").is_file())
        self.assertFalse((self.root / ".opencode").exists())

    def test_harness_opencode_only_wires_opencode(self) -> None:
        summary = core.install_mcp(self.root, self.binary, harness="opencode")
        self.assertEqual(summary["harness"], "opencode")
        self.assertTrue((self.root / ".opencode" / "opencode.json").is_file())
        self.assertFalse((self.root / ".mcp.json").exists())
        self.assertFalse((self.root / ".claude").exists())

    def test_unknown_harness_is_refused(self) -> None:
        with self.assertRaisesRegex(core.AtmError, "unknown harness"):
            core.install_mcp(self.root, self.binary, harness="vscode")


class TestUninstallMcp(unittest.TestCase):
    """uninstall_mcp removes exactly what install_mcp added."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="atm-uninstall.")
        self.root = Path(self._tmp.name) / "proj"
        self.root.mkdir()
        self.binary = REPO / "bin" / "atm"

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_fresh_install_is_removed_completely(self) -> None:
        core.install_mcp(self.root, self.binary)
        summary = core.uninstall_mcp(self.root)
        self.assertEqual(
            summary["files"], [".mcp.json", ".claude/settings.json", ".opencode/opencode.json"]
        )
        self.assertEqual(list(self.root.iterdir()), [])

    def test_unrelated_config_survives(self) -> None:
        (self.root / ".mcp.json").write_text(
            json.dumps({"mcpServers": {"other": {"command": "x"}}}), encoding="utf-8"
        )
        (self.root / ".claude").mkdir()
        (self.root / ".claude" / "settings.json").write_text(
            json.dumps({"permissions": {"allow": ["Bash(ls)"]}, "model": "m"}), encoding="utf-8"
        )
        (self.root / ".claude" / "other.md").write_text("keep", encoding="utf-8")
        core.install_mcp(self.root, self.binary, harness="claude")
        core.uninstall_mcp(self.root)
        mcp_json = json.loads((self.root / ".mcp.json").read_text(encoding="utf-8"))
        self.assertEqual(mcp_json, {"mcpServers": {"other": {"command": "x"}}})
        settings = json.loads((self.root / ".claude" / "settings.json").read_text(encoding="utf-8"))
        self.assertEqual(settings, {"permissions": {"allow": ["Bash(ls)"]}, "model": "m"})
        self.assertTrue((self.root / ".claude" / "other.md").is_file())

    def test_idempotent_and_harness_scoped(self) -> None:
        core.install_mcp(self.root, self.binary)
        self.assertEqual(
            core.uninstall_mcp(self.root, harness="opencode")["files"],
            [".opencode/opencode.json"],
        )
        self.assertTrue((self.root / ".mcp.json").is_file())
        self.assertFalse((self.root / ".opencode").exists())
        core.uninstall_mcp(self.root)
        self.assertEqual(core.uninstall_mcp(self.root)["files"], [])

    def test_unknown_harness_is_refused(self) -> None:
        with self.assertRaises(core.AtmError):
            core.uninstall_mcp(self.root, harness="vscode")

    def test_odd_shapes_and_unreadable_files_do_not_stop_the_rest(self) -> None:
        core.install_mcp(self.root, self.binary, harness="opencode")
        (self.root / ".mcp.json").write_text("{not json", encoding="utf-8")
        (self.root / ".claude").mkdir()
        (self.root / ".claude" / "settings.json").write_text(
            json.dumps({"permissions": "ask"}), encoding="utf-8"
        )
        with self.assertRaises(core.AtmError) as ctx:
            core.uninstall_mcp(self.root)
        self.assertIn(".mcp.json", str(ctx.exception))
        self.assertFalse((self.root / ".opencode").exists())


class TestFeed(EnvIsolatedTestCase):
    def test_requests_reads_open_ones_by_default(self) -> None:
        write_json(
            self.session_dir / "requests.json",
            [{"id": 1, "prompt": "a", "open": False}, {"id": 2, "prompt": "b", "open": True}],
        )
        self.assertEqual([r["id"] for r in core.requests(self.session_dir)], [2])
        self.assertEqual(len(core.requests(self.session_dir, include_closed=True)), 2)
        self.assertEqual(core.requests(self.root), [])

    def _note(self, n: int) -> None:
        with (self.session_dir / "notifications.jsonl").open("a", encoding="utf-8") as f:
            f.write(json.dumps({"n": n, "kind": "human_edit"}) + "\n")

    def test_wait_returns_the_next_event(self) -> None:
        self._note(1)
        timer = threading.Timer(0.15, self._note, args=(2,))
        timer.start()
        try:
            self.assertEqual(core.wait(self.session_dir, 1)["n"], 2)
        finally:
            timer.cancel()
        self.assertEqual(core.notification_count(self.session_dir), 2)

    def test_wait_times_out_when_nothing_new(self) -> None:
        with self.assertRaises(core.SubmitTimeoutError):
            core.wait(self.session_dir, 0, timeout=0.1)


class TestCli(EnvIsolatedTestCase):
    def _run(self, argv: list[str]) -> tuple[int, str]:
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(io.StringIO()):
            code = atm_cli.main(argv)
        return code, out.getvalue()

    def test_parser(self) -> None:
        args = atm_cli.build_parser().parse_args(["push", "--expect", "a", "--text", "b"])
        self.assertEqual((args.expect, args.text), ("a", "b"))
        parser = atm_cli.build_parser()
        with self.assertRaises(SystemExit):
            parser.parse_args(["push", "--text", "b"])
        with self.assertRaises(SystemExit):
            parser.parse_args(["push", "--expect", "a", "--expect-file", "f"])

    def test_status_and_buffers(self) -> None:
        os.chdir(self.project)
        code, out = self._run(["status", "--json"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["buffers"][0]["nr"], 3)
        code, out = self._run(["status"])
        self.assertIn("[3] /p/README.md", out)
        self.assertIn("(nothing typed yet)", out)
        code, out = self._run(["buffers"])
        self.assertEqual(out.splitlines(), ["[3] /p/README.md"])

    def test_cat(self) -> None:
        code, out = self._run(["cat", "--dir", str(self.session_dir)])
        self.assertEqual(code, 0)
        self.assertIn("=== buffer 3: /p/README.md ===\nhello live buffer\n\n", out)
        code, out = self._run(["cat", "README.md", "--dir", str(self.session_dir)])
        self.assertEqual((code, out), (0, "hello live buffer\n"))
        code, out = self._run(["cat", "--dir", str(self.session_dir)])
        self.assertTrue(out.endswith("hello live buffer\n\n"), out)
        code, _ = self._run(["cat", "nope", "--dir", str(self.session_dir)])
        self.assertEqual(code, 1)

    def test_requests(self) -> None:
        write_json(
            self.session_dir / "requests.json", [{"id": 1, "prompt": "tighten", "open": True}]
        )
        code, out = self._run(["requests", "--dir", str(self.session_dir)])
        self.assertEqual(json.loads(out)["prompt"], "tighten")
        (self.session_dir / "requests.json").unlink()
        code, out = self._run(["requests", "--dir", str(self.session_dir)])
        self.assertEqual((code, out), (0, ""))

    def test_changes(self) -> None:
        write_json(
            self.session_dir / "changes.json",
            [{"id": 2, "text": "tighten this", "open": True}],
        )
        code, out = self._run(["changes", "--dir", str(self.session_dir)])
        self.assertEqual((code, json.loads(out)["text"]), (0, "tighten this"))
        code, out = self._run(["changes", "--all", "--dir", str(self.session_dir)])
        self.assertEqual(json.loads(out)["open"], True)
        (self.session_dir / "changes.json").unlink()
        code, out = self._run(["changes", "--dir", str(self.session_dir)])
        self.assertEqual((code, out), (0, ""))

    def test_handled_parser(self) -> None:
        parser = atm_cli.build_parser()
        self.assertEqual(parser.parse_args(["handled", "--id", "3"]).id, 3)
        self.assertTrue(parser.parse_args(["handled", "--all"]).all)
        with self.assertRaises(SystemExit):
            parser.parse_args(["handled"])
        with self.assertRaises(SystemExit):
            parser.parse_args(["handled", "--id", "3", "--all"])

    def test_handled_cli(self) -> None:
        plugin = FakePlugin(self.session_dir)
        try:
            code, out = self._run(
                ["handled", "--id", "2", "--note", "done", "--dir", str(self.session_dir)]
            )
        finally:
            plugin.close()
        self.assertEqual(code, 0)
        self.assertTrue(json.loads(out)["ok"])
        self.assertEqual(plugin.reqs[0]["op"], "handled")
        self.assertEqual(plugin.reqs[0]["args"], {"id": 2, "note": "done"})

    def test_install_mcp_cli(self) -> None:
        root = self.root / "wirerepo"
        root.mkdir()
        code, out = self._run(["install-mcp", "--root", str(root)])
        self.assertEqual(code, 0)
        summary = json.loads(out)
        self.assertEqual(summary["root"], str(root))
        self.assertEqual(summary["harness"], "all")
        self.assertTrue((root / ".mcp.json").is_file())
        self.assertTrue((root / ".opencode" / "opencode.json").is_file())
        self.assertTrue((root / ".claude" / "settings.json").is_file())

    def test_install_mcp_harness_choice(self) -> None:
        root = self.root / "harnessrepo"
        root.mkdir()
        code, _ = self._run(["install-mcp", "--root", str(root), "--harness", "claude"])
        self.assertEqual(code, 0)
        self.assertTrue((root / ".mcp.json").is_file())
        self.assertFalse((root / ".opencode").exists())
        parser = atm_cli.build_parser()
        with self.assertRaises(SystemExit):
            parser.parse_args(["install-mcp", "--harness", "vscode"])

    def test_uninstall_mcp_cli(self) -> None:
        root = self.root / "unwirerepo"
        root.mkdir()
        self._run(["install-mcp", "--root", str(root)])
        code, out = self._run(["uninstall-mcp", "--root", str(root)])
        self.assertEqual(code, 0)
        self.assertEqual(len(json.loads(out)["files"]), 3)
        self.assertEqual(list(root.iterdir()), [])

    def test_install_mcp_defaults_to_this_projects_git_root(self) -> None:
        sub = self.project / "sub" / "dir"
        sub.mkdir(parents=True)
        os.chdir(sub)
        code, out = self._run(["install-mcp"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["root"], str(self.project))

    def test_push_from_files(self) -> None:
        expect_file, text_file = self.root / "e.txt", self.root / "t.txt"
        expect_file.write_text("old", encoding="utf-8")
        text_file.write_text("new", encoding="utf-8")
        plugin = FakePlugin(self.session_dir)
        try:
            code, out = self._run(
                [
                    "push",
                    "--expect-file",
                    str(expect_file),
                    "--text-file",
                    str(text_file),
                    "--buffer",
                    "README.md",
                    "--dir",
                    str(self.session_dir),
                ]
            )
        finally:
            plugin.close()
        self.assertEqual(code, 0)
        self.assertTrue(json.loads(out)["ok"])
        self.assertEqual(plugin.reqs[0]["args"], {"expect": "old", "text": "new", "buf": 3})

    def test_push_rejection_exit_code(self) -> None:
        plugin = FakePlugin(self.session_dir, reject_next="ambiguous_text")
        try:
            code, out = self._run(
                ["push", "--expect", "a", "--text", "b", "--dir", str(self.session_dir)]
            )
        finally:
            plugin.close()
        self.assertEqual(code, 1)
        self.assertEqual(out, "")

    def test_wait(self) -> None:
        with (self.session_dir / "notifications.jsonl").open("a", encoding="utf-8") as f:
            f.write(json.dumps({"n": 1, "kind": "session_start"}) + "\n")
        code, out = self._run(["wait", "--after", "0", "--dir", str(self.session_dir)])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["kind"], "session_start")
        code, _ = self._run(["wait", "--timeout", "0.1", "--dir", str(self.session_dir)])
        self.assertEqual(code, 2)

    def test_no_session_exit_code(self) -> None:
        state = json.loads((self.session_dir / "state.json").read_text(encoding="utf-8"))
        state["active"] = False
        write_json(self.session_dir / "state.json", state)
        self.chdir_elsewhere()
        code, _ = self._run(["status"])
        self.assertEqual(code, 3)
        code, _ = self._run(["sessions"])
        self.assertEqual(code, 0)

    def test_state_dir(self) -> None:
        code, out = self._run(["state-dir", "--for", str(self.project / "src")])
        self.assertEqual((code, Path(out.strip())), (0, self.session_dir))


class TestMcp(unittest.TestCase):
    """`atm mcp` speaks line-delimited JSON-RPC over stdio, one tool per command."""

    def _serve(self, lines: list[str], env_dir: Path) -> str:
        payload = "\n".join(lines) + "\n"
        proc = subprocess.run(
            [sys.executable, str(REPO / "bin" / "atm"), "mcp"],
            input=payload,
            capture_output=True,
            text=True,
            timeout=30,
            env={**os.environ, "ATM_DIR": str(env_dir)},
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    @staticmethod
    def _call(i: int, name: str, arguments: dict[str, Any]) -> str:
        return json.dumps(
            {
                "jsonrpc": "2.0",
                "id": i,
                "method": "tools/call",
                "params": {"name": name, "arguments": arguments},
            }
        )

    def test_handshake_lists_every_command(self) -> None:
        out = self._serve(
            [
                json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}),
                json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
                json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}),
                json.dumps({"jsonrpc": "2.0", "id": 3, "method": "ping"}),
                json.dumps({"jsonrpc": "2.0", "id": 4, "method": "bogus/method"}),
            ],
            env_dir=Path("/nonexistent-but-fine-for-listing"),
        )
        replies = [json.loads(line) for line in out.splitlines() if line.strip()]
        by_id = {r["id"]: r for r in replies}
        instructions = by_id[1]["result"]["instructions"]
        self.assertEqual(by_id[1]["result"]["serverInfo"]["name"], "agent-type-with-me")
        # the server teaches the agent to listen and judge, not just to write
        self.assertIn("Listen first, act second", instructions)
        self.assertIn("atm_wait", instructions)
        # ...to start listening at once, in the background, without asking
        self.assertIn("start a background wait at once", instructions)
        self.assertIn("run_in_background", instructions)
        self.assertNotIn("{atm}", instructions)
        self.assertIn("atm_changes", instructions)
        self.assertIn("atm_handled", instructions)
        self.assertIn("atm_push", instructions)
        tools = by_id[2]["result"]["tools"]
        self.assertEqual(set(mcp.TOOL_COMMANDS), {t["name"] for t in tools})
        self.assertIn("atm_changes", {t["name"] for t in tools})
        self.assertIn("atm_handled", {t["name"] for t in tools})
        self.assertNotIn("atm_scratch", {t["name"] for t in tools})
        self.assertEqual(by_id[3]["result"], {})
        self.assertEqual(by_id[4]["error"]["code"], -32601)

    def test_status_and_wait_results_say_what_comes_next(self) -> None:
        status = mcp.next_step("atm_status", 0, "{}", "/x/atm")
        self.assertIn("/x/atm wait", status or "")
        self.assertIn("do not ask first", status or "")
        self.assertIsNone(mcp.next_step("atm_status", 3, "no session"))
        edit = mcp.next_step("atm_wait", 0, json.dumps({"kind": "human_edit"}))
        self.assertIn("background wait", edit or "")
        stop = mcp.next_step("atm_wait", 0, json.dumps({"kind": "session_stop"}))
        self.assertIn("stop waiting", stop or "")
        self.assertIsNone(mcp.next_step("atm_push", 0, "{}"))

    def test_build_argv_mirrors_the_cli(self) -> None:
        argv = mcp.build_argv(
            "atm_push",
            {"expect": "a", "text": "b", "buffer": "3", "request": 7, "note": "why", "timeout": 4},
        )
        self.assertEqual(
            argv,
            [
                "push",
                "--buffer",
                "3",
                "--expect",
                "a",
                "--text",
                "b",
                "--note",
                "why",
                "--request",
                "7",
                "--timeout",
                "4",
            ],
        )
        self.assertEqual(mcp.build_argv("atm_status", {}), ["status", "--json"])
        self.assertEqual(mcp.build_argv("atm_cat", {"buffer": "x"}), ["cat", "x"])
        self.assertEqual(mcp.build_argv("atm_requests", {"all": True}), ["requests", "--all"])
        self.assertEqual(mcp.build_argv("atm_changes", {"all": True}), ["changes", "--all"])
        self.assertEqual(mcp.build_argv("atm_changes", {}), ["changes"])
        self.assertEqual(mcp.build_argv("atm_handled", {"id": 5}), ["handled", "--id", "5"])
        self.assertEqual(mcp.build_argv("atm_handled", {"all": True}), ["handled", "--all"])
        self.assertEqual(
            mcp.build_argv("atm_handled", {"id": 5, "note": "seen"}),
            ["handled", "--id", "5", "--note", "seen"],
        )
        with self.assertRaises(KeyError):
            mcp.build_argv("atm_nope", {})

    def test_tools_drive_a_session(self) -> None:
        with tempfile.TemporaryDirectory(prefix="atm-mcp.") as tmp:
            d = Path(tmp)
            (d / "buffers").mkdir()
            write_json(
                d / "state.json",
                {
                    "active": True,
                    "revision": 0,
                    "nonce": "a" * 16,
                    "last_seq": 0,
                    "buffers": [{"nr": 3, "name": "/p/README.md", "bufname": "README.md"}],
                },
            )
            (d / "buffers" / "3.txt").write_text("hello live buffer", encoding="utf-8")
            write_json(d / "changes.json", [{"id": 2, "text": "tighten this", "open": True}])
            plugin = FakePlugin(d)
            try:
                out = self._serve(
                    [
                        self._call(1, "atm_status", {}),
                        self._call(2, "atm_push", {"expect": "hello", "text": "goodbye"}),
                        self._call(3, "atm_changes", {}),
                        self._call(4, "atm_handled", {"id": 2, "note": "done"}),
                        self._call(5, "atm_cat", {"buffer": "3"}),
                    ],
                    env_dir=d,
                )
            finally:
                plugin.close()
        replies = {json.loads(line)["id"]: json.loads(line) for line in out.splitlines()}
        self.assertTrue(json.loads(replies[1]["result"]["content"][0]["text"])["active"])
        self.assertNotIn("isError", replies[2]["result"])
        self.assertEqual(plugin.reqs[0]["args"], {"expect": "hello", "text": "goodbye"})
        self.assertIn("tighten this", replies[3]["result"]["content"][0]["text"])
        self.assertEqual(plugin.reqs[1]["op"], "handled")
        self.assertEqual(plugin.reqs[1]["args"], {"id": 2, "note": "done"})
        self.assertIn("hello live buffer", replies[5]["result"]["content"][0]["text"])

    def test_failed_write_is_a_tool_error(self) -> None:
        with tempfile.TemporaryDirectory(prefix="atm-mcp.") as tmp:
            d = Path(tmp)
            write_json(d / "state.json", {"active": False, "reason": "user_stop"})
            out = self._serve([self._call(1, "atm_push", {"expect": "a", "text": "b"})], env_dir=d)
        reply = json.loads(out.splitlines()[0])
        self.assertTrue(reply["result"]["isError"])
        self.assertIn("not active", reply["result"]["content"][0]["text"])

    def test_unknown_tool_is_a_tool_error(self) -> None:
        out = self._serve([self._call(1, "atm_nope", {})], env_dir=Path("/nonexistent"))
        reply = json.loads(out.splitlines()[0])
        self.assertTrue(reply["result"]["isError"])


if __name__ == "__main__":
    unittest.main()
