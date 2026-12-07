#!/usr/bin/env bash
# Record the interruption showcase gif (kept out of the README on purpose):
# the agent is typing a rewrite and you type INTO the text it is writing.
# nvim stops the write and undoes it (your words stay), the @agent marker
# turns red ("interrupted"), the agent's call fails, and it re-reads and
# writes again.
# Result: demo/interruption.gif
set -uo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

CONTAINER=atm-rec2
STATE="$REPO/tmp/rec-int-state"
# shellcheck disable=SC1091
source demo/record_lib.sh

echo "== starting nvim (tmux 100x30 inside the sandbox container) =="
rec_start demo/RECORDING.md 100 30
rec_session
sleep 0.6

echo "== you: mark the Intro section and ask =="
keys ':5'
keys Enter
sleep 0.35
keys V
sleep 0.3
keys j
sleep 0.25
keys j
keys Escape
sleep 0.35
type_chunks ':AgentTypeAsk ' 'rewrite the intro ' 'as one tight sentence'
keys Enter
keys gg
sleep 0.4

echo "== the agent starts rewriting the section =="
python3 demo/record_agent.py --scenario interrupt --dir "$STATE" \
  --started "$STATE/started" \
  --out tmp/rec-int-transcript.jsonl >tmp/rec-int-agent.out 2>&1 &
AGENT=$!

wait_file "$STATE/started"
sleep 1.8

echo "== you type INTO the text the agent is writing =="
keys ':5'
keys Enter
sleep 0.25
keys '0'
keys 'f '
keys 'i'
sleep 0.2
type_chunks 'hold on: keep it factual — '
keys Escape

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
sleep 0.8
rec_finish demo/interruption.gif
echo "INTERRUPTION-RECORDING-DONE"
