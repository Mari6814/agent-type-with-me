#!/usr/bin/env bash
# End-to-end integration tests: real nvim in the docker sandbox on one side,
# the real agent CLI (bin/atm) on the other. The agent's calls are made
# directly, exactly as an agent window would make them.
#
# Run from anywhere:  tests/integration/run_tests.sh
set -uo pipefail

cd "$(dirname -- "${BASH_SOURCE[0]}")/../.." || exit 1
# shellcheck source=tests/integration/lib.sh
# shellcheck disable=SC1091
source tests/integration/lib.sh

ART="$REPO/tests/integration/artifacts"
rm -rf "$ART"
mkdir -p "$ART"
trap cleanup_containers EXIT

# field of a JSON document on stdin, by dotted path ("cursor.line", "region")
jf() {
  python3 -c '
import json, sys
cur = json.load(sys.stdin)
for part in sys.argv[1].split("."):
    cur = cur.get(part) if isinstance(cur, dict) else None
print(json.dumps(cur) if isinstance(cur, (dict, list)) else cur)
' "$1"
}

buffer() { atm cat README.md; } # the shared demo buffer, exact text
line() { buffer | sed -n "$1p"; }
now_ms() { python3 -c 'import time; print(time.monotonic_ns() // 1_000_000)'; }
saved_buffer() { # $1=container: what the human would have on disk after :w
  remote "$1" ':w! /state/saved.txt<CR>'
  sleep 0.4
  cat "$STATE/saved.txt"
}

# ---------------------------------------------------------------- iso layout
t_iso() {
  say "nvim file placement: XDG defaults, one-time config in temp"
  ALL_CONTAINERS+=("atm-iso")
  ATM_CONTAINER=atm-iso "$REPO/sandbox/nvim-docker" nvim --headless \
    -c 'lua print("CFG=" .. vim.fn.stdpath("config")); print("DATA=" .. vim.fn.stdpath("data")); print("STATE=" .. vim.fn.stdpath("state")); print("CACHE=" .. vim.fn.stdpath("cache"))' \
    -c 'lua print("ROOT=" .. require("agent_type").root)' \
    -c 'lua print("CLI=" .. tostring(vim.fn.filereadable(require("agent_type").root .. "/bin/atm")))' \
    -c 'lua print("KEY=" .. require("agent_type.util").session_key(require("agent_type.util").project_root("/workspace/sub/dir")))' \
    -c 'lua print("RTP=" .. tostring(vim.o.rtp:find("/workspace", 1, true) ~= nil and not vim.o.rtp:find("nvim%-plugin", 1, false)))' \
    -c 'lua print("BUFFERS=" .. #vim.api.nvim_list_bufs())' \
    -c 'qa!' >"$ART/iso.out" 2>&1
  local out
  out="$(cat "$ART/iso.out")"
  assert_contains "config is one-time, in temp" "CFG=/tmp/atmcfg" "$out"
  assert_contains "data at XDG default in container home" "DATA=/tmp/atm-home/.local/share/nvim" "$out"
  assert_contains "state at XDG default in container home" "STATE=/tmp/atm-home/.local/state/nvim" "$out"
  assert_contains "cache at XDG default in container home" "CACHE=/tmp/atm-home/.cache/nvim" "$out"
  assert_contains "the plugin is loaded from the repo root" "ROOT=/workspace" "$out"
  assert_contains "the agent CLI sits next to the plugin" "CLI=1" "$out"
  assert_contains "runtimepath holds the repo root, no nested plugin dir" "RTP=true" "$out"
  assert_eq "the launcher does not open a stray second file" "1" \
    "$(tr -d '\r' <"$ART/iso.out" | sed -n 's/^BUFFERS=//p')"
  local py_key lua_key
  py_key="$(python3 -c '
import hashlib, pathlib, sys
sys.path.insert(0, "python")
import atm_core as core
print(core.session_key(pathlib.Path("/workspace")))
')"
  lua_key="$(tr -d '\r' <"$ART/iso.out" | sed -n 's/^KEY=//p')"
  assert_eq "session key parity lua vs python (git root, sanitized name + sha8)" "$py_key" "$lua_key"
  assert_not_contains "no stray config in the repo" "CFG=/workspace" "$out"
}

# ------------------------------------------------------------------- session
t_start() {
  start_nvim atm-t2 demo/README.md -c 'AgentTypeStart' || return 1
  assert_eq "default mode is auto (no confirmation in the way)" "auto" "$(atm status --json | jget mode)"
  assert_eq "revision starts at 0" "0" "$(atm status --json | jget revision)"
  assert_eq "the open buffer is shared" "[1] /workspace/demo/README.md" "$(atm buffers)"
  if [ "$(buffer)" = "$(cat demo/README.md)" ]; then
    pass "atm cat is the exact buffer text (no file access)"
  else
    fail_test "atm cat differs from the file on disk"
  fi
  assert_contains "session_start notification" '"kind": "session_start"' "$(atm notifications)"
  assert_eq "agent briefing written" "yes" "$([ -f "$STATE/AGENT.md" ] && echo yes || echo no)"
  assert_contains "briefing names the host CLI" "$REPO/bin/atm" "$(cat "$STATE/AGENT.md")"
  assert_contains "briefing names the session dir" "$STATE" "$(cat "$STATE/AGENT.md")"
  assert_not_contains "briefing never talks about nonces" "nonce" "$(cat "$STATE/AGENT.md")"
  assert_contains "briefing teaches push" "push --expect" "$(cat "$STATE/AGENT.md")"
  assert_contains "briefing teaches listening" "wait" "$(cat "$STATE/AGENT.md")"
  assert_contains "briefing teaches unhandled changes" "atm handled" "$(cat "$STATE/AGENT.md")"
  assert_not_contains "briefing has no fixed comment style" "agent:" "$(cat "$STATE/AGENT.md")"
  assert_not_contains "briefing dropped the scratch panel" "scratch" "$(cat "$STATE/AGENT.md")"
  assert_eq "changes ledger starts empty" "" "$(atm changes)"
  stop_nvim atm-t2
}

# ------------------------------------------------------------- text-anchored
t_push() {
  start_nvim atm-t3 demo/README.md -c 'AgentTypeStart auto' || return 1
  atm push --expect "Hello from the human." --text "Hello from the agent." >"$ART/t3a.json" 2>&1
  assert_eq "push replaced the quoted text" "0" "$?"
  assert_eq "revision bumped once" "1" "$(atm status --json | jget revision)"
  assert_contains "new text in the buffer" "Hello from the agent." "$(buffer)"
  assert_not_contains "old text gone" "Hello from the human." "$(buffer)"
  assert_eq "response names the buffer" "README.md" "$(jf buffer.bufname <"$ART/t3a.json")"
  assert_eq "agent caret sits behind the typed text" "1,21" \
    "$(atm status --json | python3 -c 'import json,sys; c=json.load(sys.stdin)["caret"]; print(c["buf"], c["col"], sep=",")')"

  atm type " More words." >"$ART/t3b.json" 2>&1
  assert_eq "type continues where the push ended" "0" "$?"
  assert_contains "typed words follow the pushed text" "Hello from the agent. More words." "$(buffer)"

  # a push with empty text removes text (an answered agent: line)
  atm push --expect $'- The agent types word by word, or submits small diffs.\n' --text "" \
    >"$ART/t3c.json" 2>&1
  assert_eq "empty text deletes the quoted text" "0" "$?"
  assert_not_contains "deleted line is gone" "submits small diffs" "$(buffer)"
  assert_eq "three writes, three revisions" "3" "$(atm status --json | jget revision)"
  assert_contains "audit log lists the writes" $'\tpush\t' "$(cat "$STATE/events.log")"
  assert_contains "audit log lists the typing" $'\ttype\t' "$(cat "$STATE/events.log")"
  stop_nvim atm-t3
}

t_stale() {
  start_nvim atm-t4 demo/README.md -c 'AgentTypeStart auto' || return 1
  atm push --expect "Hello from the world." --text "x" >"$ART/t4a.out" 2>&1
  assert_eq "text that is not in the buffer is refused" "1" "$?"
  assert_contains "refusal names stale_text" "stale_text" "$(cat "$ART/t4a.out")"
  atm push --expect "the" --text "x" >"$ART/t4b.out" 2>&1
  assert_eq "ambiguous text is refused" "1" "$?"
  assert_contains "refusal names ambiguous_text and the count" "ambiguous_text" "$(cat "$ART/t4b.out")"
  assert_contains "refusal counts the occurrences" "appears" "$(cat "$ART/t4b.out")"
  atm push --expect "Hello from the human." --text "x" --request 99 >"$ART/t4c.out" 2>&1
  assert_eq "unknown request is refused" "1" "$?"
  assert_contains "refusal names no_such_request" "no_such_request" "$(cat "$ART/t4c.out")"
  atm push --expect "" --text "x" >"$ART/t4d.out" 2>&1
  assert_eq "empty expect is refused" "1" "$?"
  assert_contains "refusal names bad_arg_expect" "bad_arg_expect" "$(cat "$ART/t4d.out")"
  assert_eq "buffer untouched by refused pushes" "$(cat demo/README.md)" "$(buffer)"
  assert_eq "revision untouched by refused pushes" "0" "$(atm status --json | jget revision)"
  stop_nvim atm-t4
}

# ------------------------------------------------ interruption by content
t_interrupt() {
  start_nvim atm-t5 demo/README.md \
    -c 'lua vim.g.agent_type_typing_ms = 150; vim.g.agent_type_typing_cap_ms = 20000' \
    -c 'AgentTypeStart auto' || return 1

  # (a) the human types INSIDE the text the agent is writing
  atm push --expect "Hello from the human." --text "The agent is typing a long replacement." \
    --timeout 30 >"$ART/t5a.out" 2>&1 &
  local sub=$!
  wait_for "agent text visible while it is still typing" 100 bash -c \
    'bin/atm cat README.md | grep -q "agent is typing a"'
  remote atm-t5 ':13<CR>'
  remote atm-t5 '0'
  remote atm-t5 'f '
  remote atm-t5 'iX '
  remote atm-t5 '<Esc>'
  wait "$sub"
  assert_eq "mid-write interruption fails the tool call" "1" "$?"
  assert_contains "failure names the interruption" "interrupted_by_human" "$(cat "$ART/t5a.out")"
  assert_contains "failure says the write was undone" "undone" "$(cat "$ART/t5a.out")"
  assert_contains "the replaced text is back" "Hello from the human." "$(line 13)"
  assert_not_contains "agent text removed" "agent is typing" "$(line 13)"
  assert_contains "the human's keystrokes stay" "X " "$(line 13)"
  assert_eq "the interrupted marker is shown" "True" "$(atm status --json | jget interrupted)"
  assert_contains "interruption recorded in the audit log" $'\tinterrupt\t' "$(cat "$STATE/events.log")"

  # (b) typing BEFORE the agent's text (same line) does not interrupt it
  atm push --expect "submits small diffs." --text "applies paragraph-sized replacements." \
    --timeout 30 >"$ART/t5b.out" 2>&1 &
  sub=$!
  wait_for "second write visible" 100 bash -c 'bin/atm cat README.md | grep -q "applies paragraph"'
  remote atm-t5 ':7<CR>'
  remote atm-t5 '0'
  remote atm-t5 'iNOTE '
  remote atm-t5 '<Esc>'
  wait "$sub"
  assert_eq "typing before the agent's text does not interrupt" "0" "$?"
  assert_contains "agent text landed" "applies paragraph-sized replacements." "$(line 7)"
  assert_contains "human text before it survived" "NOTE - The agent types word by word, or" "$(line 7)"
  assert_eq "interrupted marker cleared by the next write" "False" \
    "$(atm status --json | jget interrupted)"
  assert_contains "resume recorded in the audit log" $'\tresume\t' "$(cat "$STATE/events.log")"

  # buffered notifications: a burst of keystrokes => ONE human_edit notice
  wait_for "human_edit notification flushed" 100 sh -c \
    'bin/atm notifications | grep -q "\"kind\": \"human_edit\""'
  assert_contains "human edit is in the audit log" "human_edit" "$(cat "$STATE/events.log")"
  stop_nvim atm-t5
}

# ---------------------------------------------- talking by typing in a buffer
t_changes() {
  start_nvim atm-t6 demo/README.md -c 'AgentTypeStart' || return 1
  # a typed comment — no marker, no fixed style — becomes an unhandled change
  remote atm-t6 ':1<CR>'
  remote atm-t6 'o'
  remote atm-t6 'can you tighten this intro?'
  remote atm-t6 '<Esc>'
  wait_for "a typed line becomes an unhandled change" 100 bash -c \
    'bin/atm changes | grep -q "tighten this intro"'
  local change
  change="$(atm changes | head -1)"
  assert_eq "change carries the text" "can you tighten this intro?" "$(printf '%s' "$change" | jf text)"
  assert_eq "change is open" "True" "$(printf '%s' "$change" | jf open)"
  assert_contains "change carries the buffer" "README.md" "$change"
  assert_eq "state counts unhandled changes" "1" "$(atm status --json | jget changes_open)"
  assert_eq "no request was created (no fixed style needed)" "0" "$(atm requests | grep -c . || true)"
  assert_contains "human_edit event references the change" '"change":' "$(atm notifications)"

  # typing more in the same line MERGES, it does not stack a second change
  remote atm-t6 'A'
  remote atm-t6 ' and make it sing'
  remote atm-t6 '<Esc>'
  wait_for "the merged change carries the full text" 100 bash -c \
    'bin/atm changes | grep -q "make it sing"'
  assert_eq "still one open change (merged)" "1" "$(atm changes | grep -c . || true)"

  # the agent answers by replacing the changed text: that handles it
  atm push --expect "can you tighten this intro? and make it sing" \
    --text "The demo document that shows live agent collaboration." \
    --note "tightening the intro" >"$ART/t6a.out" 2>&1
  assert_eq "push replaced the comment" "0" "$?"
  assert_contains "new text in the buffer" "live agent collaboration" "$(buffer)"
  assert_not_contains "comment gone" "tighten this intro" "$(buffer)"
  assert_eq "replacing the changed text handled it" "0" "$(atm changes | grep -c . || true)"
  assert_eq "no unhandled changes left in state" "0" "$(atm status --json | jget changes_open)"
  assert_eq "handled change still listed with --all" "1" "$(atm changes --all | grep -c . || true)"
  assert_eq "handled change is closed" "False" "$(atm changes --all | head -1 | jf open)"
  assert_contains "the note was flashed" "tightening the intro" "$(atm status --json)"

  # an explicit handled: the agent read it, no action needed
  remote atm-t6 ':5<CR>'
  remote atm-t6 'o'
  remote atm-t6 'just a note, not for the agent'
  remote atm-t6 '<Esc>'
  wait_for "second change recorded" 100 bash -c \
    'bin/atm changes | grep -q "not for the agent"'
  local id
  id="$(atm changes | head -1 | jf id)"
  atm handled --id "$id" --note "seen, no action needed" >"$ART/t6b.out" 2>&1
  assert_eq "handled marks the change" "0" "$?"
  assert_eq "nothing unhandled left" "0" "$(atm changes | grep -c . || true)"
  assert_contains "handled note flashed" "seen, no action needed" "$(atm status --json)"
  assert_contains "handled does not touch the buffer" "just a note, not for the agent" "$(buffer)"
  stop_nvim atm-t6
}

# ------------------------------------------------------ :AgentTypeAsk
t_ask() {
  start_nvim atm-t7 demo/README.md -c 'AgentTypeStart auto' || return 1
  remote atm-t7 ':13<CR>'
  remote atm-t7 'V'
  remote atm-t7 '<Esc>'
  remote atm-t7 ':AgentTypeAsk tighten this<CR>'
  wait_for "ask recorded" 100 bash -c 'bin/atm requests | grep -q "tighten this"'
  local req
  req="$(atm requests | head -1)"
  assert_eq "ask source is command" "command" "$(printf '%s' "$req" | jf source)"
  assert_eq "ask carries the marked text" "Hello from the human." "$(printf '%s' "$req" | jf region.text)"
  assert_eq "ask carries the region" "13 0 13 21" \
    "$(printf '%s' "$req" | python3 -c 'import json,sys; r=json.load(sys.stdin)["region"]; print(r["line1"], r["col1"], r["line2"], r["col2"])')"
  stop_nvim atm-t7

  # without a mark the request carries where the cursor was
  start_nvim atm-t7b demo/README.md -c 'AgentTypeStart auto' || return 1
  remote atm-t7b ':5<CR>'
  remote atm-t7b ':AgentTypeAsk<CR>'
  wait_for "mark-less ask recorded" 100 bash -c 'bin/atm requests | grep -q "\"cursor\""'
  req="$(atm requests | head -1)"
  assert_eq "mark-less ask has no region" "None" "$(printf '%s' "$req" | jf region)"
  assert_eq "mark-less ask carries the cursor line number" "5" "$(printf '%s' "$req" | jf cursor.line)"
  assert_eq "mark-less ask carries the cursor line text" "## Notes" "$(printf '%s' "$req" | jf cursor.text)"
  assert_eq "mark-less ask has an empty prompt" "" "$(printf '%s' "$req" | jf prompt)"
  stop_nvim atm-t7b
}

# ------------------------------------------------------------- all buffers
t_buffers() {
  start_nvim atm-t8 demo/README.md -c 'set hidden' -c 'AgentTypeStart auto' || return 1
  remote atm-t8 ':e demo/RECORDING.md<CR>'
  wait_for "a buffer opened later is shared too" 100 bash -c 'bin/atm buffers | grep -q RECORDING'
  assert_eq "both buffers listed" "2" "$(atm buffers | grep -c .)"
  assert_eq "second buffer text readable by name" "# Project notes" "$(atm cat RECORDING.md | sed -n 1p)"
  assert_eq "buffer count in atm cat headers" "2" "$(atm cat | grep -c '^=== buffer')"
  assert_not_contains "untouched buffer is not modified" "(modified)" "$(atm buffers)"
  atm push --buffer RECORDING.md --expect "The service exposes a JSON API." \
    --text "The service exposes a JSON API, documented." >"$ART/t8a.out" 2>&1
  assert_eq "push into the buffer named by the agent" "0" "$?"
  assert_contains "second buffer changed" "documented." "$(atm cat RECORDING.md | sed -n 5p)"
  assert_not_contains "first buffer untouched" "documented." "$(atm cat README.md)"
  assert_contains "modified flag is published" "RECORDING.md (modified)" "$(atm buffers)"

  # default target: the buffer of the latest request
  remote atm-t8 ':b README.md<CR>'
  remote atm-t8 ':AgentTypeAsk look at this buffer<CR>'
  wait_for "request for the first buffer" 100 bash -c \
    'bin/atm requests | grep -q "look at this buffer"'
  atm push --expect "Hello from the human." --text "Hello from the agent." >"$ART/t8b.out" 2>&1
  assert_eq "push without --buffer goes to the buffer of the latest request" "0" "$?"
  assert_contains "landed in the first buffer" "Hello from the agent." "$(atm cat README.md)"

  atm push --buffer nope.md --expect "a" --text "b" >"$ART/t8c.out" 2>&1
  assert_eq "unknown buffer is refused" "1" "$?"
  assert_contains "refusal names the buffer" "no shared buffer" "$(cat "$ART/t8c.out")"

  remote atm-t8 ':b RECORDING.md<CR>'
  remote atm-t8 ':bd!<CR>'
  wait_for "a closed buffer stops being shared" 100 bash -c '! bin/atm buffers | grep -q RECORDING'
  stop_nvim atm-t8
}

# --------------------------------------------- requests close when answered
t_requests_close() {
  start_nvim atm-t9 demo/README.md -c 'AgentTypeStart' || return 1
  remote atm-t9 ':1<CR>'
  remote atm-t9 'V'
  remote atm-t9 '<Esc>'
  remote atm-t9 ':AgentTypeAsk add an exclamation to the title<CR>'
  wait_for "request recorded" 100 bash -c 'bin/atm requests | grep -q "exclamation"'
  assert_eq "the request id is its event number" "2" "$(atm requests | head -1 | jf id)"
  # answer the request: the write that replaces the marked text closes it
  atm push --expect "# agent-type-with-me demo document" \
    --text "# agent-type-with-me demo document!" >"$ART/t9a.out" 2>&1
  assert_eq "the write answers the marked request" "0" "$?"
  assert_contains "title changed" "demo document!" "$(line 1)"
  assert_eq "no open requests left" "0" "$(atm requests | grep -c . || true)"
  assert_eq "answered request still listed with --all" "1" "$(atm requests --all | grep -c .)"
  assert_eq "answered request is closed" "False" "$(atm requests --all | head -1 | jf open)"
  assert_eq "state counts open requests" "0" "$(atm status --json | jget requests_open)"
  stop_nvim atm-t9

  # --request scopes an otherwise ambiguous quote to the request's text
  start_nvim atm-t9b demo/RECORDING.md -c 'AgentTypeStart auto' || return 1
  remote atm-t9b ':5<CR>'
  remote atm-t9b 'V'
  remote atm-t9b '<Esc>'
  remote atm-t9b ':AgentTypeAsk rewrite the intro<CR>'
  wait_for "request with a marked region" 100 bash -c 'bin/atm requests | grep -q "rewrite the intro"'
  local id
  id="$(atm requests | head -1 | jf id)"
  atm push --expect "The" --text "A" >"$ART/t9b.out" 2>&1
  assert_eq "an ambiguous quote is refused without --request" "1" "$?"
  assert_contains "refusal names the ambiguity" "ambiguous_text" "$(cat "$ART/t9b.out")"
  atm push --request "$id" --expect "The" --text "A" >"$ART/t9c.out" 2>&1
  assert_eq "the same quote is unique inside the request" "0" "$?"
  assert_eq "scoped write landed in the marked line" "A service exposes a JSON API." \
    "$(atm cat RECORDING.md | sed -n 5p)"
  assert_contains "other occurrence untouched" "The legacy flag" "$(atm cat RECORDING.md)"
  assert_eq "the write answered the request" "0" "$(atm requests | grep -c . || true)"
  stop_nvim atm-t9b
}

# ------------------------------------------------------------- review prompt
t_review() {
  start_nvim atm-t10 demo/README.md -c 'AgentTypeStart review' || return 1
  assert_eq "review mode is opt-in" "review" "$(atm status --json | jget mode)"

  atm push --expect "Hello from the human." --text "reviewed" --timeout 30 >"$ART/t10a.out" 2>&1 &
  local sub=$!
  sleep 0.8
  if [ -f "$STATE/resp-000001.json" ]; then
    fail_test "write applied without human confirmation"
  else
    pass "write waits for the human (review mode)"
  fi
  remote atm-t10 'y'
  wait "$sub"
  assert_eq "accepted write exit code" "0" "$?"
  assert_contains "accepted text in buffer" "reviewed" "$(buffer)"

  atm push --expect "reviewed" --text "rejected" --timeout 30 >"$ART/t10b.out" 2>&1 &
  sub=$!
  sleep 0.8
  remote atm-t10 'n'
  wait "$sub"
  assert_eq "rejected write exit code" "1" "$?"
  assert_contains "rejection reason" "rejected_by_user" "$(cat "$ART/t10b.out")"
  assert_not_contains "rejected text NOT in buffer" "rejected" "$(buffer)"
  assert_contains "review decision is in the feed" '"kind": "review"' "$(atm notifications)"

  atm push --expect "reviewed" --text "autoword" --timeout 30 >"$ART/t10c.out" 2>&1 &
  sub=$!
  sleep 0.8
  remote atm-t10 'a'
  wait "$sub"
  assert_eq "accept-all exit code" "0" "$?"
  assert_eq "mode switched to auto" "auto" "$(atm status --json | jget mode)"

  remote atm-t10 ':AgentTypeMode review<CR>'
  atm type "answered" --timeout 30 >"$ART/t10d.out" 2>&1 &
  sub=$!
  sleep 0.8
  remote atm-t10 ':AgentTypeAnswer y<CR>'
  wait "$sub"
  assert_eq "answer-by-command exit code" "0" "$?"
  assert_contains "answered text in buffer" "autowordanswered" "$(buffer)"
  stop_nvim atm-t10
}

# ------------------------------------------------------------- atm wait
t_wait() {
  start_nvim atm-t11 demo/README.md -c 'AgentTypeStart auto' || return 1
  bin/atm wait --after 1 >"$ART/t11a.out" 2>&1 &
  local sub=$!
  sleep 0.6
  if kill -0 "$sub" 2>/dev/null; then
    pass "wait blocks while nothing happens"
  else
    fail_test "wait returned before any event"
  fi
  remote atm-t11 'gg'
  remote atm-t11 'ix'
  remote atm-t11 '<Esc>'
  wait "$sub"
  assert_eq "wait ends on the human's edit" "0" "$?"
  assert_contains "wait printed the edit" '"kind": "human_edit"' "$(cat "$ART/t11a.out")"
  assert_contains "wait event names the buffer" '"bufname": "README.md"' "$(cat "$ART/t11a.out")"

  local last
  last="$(atm notifications | tail -1 | jf n)"
  bin/atm wait --after "$last" >"$ART/t11b.out" 2>&1 &
  sub=$!
  sleep 0.4
  remote atm-t11 ':AgentTypeStop<CR>'
  wait "$sub"
  assert_eq "wait ends when the session stops" "0" "$?"
  assert_contains "wait printed the stop" '"kind": "session_stop"' "$(cat "$ART/t11b.out")"
  stop_nvim atm-t11
}

# ---------------------------------------------------------------- human undo
t_undo() {
  start_nvim atm-t12 demo/README.md -c 'AgentTypeStart auto' || return 1
  atm push --expect "Hello from the human." --text "Hello from the agent." >/dev/null 2>&1
  assert_eq "agent write applied" "0" "$?"
  remote atm-t12 'u'
  sleep 0.5
  assert_contains "nvim's own undo reverts the agent's write" "Hello from the human." "$(buffer)"
  assert_contains "undo counted as a human edit in the audit log" "human_edit" "$(cat "$STATE/events.log")"
  wait_for "agent gets notified of the undo" 100 sh -c \
    'bin/atm notifications | grep -q "\"kind\": \"human_edit\""'
  stop_nvim atm-t12
}

# ------------------------------------------------------------- stop cleanly
t_stop() {
  start_nvim atm-t13 demo/README.md \
    -c 'lua vim.g.agent_type_typing_ms = 150; vim.g.agent_type_typing_cap_ms = 20000' \
    -c 'AgentTypeStart auto' || return 1
  atm push --expect "Hello from the human." --text "A long replacement being typed." --timeout 30 \
    >"$ART/t13a.out" 2>&1 &
  local sub=$!
  wait_for "write in progress" 100 bash -c 'bin/atm cat README.md | grep -q "long replacement"'
  remote atm-t13 ':AgentTypeStop<CR>'
  wait "$sub"
  assert_eq "the write in progress fails cleanly" "1" "$?"
  assert_contains "failure names the stop" "session_stopped" "$(cat "$ART/t13a.out")"
  assert_contains "stopping undid the write in progress" "Hello from the human." "$(saved_buffer atm-t13)"
  atm status >"$ART/t13b.out" 2>&1
  assert_eq "cli sees the session stopped" "3" "$?"
  assert_contains "session_stop notification" '"kind": "session_stop"' "$(atm notifications)"
  assert_eq "buffer snapshots are removed on stop" "0" "$([ -d "$STATE/buffers" ] && echo 1 || echo 0)"
  assert_eq "briefing removed on stop" "0" "$([ -f "$STATE/AGENT.md" ] && echo 1 || echo 0)"
  stop_nvim atm-t13

  # bang: stop WITHOUT undoing the write in progress
  start_nvim atm-t13b demo/README.md \
    -c 'lua vim.g.agent_type_typing_ms = 150; vim.g.agent_type_typing_cap_ms = 20000' \
    -c 'AgentTypeStart auto' || return 1
  atm push --expect "Hello from the human." --text "A long replacement being typed." --timeout 30 \
    >"$ART/t13c.out" 2>&1 &
  sub=$!
  wait_for "write in progress (bang)" 100 bash -c 'bin/atm cat README.md | grep -q "long replacement"'
  remote atm-t13b ':AgentTypeStop!<CR>'
  wait "$sub"
  assert_contains "bang keeps what was typed so far" "long replacement" "$(saved_buffer atm-t13b)"
  stop_nvim atm-t13b

  # a late call after the stop is a failed call, never a hang
  start_nvim atm-t13c demo/README.md -c 'AgentTypeStart auto' || return 1
  remote atm-t13c ':AgentTypeStop<CR>'
  sleep 0.4
  atm push --expect "Hello" --text "late" >"$ART/t13d.out" 2>&1
  assert_eq "late push is a failed tool call" "3" "$?"
  assert_contains "late push explains why" "not active" "$(cat "$ART/t13d.out")"
  stop_nvim atm-t13c
}

# ------------------------------------------------------- agent notes
t_note() {
  start_nvim atm-t14 demo/README.md -c 'AgentTypeStart' || return 1
  atm push --expect "Hello from the human." --text "Hello from the agent." \
    --note "saying hello back" >"$ART/t14a.out" 2>&1
  assert_eq "write with a note" "0" "$?"
  assert_eq "the note was flashed (published in state)" "saying hello back" \
    "$(atm status --json | jf note.text)"

  # notes are capped at 80 bytes, like everything else in the protocol
  atm push --expect "Hello from the agent." --text "Hi." \
    --note "$(python3 -c 'print("x" * 81)')" >"$ART/t14b.out" 2>&1
  assert_eq "oversized note is refused" "1" "$?"
  assert_contains "size limit reason" "too_large" "$(cat "$ART/t14b.out")"
  assert_eq "note limit published in state" "80" \
    "$(atm status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["limits"]["note_bytes"])')"

  # the handled op flashes its own note, and never touches the buffer
  remote atm-t14 ':3<CR>'
  remote atm-t14 'A'
  remote atm-t14 ' (edited by the human)'
  remote atm-t14 '<Esc>'
  wait_for "the human's edit is an unhandled change" 100 bash -c \
    'bin/atm changes | grep -q "edited by the human"'
  local id
  id="$(atm changes | head -1 | jf id)"
  atm handled --id "$id" --note "read it, nothing to do" >"$ART/t14c.out" 2>&1
  assert_eq "handled with a note" "0" "$?"
  assert_contains "handled note flashed" "read it, nothing to do" "$(atm status --json)"
  assert_eq "nothing unhandled left" "0" "$(atm changes | grep -c . || true)"
  assert_contains "handled did not touch the buffer" "(edited by the human)" "$(buffer)"
  stop_nvim atm-t14
}

# ------------------------------------------- limits and missing preconditions
t_limits() {
  start_nvim atm-t15 demo/README.md -c 'AgentTypeStart auto' || return 1
  atm push --expect "Hello from the human." --text "$(python3 -c 'print("x" * 5000)')" >"$ART/t15a.out" 2>&1
  assert_eq "oversized push is rejected" "1" "$?"
  assert_contains "size limit reason" "too_large" "$(cat "$ART/t15a.out")"
  assert_not_contains "oversized push changed nothing" "xxxx" "$(buffer)"

  atm type "too early" >"$ART/t15b.out" 2>&1
  assert_eq "typing before any push is refused" "1" "$?"
  assert_contains "refusal explains push comes first" "no_position" "$(cat "$ART/t15b.out")"

  remote atm-t15 ':e demo/RECORDING.md<CR>'
  remote atm-t15 ':AgentTypeAsk two buffers now<CR>'
  wait_for "second buffer shared" 100 bash -c 'bin/atm buffers | grep -q RECORDING'
  atm push --expect "Hello from the human." --text "x" >"$ART/t15c.out" 2>&1
  assert_eq "without --buffer the write targets the latest request's buffer" "1" "$?"
  assert_contains "so text of the other buffer is not found there" "stale_text" "$(cat "$ART/t15c.out")"
  atm push --expect "Errors come back as plain text" --text "Errors come back as JSON" >"$ART/t15d.out" 2>&1
  assert_eq "text of the request's buffer is found" "0" "$?"
  assert_contains "landed in that buffer" "come back as JSON" "$(atm cat RECORDING.md)"
  stop_nvim atm-t15
}

# ------------------------------------------- opt-in debug side panel
t_debug() {
  start_nvim atm-t16 demo/README.md -c 'AgentTypeStart auto' || return 1
  debug_probe() {
    remote atm-t16 ':lua local b=vim.fn.bufnr("agent_type://debug"); local w=0; for _,x in ipairs(vim.api.nvim_list_wins()) do if vim.api.nvim_win_get_buf(x)==b then w=w+1 end end; local f=io.open("/state/debug.txt","w"); if b == -1 then f:write("missing wins="..w) else f:write("wins="..w.."\n"..table.concat(vim.api.nvim_buf_get_lines(b,0,-1,false),"\n")) end; f:close()<CR>'
    sleep 0.3
  }
  atm push --expect "Hello from the human." --text "debugme" >/dev/null 2>&1
  debug_probe
  assert_contains "debug panel is closed by default" "missing" "$(cat "$STATE/debug.txt")"
  remote atm-t16 ':AgentTypeDebug<CR>'
  sleep 0.4
  debug_probe
  local probe
  probe="$(cat "$STATE/debug.txt")"
  assert_contains "debug panel opens in a split" "wins=1" "$probe"
  assert_contains "panel shows the write the agent sent" "push" "$probe"
  assert_contains "panel shows the answer nvim returned" "ok (revision" "$probe"
  remote atm-t16 ':AgentTypeDebug<CR>'
  sleep 0.3
  debug_probe
  assert_contains "debug panel toggles off" "wins=0" "$(cat "$STATE/debug.txt")"
  stop_nvim atm-t16
}

# ------------------------------------------- typing animation and its bounds
t_typing_speed() {
  # animated: 80 ms/char, capped at the default 700 ms per write
  start_nvim atm-t17 demo/README.md -c 'lua vim.g.agent_type_typing_ms = 80' -c 'AgentTypeStart auto' || return 1
  local t0 t1 delta
  t0="$(now_ms)"
  atm push --expect "Hello from the human." --text "abcdefghijklmnopqrst" >/dev/null 2>&1
  t1="$(now_ms)"
  delta=$((t1 - t0))
  assert_eq "animated write bumps revision once" "1" "$(atm status --json | jget revision)"
  assert_eq "typing speed published in state" "80" "$(atm status --json | jget typing_ms)"
  if [ "$delta" -ge 450 ] && [ "$delta" -le 2000 ]; then
    pass "typing animation paced the write (${delta}ms, capped)"
  else
    fail_test "typing animation out of bounds: ${delta}ms"
  fi
  stop_nvim atm-t17

  # instant: speed 0 disables the animation
  start_nvim atm-t17b demo/README.md -c 'lua vim.g.agent_type_typing_ms = 0' -c 'AgentTypeStart auto' || return 1
  t0="$(now_ms)"
  atm push --expect "Hello from the human." --text "abcdefghijklmnopqrst" >/dev/null 2>&1
  t1="$(now_ms)"
  delta=$((t1 - t0))
  if [ "$delta" -le 500 ]; then
    pass "typing animation disabled (${delta}ms)"
  else
    fail_test "instant write too slow: ${delta}ms"
  fi
  stop_nvim atm-t17b
}

# ----------------------------------------------------- MCP server against live nvim
t_mcp_live() {
  start_nvim atm-t18 demo/README.md -c 'AgentTypeStart' || return 1
  python3 - >"$ART/t18.out" <<'EOF'
import json
import subprocess
import sys
from pathlib import Path

repo = Path.cwd()


def call(i, name, arguments):
    return json.dumps({"jsonrpc": "2.0", "id": i, "method": "tools/call",
                       "params": {"name": name, "arguments": arguments}})


calls = [
    json.dumps({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {}}),
    json.dumps({"jsonrpc": "2.0", "id": 9, "method": "tools/list"}),
    call(1, "atm_buffers", {}),
    call(2, "atm_push", {"expect": "Hello from the human.", "text": "via mcp", "note": "via mcp"}),
    call(3, "atm_cat", {"buffer": "README.md"}),
    call(4, "atm_changes", {}),
    call(5, "atm_handled", {"all": True, "note": "nothing pending"}),
    call(6, "atm_push", {"expect": "not there", "text": "x"}),
]
proc = subprocess.run(
    [sys.executable, str(repo / "bin" / "atm"), "mcp"],
    input="".join(c + "\n" for c in calls), capture_output=True, text=True, timeout=60,
)
replies = {json.loads(line)["id"]: json.loads(line) for line in proc.stdout.splitlines() if line.strip()}
info = replies[0]["result"]
# the server teaches the agent to listen and judge, not just to write
assert "Listen first, act second" in info["instructions"], info
tools = {t["name"] for t in replies[9]["result"]["tools"]}
assert tools == {"atm_status", "atm_buffers", "atm_cat", "atm_requests", "atm_changes",
                 "atm_handled", "atm_push", "atm_type", "atm_wait"}, tools
assert "README.md" in replies[1]["result"]["content"][0]["text"], replies[1]
assert json.loads(replies[2]["result"]["content"][0]["text"])["ok"] is True, replies[2]
assert "via mcp" in replies[3]["result"]["content"][0]["text"], replies[3]
assert "no open changes" in replies[4]["result"]["content"][0]["text"], replies[4]
assert json.loads(replies[5]["result"]["content"][0]["text"])["ok"] is True, replies[5]
assert replies[6]["result"].get("isError") is True, replies[6]
assert "stale_text" in replies[6]["result"]["content"][0]["text"], replies[6]
print("mcp live ok")
EOF
  assert_eq "mcp tools drove the live buffer" "0" "$?"
  assert_contains "mcp evidence line" "mcp live ok" "$(cat "$ART/t18.out")"
  assert_contains "mcp-written text in buffer" "via mcp" "$(buffer)"
  stop_nvim atm-t18
}

# ------------------------------------------------- install-mcp (host side)
t_install_mcp() {
  say "install-mcp wires opencode & claude into the project root"
  local root="$ART/mcp-root"
  git init -q "$root"
  bin/atm install-mcp --root "$root" >"$ART/t19a.out" 2>&1
  assert_eq "install exit code" "0" "$?"
  assert_contains "summary lists the claude project config" ".mcp.json" "$(cat "$ART/t19a.out")"
  assert_contains "summary lists the opencode config" ".opencode/opencode.json" "$(cat "$ART/t19a.out")"
  assert_contains "summary lists the claude allowlist" ".claude/settings.json" "$(cat "$ART/t19a.out")"
  python3 - "$root" >"$ART/t19b.out" 2>&1 <<'EOF'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
mcp = json.loads((root / ".mcp.json").read_text())
server = mcp["mcpServers"]["agent-type"]
assert server["type"] == "stdio" and server["args"] == ["mcp"], server
oc = json.loads((root / ".opencode" / "opencode.json").read_text())
server = oc["mcp"]["servers"]["agent-type"]
assert server["protocol"] == "legacy" and server["command"][1:] == ["mcp"], server
settings = json.loads((root / ".claude" / "settings.json").read_text())
assert "mcp__agent-type" in settings["permissions"]["allow"], settings
print("configs ok")
EOF
  assert_eq "config contents verified" "0" "$?"
  assert_contains "config verification evidence" "configs ok" "$(cat "$ART/t19b.out")"

  # idempotent: an unrelated server survives a second install, nothing doubles
  python3 - "$root" >>"$ART/t19b.out" 2>&1 <<'EOF'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
mcp = json.loads((root / ".mcp.json").read_text())
mcp["mcpServers"]["other"] = {"command": "other-server"}
(root / ".mcp.json").write_text(json.dumps(mcp, indent=2) + "\n")
print("seeded")
EOF
  bin/atm install-mcp --root "$root" >"$ART/t19c.out" 2>&1
  assert_eq "second install exit code" "0" "$?"
  python3 - "$root" >"$ART/t19d.out" 2>&1 <<'EOF'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
mcp = json.loads((root / ".mcp.json").read_text())
assert "other" in mcp["mcpServers"], mcp
settings = json.loads((root / ".claude" / "settings.json").read_text())
assert settings["permissions"]["allow"].count("mcp__agent-type") == 1, settings
print("merge ok")
EOF
  assert_eq "merge verified" "0" "$?"
  assert_contains "merge evidence" "merge ok" "$(cat "$ART/t19d.out")"
}

# --------------------------------- nvim-side session + mcp commands (docker)
t_mcp_cmd() {
  say ":AgentType starts, :AgentTypeMcp registers, :AgentTypeAsk auto-starts"

  # (a) :AgentType — the short form — starts the session in auto mode
  start_nvim atm-t20 demo/README.md -c 'AgentType' || return 1
  assert_eq ":AgentType started the session" "auto" "$(atm status --json | jget mode)"

  # (b) :AgentTypeMcp claude — session is up, registers claude only
  remote atm-t20 ':lua vim.g.agent_type_mcp_root = "/state/mcp-claude"<CR>'
  remote atm-t20 ':AgentTypeMcp claude<CR>'
  wait_for "claude configs written" 100 test -f "$STATE/mcp-claude/.mcp.json"
  assert_eq "claude settings written" "yes" \
    "$([ -f "$STATE/mcp-claude/.claude/settings.json" ] && echo yes || echo no)"
  assert_eq "opencode NOT written for harness claude" "no" \
    "$([ -f "$STATE/mcp-claude/.opencode/opencode.json" ] && echo yes || echo no)"
  python3 - "$STATE/mcp-claude" >"$ART/t20a.out" 2>&1 <<'EOF'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
mcp = json.loads((root / ".mcp.json").read_text())
server = mcp["mcpServers"]["agent-type"]
assert server["args"] == ["mcp"] and server["command"].endswith("bin/atm"), server
settings = json.loads((root / ".claude" / "settings.json").read_text())
assert "mcp__agent-type" in settings["permissions"]["allow"], settings
print("claude wiring ok")
EOF
  assert_eq "claude wiring verified" "0" "$?"
  assert_contains "claude wiring evidence" "claude wiring ok" "$(cat "$ART/t20a.out")"
  # stopping the session removes the wiring again
  remote atm-t20 ':AgentTypeStop<CR>'
  wait_for "stop removed the claude wiring" 100 test ! -e "$STATE/mcp-claude/.mcp.json"
  assert_eq "stop removed .claude/settings.json" "no" \
    "$([ -e "$STATE/mcp-claude/.claude" ] && echo yes || echo no)"
  stop_nvim atm-t20

  # (c) auto-detection: an .opencode dir (and nothing claude) -> opencode only
  start_nvim atm-t20b demo/README.md -c 'AgentType' || return 1
  mkdir -p "$STATE/mcp-oc/.opencode"
  remote atm-t20b ':lua vim.g.agent_type_mcp_root = "/state/mcp-oc"<CR>'
  remote atm-t20b ':AgentTypeMcp<CR>'
  wait_for "opencode config written by detection" 100 \
    test -f "$STATE/mcp-oc/.opencode/opencode.json"
  assert_eq "claude NOT written by opencode detection" "no" \
    "$([ -f "$STATE/mcp-oc/.mcp.json" ] && echo yes || echo no)"
  stop_nvim atm-t20b

  # (d) auto-detection: both markers -> both harnesses
  start_nvim atm-t20c demo/README.md -c 'AgentType' || return 1
  mkdir -p "$STATE/mcp-both/.claude" "$STATE/mcp-both/.opencode"
  remote atm-t20c ':lua vim.g.agent_type_mcp_root = "/state/mcp-both"<CR>'
  remote atm-t20c ':AgentTypeMcp<CR>'
  wait_for "claude config written (both)" 100 test -f "$STATE/mcp-both/.mcp.json"
  assert_eq "opencode config written too (both)" "yes" \
    "$([ -f "$STATE/mcp-both/.opencode/opencode.json" ] && echo yes || echo no)"
  stop_nvim atm-t20c

  # (e) no marker and no argument: nothing is written
  start_nvim atm-t20d demo/README.md -c 'AgentType' || return 1
  mkdir -p "$STATE/mcp-none"
  remote atm-t20d ':lua vim.g.agent_type_mcp_root = "/state/mcp-none"<CR>'
  remote atm-t20d ':AgentTypeMcp<CR>'
  sleep 1
  assert_eq "nothing written without a marker or argument" "no" \
    "$([ -f "$STATE/mcp-none/.mcp.json" ] || [ -f "$STATE/mcp-none/.opencode/opencode.json" ] && echo yes || echo no)"
  stop_nvim atm-t20d

  # (e) reentrant: a crashed session's wiring is removed by the next session's stop
  start_nvim atm-t20e demo/README.md -c 'AgentType' || return 1
  remote atm-t20e ':lua vim.g.agent_type_mcp_root = "/state/mcp-crash"<CR>'
  remote atm-t20e ':AgentTypeMcp claude<CR>'
  wait_for "crash: claude config written" 100 test -f "$STATE/mcp-crash/.mcp.json"
  docker rm -f atm-t20e >/dev/null 2>&1 || true # crash: no VimLeavePre, no cleanup
  wait "$NVIM_JOB" 2>/dev/null || true
  NVIM_JOB=""
  assert_eq "crash left the wiring behind" "yes" \
    "$([ -f "$STATE/mcp-crash/.mcp.json" ] && echo yes || echo no)"
  rm -f "$STATE/nvim.sock"
  ALL_CONTAINERS+=("atm-t20e2")
  ATM_CONTAINER=atm-t20e2 "$REPO/sandbox/nvim-docker" nvim --headless demo/README.md \
    --listen "$SOCK" -c 'AgentType' >/dev/null 2>&1 &
  NVIM_JOB=$!
  wait_for "restarted nvim up" 150 test -S "$STATE/nvim.sock"
  sleep 1
  remote atm-t20e2 ':AgentTypeStop<CR>'
  wait_for "restarted session's stop removed the crashed wiring" 100 \
    test ! -e "$STATE/mcp-crash/.mcp.json"
  stop_nvim atm-t20e2

  # (f) :AgentTypeAsk starts the session when none is running
  rm -rf "$STATE"
  mkdir -p "$STATE"
  ALL_CONTAINERS+=("atm-t20f")
  ATM_CONTAINER=atm-t20f "$REPO/sandbox/nvim-docker" nvim --headless demo/README.md \
    --listen "$SOCK" >/dev/null 2>&1 &
  NVIM_JOB=$!
  wait_for "nvim up without a session" 100 test -S "$STATE/nvim.sock"
  assert_eq "no session before the ask" "3" "$(atm status >/dev/null 2>&1; printf '%s' "$?")"
  remote atm-t20f ':AgentTypeAsk is this the demo file?<CR>'
  wait_for "the ask started the session" 100 bash -c 'bin/atm status >/dev/null 2>&1'
  wait_for "the ask was recorded" 100 bash -c 'bin/atm requests | grep -q "demo file"'
  assert_eq "the auto-started session runs in auto mode" "auto" "$(atm status --json | jget mode)"
  stop_nvim atm-t20f
}

t_view_kept() {
  say "the agent typing above the human's cursor never moves the human's line on screen"
  start_nvim atm-t21 demo/README.md -c 'AgentTypeStart auto' || return 1
  local rexpr=(docker exec -u "$(id -u):$(id -g)" -e HOME=/tmp/atm-home atm-t21
    nvim --server "$SOCK" --remote-expr)
  # a long buffer; the agent's text and the human's line are both on screen,
  # the agent's above (edits above the window's top line never moved it)
  remote atm-t21 ':call append("$", map(range(1, 60), "\"pad \" . v:val"))<CR>'
  remote atm-t21 ':call winrestview({"topline": 1, "lnum": 20, "col": 2})<CR>'
  sleep 0.3
  local before_row before_text
  before_row="$("${rexpr[@]}" 'winline()')"
  before_text="$("${rexpr[@]}" 'getline(".")')"
  assert_eq "human cursor on its line" "pad 7" "$before_text"

  # five lines typed above the human's line
  atm push --expect "Hello from the human." \
    --text $'Hello from the agent.\nline a\nline b\nline c\nline d\nline e' >"$ART/t21a.json" 2>&1
  assert_eq "push above the human succeeded" "0" "$?"
  assert_eq "human still on the same text" "pad 7" "$("${rexpr[@]}" 'getline(".")')"
  assert_eq "human line stayed on its screen row while lines were added" "$before_row" \
    "$("${rexpr[@]}" 'winline()')"

  # and lines removed above the human's line
  atm push --expect $'line a\nline b\nline c\n' --text "" >"$ART/t21b.json" 2>&1
  assert_eq "delete above the human succeeded" "0" "$?"
  assert_eq "human still on the same text after the delete" "pad 7" "$("${rexpr[@]}" 'getline(".")')"
  assert_eq "human line stayed on its screen row while lines were removed" "$before_row" \
    "$("${rexpr[@]}" 'winline()')"
  stop_nvim atm-t21
}

SCENARIOS=(t_iso t_start t_push t_stale t_interrupt t_changes t_ask t_buffers t_requests_close t_review t_wait t_undo t_stop t_note t_limits t_debug t_typing_speed t_mcp_live t_install_mcp t_mcp_cmd t_view_kept)
# run_tests.sh t_push t_view_kept — only those scenarios
if [ "$#" -gt 0 ]; then
  SCENARIOS=("$@")
fi
for t in "${SCENARIOS[@]}"; do
  say ""
  say "=== $t ==="
  "$t"
done

say ""
say "SUMMARY: $PASS passed, $FAIL failed"
if [ "$FAIL" -eq 0 ]; then
  say "ALL GREEN"
  exit 0
fi
exit 1
