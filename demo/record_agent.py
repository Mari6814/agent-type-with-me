#!/usr/bin/env python3
"""Scripted agent for the showcase recordings (run by demo/record*.sh).

Both scenarios use only what a real agent has: python/atm_core, the code
behind bin/atm.

- ask: serve mark-and-ask requests in order. An edit request is answered
  with one push scoped to the request (its marked text is the `expect`, the
  replacement is typed live); a question is answered by typing the answer
  into the buffer, right below the marked paragraph.
- interrupt: start a rewrite and touch --started so the human can type INTO
  the text being written. That call fails with interrupted_by_human and the
  write is undone; re-read, then finish the rewrite on the text that is
  there now.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path
from typing import Any

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "python"))

import atm_core as core  # noqa: E402

INTRO = "The API returns structured JSON errors;\nso clients can parse them directly.\n"
FLAGS = "Errors are JSON only; --plain-errors is gone\nand the runbook moved into the repo.\n"
ONE_SENTENCE = "The API returns structured JSON errors that clients parse directly.\n"

ASK_ANSWER = (
    "answer: nowhere else — this buffer was the last mention of the flag,\n"
    "and the runbook note moved into the repo, so it is fully gone.\n"
)


class Agent:
    """Protocol handle for the scripted agent: session dir + transcript."""

    def __init__(self, d: Path, transcript: list[dict[str, Any]], started: Path | None) -> None:
        """Bind the session dir, the transcript and the optional start marker."""
        self.d = d
        self.transcript = transcript
        self.started = started

    def seen_ids(self) -> set[int]:
        """Ids of the requests this agent already handled."""
        return {t["request"] for t in self.transcript if "request" in t}

    def wait_request(self, timeout: float = 60.0) -> dict[str, Any]:
        """Block until an open request shows up that was not handled yet."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            seen = self.seen_ids()
            for req in core.requests(self.d):
                if req["id"] not in seen:
                    return req
            time.sleep(0.1)
        raise SystemExit(f"no new request within {timeout}s")

    def rewrite(self, req: dict[str, Any], expect: str, text: str) -> dict[str, Any]:
        """Push `text` in place of `expect`, scoped to the request."""
        if self.started is not None:
            self.started.touch()
        resp = core.push(self.d, expect, text, extra={"request": req["id"]}, timeout=30)
        self.transcript.append(
            {"request": req["id"], "prompt": req["prompt"], "revision": resp["revision"]}
        )
        return resp


def scenario_ask(d: Path, transcript: list[dict[str, Any]], started: Path | None) -> dict[str, Any]:
    """Serve two edit requests, then answer a question in the text itself."""
    agent = Agent(d, transcript, started)

    req = agent.wait_request()
    agent.rewrite(req, req["region"]["text"], INTRO)

    req = agent.wait_request()
    agent.rewrite(req, req["region"]["text"], FLAGS)

    req = agent.wait_request()
    transcript.append({"request": req["id"], "question": req["prompt"]})
    # the answer is typed right below the marked paragraph: replies live in
    # the buffer, like any other edit
    core.push(
        d,
        FLAGS,
        FLAGS + "\n" + ASK_ANSWER,
        extra={"note": "answering in the text"},
        timeout=30,
    )
    return {"ok": True, "requests": 3, "interrupted": 0}


def scenario_interrupt(d: Path, transcript: list[dict[str, Any]], started: Path) -> dict[str, Any]:
    """Rewrite a section; the human types into the text being written."""
    agent = Agent(d, transcript, started)
    req = agent.wait_request()
    original = req["region"]["text"]

    started.touch()
    try:
        core.push(d, original, ONE_SENTENCE * 3, extra={"request": req["id"]}, timeout=30)
    except core.AtmError as exc:
        if "interrupted_by_human" not in str(exc):
            raise
        transcript.append({"request": req["id"], "interrupted": True, "error": str(exc)})
    else:
        raise SystemExit("the human did not type into the agent's text")

    # the write was undone, so the quoted text is back in the buffer: the
    # recovery is to re-read and write the same thing again (the human's
    # line stays below, the agent keeps working)
    time.sleep(1.0)
    transcript.append(
        {"request": req["id"], "prompt": req["prompt"], "reread": core.load_state(d)["revision"]}
    )
    agent.started = None
    resp = agent.rewrite(req, original, ONE_SENTENCE * 3)
    return {"ok": True, "requests": 1, "interrupted": 1, "revision": resp["revision"]}


def main(argv: list[str] | None = None) -> int:
    """Run the scripted showcase agent."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scenario", choices=["ask", "interrupt"], required=True)
    parser.add_argument("--dir", type=Path, default=None, help="session dir override")
    parser.add_argument(
        "--started",
        type=Path,
        default=None,
        help="touch this file right before a write starts (recording choreography)",
    )
    parser.add_argument("--out", type=Path, default=None, help="write JSONL transcript here")
    args = parser.parse_args(argv)

    d = core.find_dir(args.dir)
    transcript: list[dict[str, Any]] = []
    if args.scenario == "ask":
        summary = scenario_ask(d, transcript, args.started)
    else:
        if args.started is None:
            raise SystemExit("--scenario interrupt requires --started")
        summary = scenario_interrupt(d, transcript, args.started)

    if args.out:
        args.out.write_text("".join(json.dumps(t) + "\n" for t in transcript), encoding="utf-8")
    print(json.dumps(summary))
    return 0


if __name__ == "__main__":
    sys.exit(main())
