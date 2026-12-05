#!/usr/bin/env bash
# Record the README showcase gif: you mark a section and ask via
# :AgentTypeAsk, the agent answers with a plan scratch (copen-style bottom
# split), declares its working region and rewrites the multi-line section
# live — while you already mark and ask the next change.
# Result: demo/recording.gif
set -uo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

CONTAINER=atm-rec
STATE="$REPO/tmp/rec-state"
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
sleep 0.3
keys Escape
sleep 0.35
type_chunks ':AgentTypeAsk ' 'rewrite the ' 'intro tighter, ' 'keep it factual'
keys Enter
keys gg
sleep 0.4

echo "== agent: plan scratch, region, live multi-line rewrite =="
python3 demo/record_agent.py --scenario ask --dir "$STATE" \
  --out tmp/rec-transcript.jsonl >tmp/rec-agent.out 2>&1 &
AGENT=$!

wait_inserts 5
sleep 0.8

echo "== you already move on: mark Flags and ask the next change =="
PARA2="$(buffer_line_of 'The legacy flag')"
keys ":$PARA2"
keys Enter
sleep 0.35
keys V
sleep 0.3
keys j
sleep 0.3
keys Escape
sleep 0.3
type_chunks ':AgentTypeAsk ' 'update flags: ' 'json errors only, ' 'drop the legacy flag'
keys Enter
keys gg

wait "$AGENT" || {
  echo "scripted agent failed:" >&2
  cat tmp/rec-agent.out >&2
  exit 1
}
grep -q '"requests": 2' tmp/rec-agent.out || {
  echo "agent did not serve both requests:" >&2
  cat tmp/rec-agent.out >&2
  exit 1
}

echo "== both sections rewritten; stopping the recorder =="
sleep 0.5
rec_finish demo/recording.gif
echo "RECORDING-DONE"
