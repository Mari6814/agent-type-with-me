#!/usr/bin/env bash
# Record the README showcase gif. You type a comment on the intro — no
# command, no marker — and the agent replaces it with the rewrite, typed
# live. While it types, you ask a question further down; the agent answers
# with only a comment in the status line. Both cursors are drawn: orange is
# you, green is the agent.
# Result: demo/recording.gif
set -uo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

CONTAINER=atm-rec
STATE="$REPO/tmp/rec-state"
# shellcheck disable=SC1091
source demo/record_lib.sh

COMMENT="make this one sentence, errors are JSON now"
QUESTION="is --plain-errors used anywhere else?"

echo "== starting nvim (tmux 84x22 inside the sandbox container) =="
rec_start demo/RECORDING.md 84 22
rec_session
caption "you: :AgentType started the session — now just type"
sleep 1.5

echo "== you: type a comment on the intro =="
caption "you: type a comment right on the paragraph"
keys ':4'
keys Enter
sleep 0.5
keys o
type_slow "$COMMENT"
keys Escape
sleep 0.4

echo "== the agent rewrites; meanwhile you ask a question further down =="
caption "agent: replaces your comment and the paragraph, typing live"
python3 demo/record_agent.py --scenario comment --dir "$STATE" --started "$STATE/started" \
  --out tmp/rec-transcript.jsonl >tmp/rec-agent.out 2>&1 &
AGENT=$!
wait_file "$STATE/started"
sleep 1.6
caption "you: keep working while the agent types: ask a question below"
keys '/legacy'
keys Enter
sleep 0.4
keys O
type_slow "$QUESTION"
keys Escape

echo "== the agent answers the question with a comment in the status line =="
wait_writes 1
caption "agent: answers in the status line — the text stays as it is"
wait "$AGENT" || {
  echo "scripted agent failed:" >&2
  cat tmp/rec-agent.out >&2
  exit 1
}
grep -q '"comments": 2' tmp/rec-agent.out || {
  echo "agent did not answer both comments:" >&2
  cat tmp/rec-agent.out >&2
  exit 1
}
sleep 4
caption "you: delete your question; nothing was saved — :w stays yours"
keys dd
sleep 2
rec_finish demo/recording.gif
echo "RECORDING-DONE"
