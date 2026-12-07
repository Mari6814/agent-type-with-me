#!/usr/bin/env python3
"""Scripted agent for the showcase recordings (run by demo/record*.sh).

Both scenarios use only what a real agent has: python/atm_core, the code
behind bin/atm.

- comment: the human types a comment on the intro; the agent replaces the
  comment and the paragraph with the rewrite, typed live, with a note. The
  human asks a question further down meanwhile; the agent answers with only
  a note in the status line, leaving the text alone.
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

ONE_SENTENCE = "The API returns structured JSON errors that clients parse directly.\n"

# what the human types in the comment scenario (demo/record.sh types the same)
COMMENT = "make this one sentence, errors are JSON now"
QUESTION = "is --plain-errors used anywhere else?"
INTRO = (
    "The service exposes a JSON API.\n"
    "Errors come back as plain text, so clients just guess\n"
    "what went wrong and move on."
)
REWRITE = "The service exposes a JSON API with structured JSON errors."
ANSWER_NOTE = "no, this is its only mention: safe to drop"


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


def wait_change(d: Path, text: str, timeout: float = 90.0) -> dict[str, Any]:
    """Block until an unhandled change holds `text` (the human finished typing it)."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        for ch in core.changes(d):
            if text in ch.get("text", ""):
                return ch
        time.sleep(0.1)
    raise SystemExit(f"no change with {text!r} within {timeout}s")


def scenario_comment(
    d: Path, transcript: list[dict[str, Any]], started: Path | None
) -> dict[str, Any]:
    """Answer a typed comment with an edit, and a typed question with a note."""
    wait_change(d, COMMENT)
    time.sleep(0.8)  # a real agent reads before it writes
    if started is not None:
        started.touch()
    resp = core.push(
        d,
        COMMENT + "\n" + INTRO,
        REWRITE,
        extra={"note": "rewrote the intro as one sentence"},
        timeout=60,
    )
    transcript.append({"comment": COMMENT, "revision": resp["revision"]})

    question = wait_change(d, QUESTION)
    time.sleep(1.2)
    core.handled(d, change=question["id"], note=ANSWER_NOTE)
    transcript.append({"question": QUESTION, "answer": ANSWER_NOTE})
    return {"ok": True, "comments": 2, "interrupted": 0}


def scenario_interrupt(d: Path, transcript: list[dict[str, Any]], started: Path) -> dict[str, Any]:
    """Rewrite a section; the human types into the text being written."""
    agent = Agent(d, transcript, started)
    req = agent.wait_request()
    original = req["region"]["text"]

    started.touch()
    try:
        core.push(d, original, ONE_SENTENCE, extra={"request": req["id"]}, timeout=30)
    except core.AtmError as exc:
        if "interrupted_by_human" not in str(exc):
            raise
        transcript.append({"request": req["id"], "interrupted": True, "error": str(exc)})
    else:
        raise SystemExit("the human did not type into the agent's text")

    # the write was undone and the human's words stayed: the recovery is to
    # re-read the paragraph as it is now and write again
    time.sleep(3.0)  # let the human finish typing
    transcript.append(
        {"request": req["id"], "prompt": req["prompt"], "reread": core.load_state(d)["revision"]}
    )
    agent.started = None
    for _attempt in range(10):
        # re-read: the paragraph now holds the human's words as well
        state = core.load_state(d)
        text = core.read_buffer(d, core.buffers_of(state)[0]["nr"])
        start = text.index("## Intro\n\n") + len("## Intro\n\n")
        current = text[start : text.index("\n## Flags", start)]
        try:
            resp = agent.rewrite(req, current, ONE_SENTENCE)
            break
        except core.AtmError as exc:
            if "stale_" not in str(exc):
                raise
            time.sleep(0.5)  # the human is still typing: read again, retry
    else:
        raise SystemExit("could not finish the rewrite")
    return {"ok": True, "requests": 1, "interrupted": 1, "revision": resp["revision"]}


def main(argv: list[str] | None = None) -> int:
    """Run the scripted showcase agent."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scenario", choices=["comment", "interrupt"], required=True)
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
    if args.scenario == "comment":
        summary = scenario_comment(d, transcript, args.started)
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
