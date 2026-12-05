#!/usr/bin/env bash
# Record the interruption showcase gif (kept out of the README on purpose):
# the agent types into its declared section, you type INTO THE SAME LINE,
# the @agent marker turns red ("interrupted"), the agent's in-flight word
# fails with stale_nonce and it recovers by re-reading the buffer.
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
sleep 0.3
keys Escape
sleep 0.35
type_chunks ':AgentTypeAsk ' 'rewrite the intro ' 'as one tight sentence'
keys Enter
keys gg
sleep 0.4

echo "== agent starts rewriting the section =="
python3 demo/record_agent.py --scenario interrupt --dir "$STATE" \
  --wait-file "$STATE/human_done" \
  --out tmp/rec-int-transcript.jsonl >tmp/rec-int-agent.out 2>&1 &
AGENT=$!

wait_inserts 4
sleep 0.6

echo "== you type INTO the agent's line =="
keys ':5'
keys Enter
sleep 0.25
keys A
sleep 0.2
type_chunks ' — hold on, ' 'keep it factual'
keys Escape

touch "$STATE/human_done"

wait "$AGENT" || {
  echo "scripted agent failed:" >&2
  cat tmp/rec-int-agent.out >&2
  exit 1
}
grep -q '"interrupted": true' tmp/rec-int-transcript.jsonl || {
  echo "no interruption was recorded:" >&2
  cat tmp/rec-int-transcript.jsonl >&2
  exit 1
}

echo "== agent recovered and finished; stopping the recorder =="
sleep 0.5
rec_finish demo/interruption.gif
echo "INTERRUPTION-RECORDING-DONE"
