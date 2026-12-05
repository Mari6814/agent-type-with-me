#!/usr/bin/env python3
"""Deterministic fake agent for the integration tests.

Drive the exact tool surface a real agent window would use (python/atm_core,
the same code behind bin/atm and bin/atm-mcp): read the live buffer, move
the agent caret, type a sentence word by word, and demonstrate the
interruption protocol — when the human edits mid-stream, the next submit
fails with stale_nonce and the agent must re-read state before continuing.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

REPO = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(REPO / "python"))

import atm_core as core


@dataclass(frozen=True)
class PauseHandshake:
    """Files coordinating the deliberate interruption with the test driver.

    wait_file:    the fake agent blocks until this appears, then submits.
    pause_marker: touched once the pre-edit state snapshot has been read,
                  so the driver knows the next submit is doomed to fail.
    """

    wait_file: Path
    pause_marker: Path | None = None


def record(transcript: list[dict[str, Any]], event: dict[str, Any]) -> None:
    """Append one event to the agent's JSONL transcript."""
    transcript.append(event)


def goto_end_of_line(d: Path, transcript: list[dict[str, Any]], line_no: int) -> None:
    """Move the agent caret to the end of a line, recording the op."""
    lines = core.read_buffer(d).split("\n")
    line = lines[line_no - 1]
    resp = core.raise_on_reject(
        core.submit(d, "move", {"line": line_no, "col": len(line.encode())})
    )
    record(
        transcript,
        {
            "word": 0,
            "op": "move",
            "ok": True,
            "revision": resp["revision"],
            "nonce": resp["nonce"],
        },
    )


def type_plain(d: Path, transcript: list[dict[str, Any]], index: int, payload: str) -> None:
    """Submit one word the normal way; an unexpected failure aborts."""
    resp = core.raise_on_reject(core.submit(d, "insert", {"text": payload}, timeout=5))
    record(
        transcript,
        {
            "word": index,
            "text": payload,
            "ok": True,
            "revision": resp["revision"],
            "nonce": resp["nonce"],
        },
    )


def type_with_interruption(
    d: Path,
    transcript: list[dict[str, Any]],
    index: int,
    payload: str,
    handshake: PauseHandshake,
) -> None:
    """Type one word that the human deliberately interrupts.

    Reads state BEFORE waiting (and drops `pause_marker` once it has done
    so), so the first submit after the human edit must come back as a
    failed tool call (stale_nonce). Recovery is the protocol-mandated loop:
    re-read state, submit again, repeat a few times if the human is still
    typing.
    """
    state = core.load_state(d)
    if handshake.pause_marker is not None:
        handshake.pause_marker.touch()
    while not handshake.wait_file.exists():
        time.sleep(0.02)
    last_error: Exception | None = None
    for attempt in range(1, 5):
        try:
            if attempt == 1:
                # the doomed submit: nonce captured before the human edit
                expect: dict[str, Any] | None = {
                    "nonce": state["nonce"],
                    "seq": int(state["last_seq"]) + 1,
                }
            else:
                # protocol-mandated recovery: fresh read inside submit
                expect = None
            resp = core.submit(d, "insert", {"text": payload}, expect=expect, timeout=5)
            core.raise_on_reject(resp)
        except core.AtmError as exc:
            last_error = exc
            record(
                transcript,
                {
                    "word": index,
                    "text": payload,
                    "interrupted": True,
                    "error": str(exc),
                    "attempt": attempt,
                },
            )
            state = core.load_state(d)
            time.sleep(0.05)
            continue
        record(
            transcript,
            {
                "word": index,
                "text": payload,
                "retried": True,
                "revision": resp["revision"],
                "nonce": resp["nonce"],
                "attempts": attempt,
            },
        )
        return
    raise SystemExit(f"could not apply word {index} after retries: {last_error}")


def build_parser() -> argparse.ArgumentParser:
    """Build the fake agent's argument parser."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sentence", required=True, help="words to type, space separated")
    parser.add_argument("--dir", type=Path, default=None, help="session dir override")
    parser.add_argument(
        "--goto-line",
        type=int,
        default=None,
        help="move the agent caret to the end of this line first",
    )
    parser.add_argument("--delay-ms", type=int, default=150, help="pause between words")
    parser.add_argument(
        "--pause-before-word",
        type=int,
        default=None,
        help="1-based word index to pause before (requires --wait-file)",
    )
    parser.add_argument(
        "--wait-file",
        type=Path,
        default=None,
        help="while paused, block until this file exists",
    )
    parser.add_argument(
        "--pause-marker",
        type=Path,
        default=None,
        help="touch this file once the pre-edit state has been captured",
    )
    parser.add_argument("--out", type=Path, default=None, help="write JSONL transcript here")
    return parser


def main(argv: list[str] | None = None) -> int:
    """Type the sentence word by word, optionally pausing for a human edit."""
    args = build_parser().parse_args(argv)
    if args.pause_before_word is not None and args.wait_file is None:
        raise SystemExit("--pause-before-word requires --wait-file")

    d = core.find_dir(args.dir)
    transcript: list[dict[str, Any]] = []
    if args.goto_line:
        goto_end_of_line(d, transcript, args.goto_line)

    for i, word in enumerate(args.sentence.split(" "), 1):
        payload = word + (" " if i < len(args.sentence.split(" ")) else "")
        if args.pause_before_word == i:
            type_with_interruption(
                d,
                transcript,
                i,
                payload,
                PauseHandshake(wait_file=args.wait_file, pause_marker=args.pause_marker),
            )
        else:
            type_plain(d, transcript, i, payload)
        if args.delay_ms:
            time.sleep(args.delay_ms / 1000.0)

    if args.out:
        args.out.write_text("".join(json.dumps(t) + "\n" for t in transcript), encoding="utf-8")
    nonces = [t["nonce"] for t in transcript if t.get("nonce")]
    print(
        json.dumps(
            {
                "ok": True,
                "words": len(args.sentence.split(" ")),
                "distinct_nonces": len(set(nonces)) == len(nonces),
            }
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
