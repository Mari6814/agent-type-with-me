#!/usr/bin/env bash
# Record the README showcase gif: you mark a section and ask with
# :AgentTypeAsk; the agent answers with ONE text-anchored write (the marked
# text is replaced at once, the replacement is typed live) — while you
# already mark and ask the next change. A question is answered by typing
# the answer into the buffer, right below the marked paragraph.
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
keys Escape
sleep 0.35
type_chunks ':AgentTypeAsk ' 'rewrite the ' 'intro tighter, ' 'keep it factual'
keys Enter
keys gg
sleep 0.4

echo "== the agent reads the request and types the replacement =="
python3 demo/record_agent.py --scenario ask --dir "$STATE" --started "$STATE/started" \
  --out tmp/rec-transcript.jsonl >tmp/rec-agent.out 2>&1 &
AGENT=$!

# let the first write finish: the line numbers below depend on it
wait_file "$STATE/started"
wait_writes 1
sleep 0.6

echo "== you move on: mark the Flags section and ask the next change =="
PARA2="$(buffer_line_of 'The legacy flag')"
keys ":$PARA2"
keys Enter
sleep 0.35
keys V
sleep 0.3
keys j
keys Escape
sleep 0.3
type_chunks ':AgentTypeAsk ' 'update flags: ' 'json errors only, ' 'drop the legacy flag'
keys Enter
keys gg

echo "== both edits land; then you ask a QUESTION (no edit expected) =="
wait_writes 2
sleep 0.5
PARA3="$(buffer_line_of 'plain-errors is gone')"
keys ":$PARA3"
keys Enter
sleep 0.35
keys V
sleep 0.3
keys Escape
sleep 0.3
type_chunks ':AgentTypeAsk ' 'where else is ' 'the --plain-errors ' 'flag referenced?'
keys Enter
keys gg

wait "$AGENT" || {
  echo "scripted agent failed:" >&2
  cat tmp/rec-agent.out >&2
  exit 1
}
grep -q '"requests": 3' tmp/rec-agent.out || {
  echo "agent did not serve all three requests:" >&2
  cat tmp/rec-agent.out >&2
  exit 1
}

echo "== edits landed; the question was answered in the text itself =="
sleep 0.5
rec_finish demo/recording.gif
echo "RECORDING-DONE"
