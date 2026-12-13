#!/usr/bin/env bash
# Record the interruption showcase gif (kept out of the README on purpose):
# the agent is typing a rewrite and you type INTO the text it is writing.
# nvim stops the write and undoes it (your words stay), the A gutter on
# the claimed region turns red, the agent's call fails, and it re-reads
# and writes again.
# Result: demo/interruption.gif
set -uo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

CONTAINER=atm-rec2
STATE="$REPO/tmp/rec-int-state"
# shellcheck disable=SC1091
source demo/record_lib.sh

echo "== starting nvim (tmux 84x22 inside the sandbox container) =="
rec_start demo/RECORDING.md 84 22
rec_session
sleep 0.8

echo "== you: mark the Intro paragraph and send it with :'<,'>AgentType =="
caption "you: mark the paragraph, send it with :'<,'>AgentType"
keys ':5'
keys Enter
sleep 0.4
keys V
sleep 0.3
keys j
sleep 0.3
keys j
sleep 0.4
keys ':'
type_slow "AgentType rewrite as one sentence"
keys Enter
sleep 0.4

echo "== the agent starts rewriting the paragraph =="
caption "agent: rewrites the marked text, typing live"
python3 demo/record_agent.py --scenario interrupt --dir "$STATE" \
  --started "$STATE/started" \
  --out tmp/rec-int-transcript.jsonl >tmp/rec-int-agent.out 2>&1 &
AGENT=$!

wait_file "$STATE/started"
sleep 2.5

echo "== you type INTO the text the agent is writing =="
caption "you: type inside the agent's text: its write stops and is undone"
keys ':5'
keys Enter
sleep 0.3
keys '0'
keys 'f '
keys 'i'
sleep 0.2
type_slow " (keep it factual)"
keys Escape
caption "agent: interrupted (red): its write is undone, your words stay"
sleep 2.2
caption "agent: re-reads the paragraph, your words included, and writes again"

wait "$AGENT" || {
  echo "scripted agent failed:" >&2
  cat tmp/rec-int-agent.out >&2
  exit 1
}
grep -q '"interrupted": 1' tmp/rec-int-agent.out || {
  echo "no interruption was recorded:" >&2
  cat tmp/rec-int-transcript.jsonl >&2
  exit 1
}

echo "== the write was undone, the agent re-read and finished; stopping the recorder =="
sleep 2.5
rec_finish demo/interruption.gif
echo "INTERRUPTION-RECORDING-DONE"
