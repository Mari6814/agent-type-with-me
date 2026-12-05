"""Unit tests for python/atm_core.py, bin/atm and bin/atm-mcp.

Everything runs in-process against a FAKE nvim side (a thread that consumes
request files and writes responses), so no nvim/docker is needed here.
The docker-based end-to-end scenarios live in tests/integration/.
"""

from __future__ import annotations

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
from contextlib import redirect_stdout
from pathlib import Path
from typing import Any
from unittest import mock

REPO = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(REPO / "python"))
sys.path.insert(0, str(REPO / "bin"))

import atm_core as core

# bin/atm has no .py suffix (it is an executable script), so load it by path
_loader = importlib.machinery.SourceFileLoader("atm_cli", str(REPO / "bin" / "atm"))
_spec = importlib.util.spec_from_loader("atm_cli", _loader)
atm_cli = importlib.util.module_from_spec(_spec)
_loader.exec_module(atm_cli)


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
        core._atomic_write(self.d / f"resp-{seq:06d}.json", json.dumps(obj) + "\n")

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
                core._atomic_write(self.d / "state.json", json.dumps(state) + "\n")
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
        self.root = Path(self._tmp.name)
        self.state_root = self.root / "runtime"
        self.project = self.root / "project"
        self.project.mkdir(parents=True)
        self._env = mock.patch.dict(
            os.environ,
            {
                "XDG_RUNTIME_DIR": str(self.state_root),
                "TMPDIR": "",
                "XDG_STATE_HOME": "",
                "ATM_DIR": "",
            },
        )
        self._env.start()
        self.session_dir = core.session_dir_for(self.project)
        self.session_dir.mkdir(parents=True)
        core._atomic_write(
            self.session_dir / "state.json",
            json.dumps(
                {
                    "active": True,
                    "revision": 0,
                    "nonce": "a" * 16,
                    "last_seq": 0,
                    "mode": "auto",
                    "caret": [1, 0],
                }
            )
            + "\n",
        )

    def tearDown(self) -> None:
        self._env.stop()
        os.chdir(self._saved_cwd)
        self._tmp.cleanup()


class TestPaths(EnvIsolatedTestCase):
    def test_session_dir_matches_formula(self) -> None:
        import hashlib

        expect = (
            self.state_root
            / "agent-type-with-me"
            / hashlib.sha256(str(self.project).encode()).hexdigest()[:12]
        )
        self.assertEqual(core.session_dir_for(self.project), expect)

    def test_session_dir_stable_and_distinct(self) -> None:
        self.assertEqual(core.session_dir_for(self.project), core.session_dir_for(self.project))
        self.assertNotEqual(core.session_dir_for(self.project), core.session_dir_for(self.root))

    def test_state_root_prefers_runtime_dir(self) -> None:
        with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": "/run/user/1"}):
            self.assertEqual(core.state_root(), Path("/run/user/1"))

    def test_state_root_falls_back_to_the_os_tempdir(self) -> None:
        with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": ""}):
            self.assertEqual(core.state_root(), Path(tempfile.gettempdir()))

    def test_state_root_honors_tmpdir_via_tempfile(self) -> None:
        systmp = self.root / "systmp"
        systmp.mkdir()
        with (
            mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": ""}),
            mock.patch.object(tempfile, "tempdir", None),
            mock.patch.dict(os.environ, {"TMPDIR": str(systmp)}),
        ):
            self.assertEqual(core.state_root(), systmp)

    def test_find_dir_walks_up_from_cwd(self) -> None:
        child = self.project / "sub" / "dir"
        child.mkdir(parents=True)
        os.chdir(child)
        self.assertEqual(core.find_dir(None), self.session_dir)

    def test_find_dir_explicit(self) -> None:
        self.assertEqual(core.find_dir(self.session_dir), self.session_dir)

    def test_find_dir_atm_dir_env(self) -> None:
        with mock.patch.dict(os.environ, {"ATM_DIR": str(self.session_dir)}):
            os.chdir(self.root / "..")
            self.assertEqual(core.find_dir(None), self.session_dir)

    def test_find_dir_missing_raises_no_session(self) -> None:
        empty = self.root / "elsewhere"
        empty.mkdir()
        os.chdir(empty)
        with self.assertRaises(core.NoSessionError):
            core.find_dir(None)

    def test_list_sessions(self) -> None:
        sessions = core.list_sessions()
        self.assertEqual(len(sessions), 1)
        self.assertEqual(sessions[0][0], self.session_dir)
        self.assertTrue(sessions[0][1]["active"])


class TestState(EnvIsolatedTestCase):
    def test_load_state_inactive(self) -> None:
        core._atomic_write(
            self.session_dir / "state.json",
            json.dumps({"active": False, "reason": "nvim_exit"}) + "\n",
        )
        with self.assertRaises(core.NoSessionError) as ctx:
            core.load_state(self.session_dir)
        self.assertIn("nvim_exit", str(ctx.exception))

    def test_load_state_corrupt(self) -> None:
        (self.session_dir / "state.json").write_text("{oops", encoding="utf-8")
        with self.assertRaises(core.AtmError):
            core.load_state(self.session_dir)

    def test_read_buffer_missing(self) -> None:
        with self.assertRaises(core.NoSessionError):
            core.read_buffer(self.session_dir)


class TestSubmit(EnvIsolatedTestCase):
    def test_submit_happy_path(self) -> None:
        fake = FakePlugin(self.session_dir)
        try:
            resp = core.submit(self.session_dir, "insert", {"text": "hi "})
            self.assertTrue(resp["ok"])
            self.assertEqual(resp["revision"], 1)
            self.assertEqual(resp["nonce"], "f" * 16)
            req = fake.reqs[0]
            self.assertEqual(req["op"], "insert")
            self.assertEqual(req["args"], {"text": "hi "})
            self.assertEqual(req["nonce"], "a" * 16)
            self.assertEqual(req["seq"], 1)
        finally:
            fake.close()

    def test_submit_stale_nonce_fails_fast_without_writing(self) -> None:
        fake = FakePlugin(self.session_dir)
        try:
            with self.assertRaises(core.AtmError) as ctx:
                core.submit(self.session_dir, "insert", {"text": "x"}, expect={"nonce": "b" * 16})
            self.assertIn("stale_nonce", str(ctx.exception))
            self.assertEqual(fake.reqs, [])
        finally:
            fake.close()

    def test_plugin_side_rejects_stale_nonce(self) -> None:
        fake = FakePlugin(self.session_dir)  # thread has loaded the old nonce now
        try:
            # a "human edit" lands behind the agent's back: new nonce in state.json
            state = core.load_state(self.session_dir)
            core._atomic_write(
                self.session_dir / "state.json",
                json.dumps({**state, "revision": 1, "nonce": "c" * 16}) + "\n",
            )
            with self.assertRaises(core.AtmError) as ctx:
                core.type_text(self.session_dir, "x", timeout=3)
            self.assertIn("stale_nonce", str(ctx.exception))
        finally:
            fake.close()

    def test_submit_rejected_response(self) -> None:
        fake = FakePlugin(self.session_dir, reject_next="too_large")
        try:
            with self.assertRaises(core.AtmError) as ctx:
                core.type_text(self.session_dir, "x" * 300, timeout=3)
            self.assertIn("too_large", str(ctx.exception))
        finally:
            fake.close()

    def test_submit_timeout(self) -> None:
        with self.assertRaises(core.SubmitTimeoutError):
            core.submit(self.session_dir, "insert", {"text": "x"}, timeout=0.2)

    def test_type_text_empty(self) -> None:
        with self.assertRaises(core.AtmError):
            core.type_text(self.session_dir, "", timeout=0.1)


class TestNotifications(EnvIsolatedTestCase):
    def test_notifications_and_watch(self) -> None:
        path = self.session_dir / "notifications.jsonl"
        path.write_text(
            json.dumps({"n": 1, "kind": "session_start"})
            + "\n"
            + json.dumps({"n": 2, "kind": "human_edit", "revision": 1})
            + "\n",
            encoding="utf-8",
        )
        self.assertEqual(core.notification_count(self.session_dir), 2)
        got = core.notifications(self.session_dir, after=1)
        self.assertEqual(len(got), 1)
        self.assertEqual(got[0]["kind"], "human_edit")

    def test_watch_times_out_when_nothing_new(self) -> None:
        (self.session_dir / "notifications.jsonl").write_text(
            json.dumps({"n": 1, "kind": "session_start"}) + "\n", encoding="utf-8"
        )
        with self.assertRaises(core.SubmitTimeoutError):
            core.watch(self.session_dir, after=1, timeout=0.2)

    def test_watch_returns_new_notification(self) -> None:
        path = self.session_dir / "notifications.jsonl"
        path.write_text(json.dumps({"n": 1, "kind": "session_start"}) + "\n", encoding="utf-8")

        def _add() -> None:
            time.sleep(0.15)
            with path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps({"n": 2, "kind": "human_edit"}) + "\n")

        threading.Thread(target=_add).start()
        note = core.watch(self.session_dir, after=1, timeout=5)
        self.assertEqual(note["kind"], "human_edit")

    def test_wait_revision(self) -> None:
        self.assertEqual(core.wait_revision(self.session_dir, 0, timeout=1)["revision"], 0)
        with self.assertRaises(core.SubmitTimeoutError):
            core.wait_revision(self.session_dir, 5, timeout=0.2)


class TestCli(EnvIsolatedTestCase):
    def _run(self, argv: list[str]) -> tuple[int, str]:
        out = io.StringIO()
        with redirect_stdout(out):
            rc = atm_cli.main(argv)
        return rc, out.getvalue()

    def test_parser_rejects_unknown_op(self) -> None:
        parser = atm_cli.build_parser()
        with self.assertRaises(SystemExit):
            parser.parse_args(["submit", "bogus"])

    def test_status_json(self) -> None:
        rc, out = self._run(["status", "--dir", str(self.session_dir), "--json"])
        self.assertEqual(rc, 0)
        state = json.loads(out)
        self.assertTrue(state["active"])
        self.assertEqual(state["nonce"], "a" * 16)

    def test_status_pretty_mentions_nonce(self) -> None:
        rc, out = self._run(["status", "--dir", str(self.session_dir)])
        self.assertEqual(rc, 0)
        self.assertIn("a" * 16, out)
        self.assertIn("revision", out)
        self.assertIn("(none yet", out)

    def test_status_pretty_shows_selection(self) -> None:
        state = core.load_state(self.session_dir)
        state["selection"] = [13, 0, 13, 21]
        core._atomic_write(self.session_dir / "state.json", json.dumps(state) + "\n")
        rc, out = self._run(["status", "--dir", str(self.session_dir)])
        self.assertEqual(rc, 0)
        self.assertIn("13,0 -> 13,21", out)

    def test_type_via_cli_with_fake_plugin(self) -> None:
        fake = FakePlugin(self.session_dir)
        try:
            rc, out = self._run(["type", "hello", "--dir", str(self.session_dir)])
            self.assertEqual(rc, 0)
            self.assertIn('"ok": true', out)
        finally:
            fake.close()

    def test_type_rejected_exit_code(self) -> None:
        fake = FakePlugin(self.session_dir, reject_next="stale_nonce")
        try:
            rc, _ = self._run(["type", "hello", "--dir", str(self.session_dir)])
            self.assertEqual(rc, core.AtmError.exit_code)
        finally:
            fake.close()

    def test_no_session_exit_code(self) -> None:
        empty = self.root / "nowhere"
        empty.mkdir()
        rc, _ = self._run(["status", "--dir", str(empty)])
        self.assertEqual(rc, core.NoSessionError.exit_code)

    def test_state_dir_command(self) -> None:
        rc, out = self._run(["state-dir", "--for", str(self.project)])
        self.assertEqual(rc, 0)
        self.assertEqual(Path(out.strip()), self.session_dir)

    def test_sessions_command(self) -> None:
        rc, out = self._run(["sessions"])
        self.assertEqual(rc, 0)
        self.assertIn(str(self.session_dir), out)

    def test_cat_command(self) -> None:
        (self.session_dir / "buffer.txt").write_text("live buffer\n", encoding="utf-8")
        rc, out = self._run(["cat", "--dir", str(self.session_dir)])
        self.assertEqual(rc, 0)
        self.assertEqual(out, "live buffer\n")


class TestMcpServer(unittest.TestCase):
    """bin/atm-mcp speaks line-delimited JSON-RPC over stdio."""

    def _serve(self, lines: list[str], env_dir: Path) -> str:
        payload = "\n".join(lines) + "\n"
        proc = subprocess.run(
            [sys.executable, str(REPO / "bin" / "atm-mcp")],
            input=payload,
            capture_output=True,
            text=True,
            timeout=30,
            env={**os.environ, "ATM_DIR": str(env_dir)},
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    def test_handshake_and_tools(self) -> None:
        out = self._serve(
            [
                json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}),
                json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
                json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}),
                json.dumps({"jsonrpc": "2.0", "id": 3, "method": "ping"}),
            ],
            env_dir=Path("/nonexistent-but-fine-for-listing"),
        )
        replies = [json.loads(line) for line in out.splitlines() if line.strip()]
        by_id = {r["id"]: r for r in replies}
        self.assertEqual(by_id[1]["result"]["serverInfo"]["name"], "agent-type-with-me")
        tool_names = {t["name"] for t in by_id[2]["result"]["tools"]}
        self.assertEqual(
            tool_names, {"atm_status", "atm_cat", "atm_type", "atm_submit", "atm_watch"}
        )
        self.assertEqual(by_id[3]["result"], {})

    def test_status_tool_and_failed_tool_call(self) -> None:
        with tempfile.TemporaryDirectory(prefix="atm-mcp.") as tmp:
            d = Path(tmp)
            core._atomic_write(
                d / "state.json",
                json.dumps({"active": True, "revision": 0, "nonce": "a" * 16, "last_seq": 0})
                + "\n",
            )
            core._atomic_write(d / "buffer.txt", "hello live buffer\n")
            out = self._serve(
                [
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 1,
                            "method": "tools/call",
                            "params": {"name": "atm_status", "arguments": {}},
                        }
                    ),
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 2,
                            "method": "tools/call",
                            "params": {"name": "atm_cat", "arguments": {}},
                        }
                    ),
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 3,
                            "method": "tools/call",
                            "params": {
                                "name": "atm_type",
                                "arguments": {"text": "x ", "timeout": 0.3},
                            },
                        }
                    ),
                ],
                env_dir=d,
            )
        replies = [json.loads(line) for line in out.splitlines() if line.strip()]
        by_id = {r["id"]: r for r in replies}
        self.assertIn("nonce", by_id[1]["result"]["content"][0]["text"])
        self.assertIn("hello live buffer", by_id[2]["result"]["content"][0]["text"])
        # no plugin running: atm_type fails -> isError (the "failed tool call")
        self.assertTrue(by_id[3]["result"].get("isError"))
        self.assertIn("no response", by_id[3]["result"]["content"][0]["text"])


if __name__ == "__main__":
    unittest.main()
