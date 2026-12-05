#!/usr/bin/env python3
"""Scripted agent for the showcase recordings (sourced by demo/record*.sh).

Two scenarios, both driven purely through the real CLI protocol:

- ask: reacts to :AgentTypeAsk requests. Opens a bottom scratch buffer with
  its plan, declares the requested section as its working region, rewrites
  that multi-line section live (word by word, line breaks included), then
  handles the second request that arrived while it was still typing.
- interrupt: same start, but pauses mid-word; the human types INTO the
  agent's active line, the prepared word fails with stale_nonce and the
  agent re-reads and finishes. The red interrupted marker tells the story.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "python"))

import atm_core as core  # noqa: E402


@dataclass(frozen=True)
class Pause:
    """Choreography for the interruption beat: hold word `word` until `file`."""

    word: int
    file: Path


INTRO_LINES = [
    "The API returns structured JSON errors;",
    "so clients can parse them directly.",
]
FLAGS_LINES = [
    "Errors are JSON only; --plain-errors is gone",
    "and the runbook moved into the repo.",
]


def record(transcript: list[dict[str, Any]], event: dict[str, Any]) -> None:
    """Append one event to the transcript."""
    transcript.append(event)


def buffer_lines(d: Path) -> list[str]:
    """Return the live buffer as lines (trailing newline piece dropped)."""
    lines = core.read_buffer(d).split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return lines


def wait_request(d: Path, after: int = 0, timeout: float = 60.0) -> dict[str, Any]:
    """Block until the human's next mark-and-ask request shows up."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        for note in core.notifications(d, after):
            if note.get("kind") == "human_request":
                return note
        time.sleep(0.1)
    raise SystemExit(f"no human_request after n={after} within {timeout}s")


class AgentSession:
    """Protocol handle for the scripted agent: dir, transcript, pacing."""

    def __init__(self, d: Path, transcript: list[dict[str, Any]]) -> None:
        """Bind the session dir and the transcript."""
        self.d = d
        self.transcript = transcript

    def _try(
        self,
        op: str,
        args: dict[str, Any],
        expect: dict[str, Any] | None,
        attempt: int,
    ) -> dict[str, Any] | None:
        """Attempt one submission; record protocol errors and return None."""
        try:
            return core.raise_on_reject(core.submit(self.d, op, args, expect=expect, timeout=10))
        except core.AtmError as exc:
            record(
                self.transcript,
                {
                    "op": op,
                    "interrupted": True,
                    "error": str(exc),
                    "attempt": attempt,
                },
            )
            return None

    def submit(
        self, op: str, args: dict[str, Any], *, expect: dict[str, Any] | None = None
    ) -> dict[str, Any]:
        """Submit one op, retrying stale_nonce with a fresh state read."""
        for attempt in range(1, 6):
            expect = None if attempt > 1 else expect
            resp = self._try(op, args, expect, attempt)
            if resp is not None:
                return resp
            time.sleep(0.1)
        raise SystemExit(f"giving up on {op}")

    def rewrite_section(
        self,
        start: int,
        count: int,
        new_lines: list[str],
        note: str,
        pause: Pause | None = None,
    ) -> None:
        """Announce a region, clear its lines, type the replacement live."""
        self.submit("region", {"line": start, "count": count, "text": note})
        for _ in range(count):
            self.submit("delete_line", {"line": start})
        # re-declare over exactly the lines about to be typed, so the
        # highlight tracks the section instead of drifting with the deletes
        self.submit("region", {"line": start, "count": len(new_lines), "text": note})
        self.submit("move", {"line": start, "col": 0})
        # every line's last word carries a newline, so the replacement is
        # typed across lines and ends with a fresh separator line below
        payloads: list[str] = []
        for line in new_lines:
            words = line.split(" ")
            for j, word in enumerate(words):
                suffix = "\n" if j == len(words) - 1 else " "
                payloads.append(word + suffix)
        for i, payload in enumerate(payloads, 1):
            expect = None
            if pause is not None and i == pause.word:
                state = core.load_state(self.d)
                while not pause.file.exists():
                    time.sleep(0.05)
                expect = {"nonce": state["nonce"], "seq": int(state["last_seq"]) + 1}
            resp = self.submit("insert", {"text": payload}, expect=expect)
            record(
                self.transcript,
                {"word": i, "ok": True, "revision": resp["revision"]},
            )
            time.sleep(0.06)


def handle_request(
    s: AgentSession,
    req: dict[str, Any],
    new_lines: list[str],
    note: str,
    pause: Pause | None = None,
) -> None:
    """Rewrite the section the human marked in their request."""
    start, end = req["selection"][0], req["selection"][2]
    record(
        s.transcript,
        {"request": req["prompt"], "lines": [start, end]},
    )
    s.rewrite_section(start, end - start + 1, new_lines, note, pause)


ASK_ANSWER = [
    "answer (nothing edited -- you asked, so I reply here)",
    "",
    '"--plain-errors" appears in this buffer only here:',
    '  ## Flags, line 10 -> "The --plain-errors flag is gone"',
    "",
    'Everything else now says "structured JSON errors".',
    "The runbook moved into the repo.",
]


def scenario_ask(d: Path, transcript: list[dict[str, Any]]) -> int:
    """Serve two edit requests, then answer a question in a scratch split."""
    s = AgentSession(d, transcript)

    req1 = wait_request(d)
    handle_request(s, req1, INTRO_LINES, "tightening the intro")

    req2 = wait_request(d, after=req1["n"])
    handle_request(s, req2, FLAGS_LINES, "updating flags")
    s.submit("region", {"line": 0})

    # a question, not an edit request: the agent answers instead of typing
    req3 = wait_request(d, after=req2["n"])
    record(s.transcript, {"question": req3["prompt"]})
    s.submit("scratch", {"text": "\n".join(ASK_ANSWER), "style": "bottom"})

    interrupted = sum(1 for t in transcript if t.get("interrupted"))
    return len([t for t in transcript if "request" in t or "question" in t]), interrupted


def scenario_interrupt(d: Path, transcript: list[dict[str, Any]], pause: Pause) -> tuple[int, int]:
    """Rewrite one section; the human intrudes into the active line."""
    s = AgentSession(d, transcript)
    req = wait_request(d)
    handle_request(s, req, INTRO_LINES, "tightening the intro", pause)
    s.submit("region", {"line": 0})
    interrupted = sum(1 for t in transcript if t.get("interrupted"))
    return 1, interrupted


def main(argv: list[str] | None = None) -> int:
    """Run the scripted showcase agent."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scenario", choices=["ask", "interrupt"], required=True)
    parser.add_argument("--dir", type=Path, default=None, help="session dir override")
    parser.add_argument(
        "--wait-file",
        type=Path,
        default=None,
        help="interruption choreography: hold the pause word until this exists",
    )
    parser.add_argument("--out", type=Path, default=None, help="write JSONL transcript here")
    args = parser.parse_args(argv)

    d = core.find_dir(args.dir)
    transcript: list[dict[str, Any]] = []
    if args.scenario == "ask":
        requests, interrupted = scenario_ask(d, transcript)
    else:
        if args.wait_file is None:
            raise SystemExit("--scenario interrupt requires --wait-file")
        pause = Pause(word=6, file=args.wait_file)
        requests, interrupted = scenario_interrupt(d, transcript, pause)

    if args.out:
        args.out.write_text("".join(json.dumps(t) + "\n" for t in transcript), encoding="utf-8")
    print(
        json.dumps(
            {
                "ok": True,
                "requests": requests,
                "interrupted_recovered": interrupted,
            }
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
