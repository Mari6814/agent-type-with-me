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
rexpr() { # $1=container, $2=vimscript expression evaluated in the human's nvim
  docker exec -u "$(id -u):$(id -g)" -e HOME=/tmp/atm-home "$1" \
    nvim --server "$SOCK" --remote-expr "$2"
}
dots() { # $1=container: lines of the current buffer marked "not read yet"
  rexpr "$1" 'luaeval("#vim.tbl_filter(function(m) return (m[4].sign_text or \"\"):find(\"•\") end, vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, {details = true}))")'
}
a_marks() { # $1=container: lines of the current buffer carrying the agent's A gutter
  rexpr "$1" 'luaeval("#vim.tbl_filter(function(m) return m[4].sign_text == \"A\" end, vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, {details = true}))")'
}
claim_id() { # claim_id <expect> [extra claim args...] -> prints the new claim id
  local expect="$1"
  shift
  atm claim --expect "$expect" "$@" | jf claim_id
}
region_status() { # region_status <id> -> a region's status in state.json (or None)
  atm status --json | python3 -c '
import json, sys
want = int(sys.argv[1])
for r in json.load(sys.stdin).get("regions") or []:
    if r.get("id") == want:
        print(r.get("status"))
        break
else:
    print("None")
' "$1"
}
unread() { atm status --json | jget changes_unread; }
in_changes() { grep -qF -- "$1" "$STATE/changes.json"; } # without reading them
# mid-write probe: nvim's live snapshot (atm cat would wait for the write to end)
in_buffer() { grep -qF -- "$1" "$STATE"/buffers/*.txt; }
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
  start_nvim atm-t2 demo/README.md -c 'AgentType' || return 1
  assert_eq "protocol version is 3" "3" "$(atm status --json | jget protocol)"
  assert_eq "revision starts at 0" "0" "$(atm status --json | jget revision)"
  assert_eq "the open buffer is shared" "[1] /workspace/demo/README.md" "$(atm buffers)"
  if [ "$(buffer)" = "$(cat demo/README.md)" ]; then
    pass "atm cat is the exact buffer text (no file access)"
  else
    fail_test "atm cat differs from the file on disk"
  fi
  assert_contains "session_start notification" '"kind": "session_start"' "$(atm notifications)"
  assert_eq "no briefing file: the agent learns everything from the MCP" "no" \
    "$([ -f "$STATE/AGENT.md" ] && echo yes || echo no)"
  assert_eq "changes ledger starts empty" "" "$(atm changes)"
  stop_nvim atm-t2
}

# ------------------------------------------------- claim, then text-anchored writes
t_push() {
  start_nvim atm-t3 demo/README.md -c 'AgentType' || return 1
  local cid
  cid="$(claim_id "Hello from the human.")"
  assert_eq "claim returns an id" "1" "$cid"
  assert_eq "claimed region is open" "claimed" "$(region_status "$cid")"
  atm push --claim "$cid" --expect "Hello from the human." --text "Hello from the agent." \
    >"$ART/t3a.json" 2>&1
  assert_eq "push inside the claim replaced the quoted text" "0" "$?"
  assert_eq "revision bumped once (claiming alone does not bump)" "1" \
    "$(atm status --json | jget revision)"
  assert_contains "new text in the buffer" "Hello from the agent." "$(buffer)"
  assert_not_contains "old text gone" "Hello from the human." "$(buffer)"
  assert_eq "response names the buffer" "README.md" "$(jf buffer.bufname <"$ART/t3a.json")"
  assert_eq "written region is sticky in auto mode" "sticky" "$(region_status "$cid")"

  # keep writing where the last push ended: claim the tail, insert after it
  cid="$(claim_id "Hello from the agent." --insert-after)"
  atm push --claim "$cid" --expect "" --text " More words." >"$ART/t3b.json" 2>&1
  assert_eq "insertion push at the claim point" "0" "$?"
  assert_contains "inserted words follow the pushed text" "Hello from the agent. More words." "$(buffer)"

  # a push with empty text removes the claimed text
  local line=$'- The agent types word by word, or submits small diffs.\n'
  cid="$(claim_id "$line")"
  atm push --claim "$cid" --expect "$line" --text "" >"$ART/t3c.json" 2>&1
  assert_eq "empty text deletes the quoted text" "0" "$?"
  assert_not_contains "deleted line is gone" "submits small diffs" "$(buffer)"
  assert_eq "three writes, three revisions" "3" "$(atm status --json | jget revision)"
  assert_contains "audit log lists the claims" $'\tclaim\t' "$(cat "$STATE/events.log")"
  assert_contains "audit log lists the writes" $'\tpush\t' "$(cat "$STATE/events.log")"
  local marks
  marks="$(a_marks atm-t3)"
  if [ "$marks" -ge 1 ] 2>/dev/null; then
    pass "A gutter marks exist for the written regions ($marks)"
  else
    fail_test "A gutter marks missing (got [$marks])"
  fi
  stop_nvim atm-t3
}

t_stale() {
  start_nvim atm-t4 demo/README.md -c 'AgentType' || return 1
  atm claim --expect "Hello from the world." >"$ART/t4a.out" 2>&1
  assert_eq "claiming text that is not in the buffer is refused" "1" "$?"
  assert_contains "refusal names stale_text" "stale_text" "$(cat "$ART/t4a.out")"
  atm claim --expect "the" >"$ART/t4b.out" 2>&1
  assert_eq "ambiguous text cannot be claimed" "1" "$?"
  assert_contains "refusal names ambiguous_text and the count" "ambiguous_text" "$(cat "$ART/t4b.out")"
  assert_contains "refusal counts the occurrences" "appears" "$(cat "$ART/t4b.out")"
  atm claim --expect "" >"$ART/t4d.out" 2>&1
  assert_eq "empty claim expect is refused" "1" "$?"
  assert_contains "refusal names bad_arg_expect" "bad_arg_expect" "$(cat "$ART/t4d.out")"
  atm push --expect "Hello from the human." --text "x" >"$ART/t4e.out" 2>&1
  assert_eq "push without --claim is refused at the CLI" "2" "$?"
  atm push --claim 99 --expect "Hello from the human." --text "x" >"$ART/t4f.out" 2>&1
  assert_eq "push with an unknown claim is refused" "1" "$?"
  assert_contains "refusal names no_such_claim" "no_such_claim" "$(cat "$ART/t4f.out")"
  local cid
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "submits small diffs." --text "x" >"$ART/t4g.out" 2>&1
  assert_eq "expect outside the claim is refused" "1" "$?"
  assert_contains "refusal names stale_text" "stale_text" "$(cat "$ART/t4g.out")"
  atm release --claim "$cid" >"$ART/t4h.out" 2>&1
  assert_eq "the claim survives a refused push and releases" "0" "$?"
  atm release --claim "$cid" >"$ART/t4i.out" 2>&1
  assert_eq "releasing twice is refused" "1" "$?"
  assert_eq "buffer untouched by refused claims/pushes" "$(cat demo/README.md)" "$(buffer)"
  assert_eq "revision untouched by refused claims/pushes" "0" "$(atm status --json | jget revision)"
  stop_nvim atm-t4
}

# ------------------------------------------------ interruption by content
t_interrupt() {
  start_nvim atm-t5 demo/README.md \
    -c 'lua vim.g.agent_type_typing_ms = 150; vim.g.agent_type_typing_cap_ms = 20000' \
    -c 'AgentType' || return 1

  # (a) the human types INSIDE the claimed region being written
  local cid
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." \
    --text "The agent is typing a long replacement." \
    --timeout 30 >"$ART/t5a.out" 2>&1 &
  local sub=$!
  wait_for "agent text visible while it is still typing" 100 in_buffer "agent is typing a"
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
  assert_eq "the claimed region is left marked interrupted" "interrupted" "$(region_status "$cid")"
  assert_contains "interruption recorded in the audit log" $'\tinterrupt\t' "$(cat "$STATE/events.log")"

  # (b) typing BEFORE the claimed text (same line) does not interrupt it
  cid="$(claim_id "submits small diffs.")"
  atm push --claim "$cid" --expect "submits small diffs." \
    --text "applies paragraph-sized replacements." \
    --timeout 30 >"$ART/t5b.out" 2>&1 &
  sub=$!
  wait_for "second write visible" 100 in_buffer "applies paragraph"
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

  # (c) a read during the agent's typing waits for it: it sees the finished text
  cid="$(claim_id "applies paragraph-sized replacements.")"
  atm push --claim "$cid" --expect "applies paragraph-sized replacements." \
    --text "applies replacements that are typed out slowly." --timeout 30 >/dev/null 2>&1 &
  sub=$!
  wait_for "third write in progress" 100 in_buffer "applies replace"
  assert_contains "cat waited for the finished write" "typed out slowly." "$(atm cat README.md)"
  wait "$sub"
  stop_nvim atm-t5
}

# ---------------------------------------------- talking by typing in a buffer
t_changes() {
  start_nvim atm-t6 demo/README.md -c 'AgentType' || return 1
  # a typed comment — no marker, no fixed style — becomes a change the agent
  # has not read yet: its line carries a dot for the human
  remote atm-t6 ':1<CR>'
  remote atm-t6 'o'
  remote atm-t6 'can you tighten this intro?'
  remote atm-t6 '<Esc>'
  wait_for "a typed line becomes an unread change" 100 in_changes "tighten this intro"
  assert_eq "state counts it unread" "1" "$(unread)"
  assert_eq "its line carries a dot" "1" "$(dots atm-t6)"
  assert_contains "human_edit event references the change" '"change":' "$(atm notifications)"

  # typing more in the same line MERGES, it does not stack a second change
  remote atm-t6 'A'
  remote atm-t6 ' and make it sing'
  remote atm-t6 '<Esc>'
  wait_for "the merged change carries the full text" 100 in_changes "make it sing"
  assert_eq "still one unread change (merged)" "1" "$(unread)"

  # reading is all it takes: the dots go, nothing is closed or handled
  local change
  change="$(atm changes)"
  assert_eq "atm changes lists it once" "1" "$(printf '%s\n' "$change" | grep -c .)"
  assert_eq "change carries the text" "can you tighten this intro? and make it sing" \
    "$(printf '%s' "$change" | jf text)"
  assert_contains "change carries the buffer" "README.md" "$change"
  wait_for "reading cleared the dots" 50 bash -c '[ "$(bin/atm status --json | python3 -c "import json,sys; print(json.load(sys.stdin)[\"changes_unread\"])")" = 0 ]'
  assert_eq "no dot left" "0" "$(dots atm-t6)"
  assert_eq "nothing new to read" "0" "$(atm changes | grep -c . || true)"
  assert_eq "--all still lists what was read" "False" "$(atm changes --all | head -1 | jf unread)"

  # a write does not count as reading: claim+push leaves the dots alone
  remote atm-t6 ':5<CR>'
  remote atm-t6 'o'
  remote atm-t6 'just a note, not for the agent'
  remote atm-t6 '<Esc>'
  wait_for "second change recorded" 100 in_changes "not for the agent"
  local cid
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." --text "Hello from the agent." \
    >"$ART/t6a.out" 2>&1
  assert_eq "an unrelated claimed push" "0" "$?"
  assert_eq "the push did not read the change" "1" "$(unread)"
  # reading the buffer with cat counts too
  atm cat README.md >/dev/null
  assert_eq "cat read it" "0" "$(unread)"
  assert_eq "cat cleared its dot" "0" "$(dots atm-t6)"

  # a read that raced the human's typing does not hide the newer text
  remote atm-t6 'o'
  remote atm-t6 'first half'
  remote atm-t6 '<Esc>'
  wait_for "third change recorded" 100 in_changes "first half"
  local snapshot
  snapshot="$(cat "$STATE/changes.json")"
  remote atm-t6 'A'
  remote atm-t6 ', second half'
  remote atm-t6 '<Esc>'
  wait_for "the change grew" 100 in_changes "second half"
  python3 -c '
import json, sys
sys.path.insert(0, "python")
import atm_core as core
core.mark_read(core.find_dir(None), json.loads(sys.argv[1]))
' "$snapshot"
  assert_eq "an outdated read leaves the grown change unread" "1" "$(unread)"
  stop_nvim atm-t6
}

# ------------------------------------------------- :'<,'>AgentType asks
t_ask() {
  # :'<,'>AgentType is a change like any typed one, carrying a prompt
  start_nvim atm-t7 demo/README.md -c 'AgentType' || return 1
  remote atm-t7 ':13<CR>'
  remote atm-t7 'V'
  remote atm-t7 ':AgentType tighten this<CR>'
  wait_for "ask recorded" 100 in_changes "tighten this"
  assert_contains "the ask is announced" '"kind": "human_ask"' "$(atm notifications)"
  assert_eq "the marked line carries a dot" "1" "$(dots atm-t7)"
  local ch
  ch="$(atm changes | head -1)"
  assert_eq "ask carries its prompt" "tighten this" "$(printf '%s' "$ch" | jf prompt)"
  assert_eq "ask carries the marked text" "Hello from the human." "$(printf '%s' "$ch" | jf text)"
  assert_eq "ask carries the marked lines" "13 13" \
    "$(printf '%s' "$ch" | python3 -c 'import json,sys; c=json.load(sys.stdin); print(c["first"], c["last"])')"
  # consume takes the ask in: the change is gone, its text untouched
  local before
  before="$(buffer)"
  atm consume --id "$(printf '%s' "$ch" | jf id)" >"$ART/t7a.out" 2>&1
  assert_eq "consume accepted" "0" "$?"
  assert_eq "consume did not edit the buffer" "$before" "$(buffer)"
  case "$(atm changes --all)" in
  *'"prompt": "tighten this"'*) fail_test "consumed ask still in the ledger" ;;
  *) pass "consumed ask deleted from the ledger" ;;
  esac
  atm consume --id "$(printf '%s' "$ch" | jf id)" >"$ART/t7b.out" 2>&1
  assert_eq "consuming twice is refused" "1" "$?"
  stop_nvim atm-t7

  # without a range it is the cursor line; old visual marks are ignored
  start_nvim atm-t7b demo/README.md -c 'AgentType' || return 1
  remote atm-t7b ':13<CR>'
  remote atm-t7b 'V'
  remote atm-t7b '<Esc>'
  remote atm-t7b ':5<CR>'
  remote atm-t7b ':AgentType what is this<CR>'
  wait_for "mark-less ask recorded" 100 in_changes "what is this"
  ch="$(atm changes | head -1)"
  assert_eq "mark-less ask is the cursor line" "## Notes" "$(printf '%s' "$ch" | jf text)"
  assert_eq "mark-less ask carries its prompt" "what is this" "$(printf '%s' "$ch" | jf prompt)"
  atm consume --id "$(printf '%s' "$ch" | jf id)" >"$ART/t7c.out" 2>&1
  assert_eq "cursor-line ask consumes cleanly" "0" "$?"
  stop_nvim atm-t7b
}

# ------------------------------------------------------------- all buffers
t_buffers() {
  start_nvim atm-t8 demo/README.md -c 'set hidden' -c 'AgentType' || return 1
  remote atm-t8 ':e demo/RECORDING.md<CR>'
  wait_for "a buffer opened later is shared too" 100 bash -c 'bin/atm buffers | grep -q RECORDING'
  assert_eq "both buffers listed" "2" "$(atm buffers | grep -c .)"
  assert_eq "second buffer text readable by name" "# Project notes" "$(atm cat RECORDING.md | sed -n 1p)"
  assert_eq "buffer count in atm cat headers" "2" "$(atm cat | grep -c '^=== buffer')"
  assert_not_contains "untouched buffer is not modified" "(modified)" "$(atm buffers)"
  local cid
  cid="$(claim_id "The service exposes a JSON API." --buffer RECORDING.md)"
  atm push --claim "$cid" --buffer RECORDING.md --expect "The service exposes a JSON API." \
    --text "The service exposes a JSON API, documented." >"$ART/t8a.out" 2>&1
  assert_eq "push into the buffer named by the agent" "0" "$?"
  assert_contains "second buffer changed" "documented." "$(atm cat RECORDING.md | sed -n 5p)"
  assert_not_contains "first buffer untouched" "documented." "$(atm cat README.md)"
  assert_contains "modified flag is published" "RECORDING.md (modified)" "$(atm buffers)"

  # default target: the buffer the human changed last (claim resolves it too)
  remote atm-t8 ':b README.md<CR>'
  remote atm-t8 ':AgentType look at this buffer<CR>'
  wait_for "a change in the first buffer" 100 in_changes "look at this buffer"
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." --text "Hello from the agent." \
    >"$ART/t8b.out" 2>&1
  assert_eq "claim+push without --buffer goes to the buffer changed last" "0" "$?"
  assert_contains "landed in the first buffer" "Hello from the agent." "$(atm cat README.md)"

  atm claim --buffer nope.md --expect "a" >"$ART/t8c.out" 2>&1
  assert_eq "unknown buffer is refused" "1" "$?"
  assert_contains "refusal names the buffer" "no shared buffer" "$(cat "$ART/t8c.out")"

  remote atm-t8 ':b RECORDING.md<CR>'
  remote atm-t8 ':bd!<CR>'
  wait_for "a closed buffer stops being shared" 100 bash -c '! bin/atm buffers | grep -q RECORDING'
  stop_nvim atm-t8
}

# --------------------------------------------- a quote must be unique
t_ambiguous() {
  start_nvim atm-t9 demo/RECORDING.md -c 'AgentType' || return 1
  atm claim --expect "The" >"$ART/t9a.out" 2>&1
  assert_eq "an ambiguous quote cannot be claimed" "1" "$?"
  assert_contains "refusal names the ambiguity" "ambiguous_text" "$(cat "$ART/t9a.out")"
  local cid
  cid="$(claim_id "The service")"
  atm push --claim "$cid" --expect "The service" --text "A service" >"$ART/t9b.out" 2>&1
  assert_eq "quoting more makes it unique" "0" "$?"
  assert_eq "the write landed there" "A service exposes a JSON API." \
    "$(atm cat RECORDING.md | sed -n 5p)"
  assert_contains "the other occurrence is untouched" "The legacy flag" "$(atm cat RECORDING.md)"
  stop_nvim atm-t9
}

# ------------------------------------------------------------- atm wait
t_wait() {
  start_nvim atm-t11 demo/README.md -c 'AgentType' || return 1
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
  start_nvim atm-t12 demo/README.md -c 'AgentType' || return 1
  local cid
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." --text "Hello from the agent." \
    >/dev/null 2>&1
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
    -c 'AgentType' || return 1
  local cid
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." \
    --text "A long replacement being typed." --timeout 30 \
    >"$ART/t13a.out" 2>&1 &
  local sub=$!
  wait_for "write in progress" 100 in_buffer "long replacement"
  remote atm-t13 ':AgentTypeStop<CR>'
  wait "$sub"
  assert_eq "the write in progress fails cleanly" "1" "$?"
  assert_contains "failure names the stop" "session_stopped" "$(cat "$ART/t13a.out")"
  assert_contains "stopping undid the write in progress" "Hello from the human." "$(saved_buffer atm-t13)"
  atm status >"$ART/t13b.out" 2>&1
  assert_eq "cli sees the session stopped" "3" "$?"
  assert_contains "session_stop notification" '"kind": "session_stop"' "$(atm notifications)"
  assert_eq "buffer snapshots are removed on stop" "0" "$([ -d "$STATE/buffers" ] && echo 1 || echo 0)"
  stop_nvim atm-t13

  # bang: stop WITHOUT undoing the write in progress
  start_nvim atm-t13b demo/README.md \
    -c 'lua vim.g.agent_type_typing_ms = 150; vim.g.agent_type_typing_cap_ms = 20000' \
    -c 'AgentType' || return 1
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." \
    --text "A long replacement being typed." --timeout 30 \
    >"$ART/t13c.out" 2>&1 &
  sub=$!
  wait_for "write in progress (bang)" 100 in_buffer "long replacement"
  remote atm-t13b ':AgentTypeStop!<CR>'
  wait "$sub"
  assert_contains "bang keeps what was typed so far" "long replacement" "$(saved_buffer atm-t13b)"
  stop_nvim atm-t13b

  # a late call after the stop is a failed call, never a hang
  start_nvim atm-t13c demo/README.md -c 'AgentType' || return 1
  remote atm-t13c ':AgentTypeStop<CR>'
  sleep 0.4
  atm push --claim 1 --expect "Hello" --text "late" >"$ART/t13d.out" 2>&1
  assert_eq "late push is a failed tool call" "3" "$?"
  assert_contains "late push explains why" "not active" "$(cat "$ART/t13d.out")"
  stop_nvim atm-t13c

  # stopping with an unsettled approve-mode edit puts it back
  start_nvim atm-t13d demo/README.md -c 'AgentType' -c 'AgentTypeApprove approve' || return 1
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." --text "never settled" >/dev/null 2>&1
  assert_eq "pending edit landed" "1" "$(atm status --json | jget edits_pending)"
  remote atm-t13d ':AgentTypeStop<CR>'
  sleep 0.5
  assert_contains "stop undid the pending edit" "Hello from the human." "$(saved_buffer atm-t13d)"
  stop_nvim atm-t13d
}

# ------------------------------------------------------- agent notes
t_note() {
  start_nvim atm-t14 demo/README.md -c 'AgentType' || return 1
  local cid
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." --text "Hello from the agent." \
    --note "saying hello back" >"$ART/t14a.out" 2>&1
  assert_eq "write with a note" "0" "$?"
  assert_eq "the note was flashed (published in state)" "saying hello back" \
    "$(atm status --json | jf note.text)"

  # notes are capped at 80 bytes, like everything else in the protocol
  cid="$(claim_id "Hello from the agent.")"
  atm push --claim "$cid" --expect "Hello from the agent." --text "Hi." \
    --note "$(python3 -c 'print("x" * 81)')" >"$ART/t14b.out" 2>&1
  assert_eq "oversized note is refused" "1" "$?"
  assert_contains "size limit reason" "too_large" "$(cat "$ART/t14b.out")"
  assert_eq "note limit published in state" "80" \
    "$(atm status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["limits"]["note_bytes"])')"

  # a comment alone can be the whole answer: nothing is typed
  local before
  before="$(buffer)"
  atm note "it greets the reader" >"$ART/t14c.out" 2>&1
  assert_eq "a note-only answer" "0" "$?"
  assert_eq "a note-only answer leaves the buffer as it was" "$before" "$(buffer)"
  assert_eq "the comment is shown" "it greets the reader" "$(atm status --json | jf note.text)"
  assert_contains "the comment is journalled in events.log" "agent: it greets the reader" \
    "$(cat "$STATE/events.log")"
  atm note "$(python3 -c 'print("x" * 81)')" >"$ART/t14d.out" 2>&1
  assert_contains "an oversized comment is refused" "too_large" "$(cat "$ART/t14d.out")"
  stop_nvim atm-t14
}

# ------------------------------------------- limits and missing preconditions
t_limits() {
  start_nvim atm-t15 demo/README.md -c 'AgentType' || return 1
  local cid
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." \
    --text "$(python3 -c 'print("x" * 5000)')" >"$ART/t15a.out" 2>&1
  assert_eq "oversized push is rejected" "1" "$?"
  assert_contains "size limit reason" "too_large" "$(cat "$ART/t15a.out")"
  assert_not_contains "oversized push changed nothing" "xxxx" "$(buffer)"
  atm release --claim "$cid" >/dev/null 2>&1

  atm push --expect "Hello from the human." --text "too early" >"$ART/t15b.out" 2>&1
  assert_eq "pushing before any claim is refused at the CLI" "2" "$?"
  atm push --claim 99 --expect "Hello from the human." --text "too early" >"$ART/t15b.out" 2>&1
  assert_eq "pushing with no such claim is refused" "1" "$?"
  assert_contains "refusal explains the claim comes first" "no_such_claim" "$(cat "$ART/t15b.out")"

  remote atm-t15 ':e demo/RECORDING.md<CR>'
  remote atm-t15 ':AgentType two buffers now<CR>'
  wait_for "second buffer shared" 100 bash -c 'bin/atm buffers | grep -q RECORDING'
  atm claim --expect "Hello from the human." >"$ART/t15c.out" 2>&1
  assert_eq "without --buffer the claim targets the buffer changed last" "1" "$?"
  assert_contains "so text of the other buffer is not found there" "stale_text" "$(cat "$ART/t15c.out")"
  cid="$(claim_id "Errors come back as plain text")"
  atm push --claim "$cid" --expect "Errors come back as plain text" \
    --text "Errors come back as JSON" >"$ART/t15d.out" 2>&1
  assert_eq "text of that buffer is found" "0" "$?"
  assert_contains "landed in that buffer" "come back as JSON" "$(atm cat RECORDING.md)"
  stop_nvim atm-t15
}

# ------------------------------------------- typing animation and its bounds
t_typing_speed() {
  # animated: 80 ms/char, capped at the default 700 ms per write
  start_nvim atm-t17 demo/README.md -c 'lua vim.g.agent_type_typing_ms = 80' -c 'AgentType' || return 1
  local t0 t1 delta cid
  cid="$(claim_id "Hello from the human.")"
  t0="$(now_ms)"
  atm push --claim "$cid" --expect "Hello from the human." --text "abcdefghijklmnopqrst" \
    >/dev/null 2>&1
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
  start_nvim atm-t17b demo/README.md -c 'lua vim.g.agent_type_typing_ms = 0' -c 'AgentType' || return 1
  cid="$(claim_id "Hello from the human.")"
  t0="$(now_ms)"
  atm push --claim "$cid" --expect "Hello from the human." --text "abcdefghijklmnopqrst" \
    >/dev/null 2>&1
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
  start_nvim atm-t18 demo/README.md -c 'AgentType' || return 1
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
    # fresh session: the first claim gets id 1
    call(2, "atm_claim", {"expect": "Hello from the human."}),
    call(3, "atm_push", {"claim": 1, "expect": "Hello from the human.",
                         "text": "via mcp", "note": "via mcp"}),
    call(4, "atm_cat", {"buffer": "README.md"}),
    call(5, "atm_changes", {}),
    call(6, "atm_note", {"note": "nothing pending"}),
    call(7, "atm_claim", {"expect": "not there"}),
    call(8, "atm_push", {"claim": 99, "expect": "not there", "text": "x"}),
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
assert tools == {"atm_status", "atm_buffers", "atm_cat", "atm_changes", "atm_consume",
                 "atm_claim", "atm_push", "atm_release", "atm_note",
                 "atm_notifications", "atm_wait"}, tools
assert "README.md" in replies[1]["result"]["content"][0]["text"], replies[1]
assert json.loads(replies[2]["result"]["content"][0]["text"])["claim_id"] == 1, replies[2]
assert json.loads(replies[3]["result"]["content"][0]["text"])["ok"] is True, replies[3]
assert "via mcp" in replies[4]["result"]["content"][0]["text"], replies[4]
assert "no unread changes" in replies[5]["result"]["content"][0]["text"], replies[5]
assert json.loads(replies[6]["result"]["content"][0]["text"])["ok"] is True, replies[6]
assert replies[7]["result"].get("isError") is True, replies[7]
assert "stale_text" in replies[7]["result"]["content"][0]["text"], replies[7]
assert replies[8]["result"].get("isError") is True, replies[8]
assert "no_such_claim" in replies[8]["result"]["content"][0]["text"], replies[8]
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
  say ":AgentType starts the session and registers the MCP; a range or prompt asks"

  # restart the session with MCP wiring enabled, in /state/$2 (the sandbox
  # turns wiring off so tests never touch the mounted repo)
  mcp_restart() { # $1=container, $2=root dir under /state, $3=g:agent_type_mcp value or ""
    remote "$1" ':AgentTypeStop<CR>'
    sleep 0.5
    local setting=":unlet! g:agent_type_mcp"
    [ -n "$3" ] && setting=":let g:agent_type_mcp = \"$3\""
    remote "$1" "$setting | let g:agent_type_mcp_root = \"/state/$2\"<CR>"
    remote "$1" ':AgentType<CR>'
  }

  # (a) :AgentType starts the session
  start_nvim atm-t20 demo/README.md -c 'AgentType' || return 1
  assert_eq ":AgentType started the session" "True" "$(atm status --json | jget active)"

  # (b) g:agent_type_mcp picks the harness without asking: claude only
  mcp_restart atm-t20 mcp-claude claude
  wait_for "claude configs written" 100 test -f "$STATE/mcp-claude/.mcp.json"
  assert_eq "claude settings written" "yes" \
    "$([ -f "$STATE/mcp-claude/.claude/settings.json" ] && echo yes || echo no)"
  assert_eq "opencode NOT written for harness claude" "no" \
    "$([ -f "$STATE/mcp-claude/.opencode/opencode.json" ] && echo yes || echo no)"
  python3 - "$STATE/mcp-claude" >"$ART/t20a.out" 2>&1 <<'EOF2'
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
EOF2
  assert_eq "claude wiring verified" "0" "$?"
  assert_contains "claude wiring evidence" "claude wiring ok" "$(cat "$ART/t20a.out")"
  # stopping the session removes the wiring again
  remote atm-t20 ':AgentTypeStop<CR>'
  wait_for "stop removed the claude wiring" 100 test ! -e "$STATE/mcp-claude/.mcp.json"
  assert_eq "stop removed .claude/settings.json" "no" \
    "$([ -e "$STATE/mcp-claude/.claude" ] && echo yes || echo no)"

  # (c) detection: an .opencode dir (and nothing claude) -> opencode only
  mkdir -p "$STATE/mcp-oc/.opencode"
  mcp_restart atm-t20 mcp-oc ""
  wait_for "opencode config written by detection" 100 \
    test -f "$STATE/mcp-oc/.opencode/opencode.json"
  assert_eq "claude NOT written by opencode detection" "no" \
    "$([ -f "$STATE/mcp-oc/.mcp.json" ] && echo yes || echo no)"

  # (d) detection: both markers -> both harnesses
  mkdir -p "$STATE/mcp-both/.claude" "$STATE/mcp-both/.opencode"
  mcp_restart atm-t20 mcp-both ""
  wait_for "claude config written (both)" 100 test -f "$STATE/mcp-both/.mcp.json"
  assert_eq "opencode config written too (both)" "yes" \
    "$([ -f "$STATE/mcp-both/.opencode/opencode.json" ] && echo yes || echo no)"

  # (e) already wired (no .claude dir): kept as it is, and kept on stop
  mkdir -p "$STATE/mcp-pre"
  printf '%s\n' '{"mcpServers": {"agent-type": {"command": "atm", "args": ["mcp"]}}}' \
    >"$STATE/mcp-pre/.mcp.json"
  mcp_restart atm-t20 mcp-pre ""
  wait_for "existing wiring detected and refreshed" 100 \
    test -f "$STATE/mcp-pre/.claude/settings.json"
  remote atm-t20 ':AgentTypeStop<CR>'
  sleep 1
  assert_contains "wiring that was there before survives the stop" "agent-type" \
    "$(cat "$STATE/mcp-pre/.mcp.json")"

  # (f) no setup found: a popup asks; "none" writes nothing
  mkdir -p "$STATE/mcp-ask" "$STATE/mcp-none"
  mcp_restart atm-t20 mcp-none ""
  sleep 0.5
  remote atm-t20 '4<CR>'
  sleep 1
  assert_eq "choosing none writes nothing" "no" \
    "$([ -f "$STATE/mcp-none/.mcp.json" ] || [ -f "$STATE/mcp-none/.opencode/opencode.json" ] && echo yes || echo no)"
  #     ...and picking opencode writes opencode
  mcp_restart atm-t20 mcp-ask ""
  sleep 0.5
  remote atm-t20 '2<CR>'
  wait_for "the popup choice wired opencode" 100 test -f "$STATE/mcp-ask/.opencode/opencode.json"
  assert_eq "the popup choice did not wire claude" "no" \
    "$([ -f "$STATE/mcp-ask/.mcp.json" ] && echo yes || echo no)"
  stop_nvim atm-t20

  # (g) reentrant: a crashed session's wiring is removed by the next session's stop
  start_nvim atm-t20e demo/README.md -c 'AgentType' || return 1
  mcp_restart atm-t20e mcp-crash claude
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

  # (h) :AgentType <prompt> starts the session when none is running
  rm -rf "$STATE"
  mkdir -p "$STATE"
  ALL_CONTAINERS+=("atm-t20f")
  ATM_CONTAINER=atm-t20f "$REPO/sandbox/nvim-docker" nvim --headless demo/README.md \
    --listen "$SOCK" >/dev/null 2>&1 &
  NVIM_JOB=$!
  wait_for "nvim up without a session" 100 test -S "$STATE/nvim.sock"
  assert_eq "no session before the ask" "3" "$(atm status >/dev/null 2>&1; printf '%s' "$?")"
  remote atm-t20f ':AgentType is this the demo file?<CR>'
  wait_for "the ask started the session" 100 bash -c 'bin/atm status >/dev/null 2>&1'
  wait_for "the ask was recorded" 100 in_changes "demo file"
  stop_nvim atm-t20f
}

# ------------------------------------------------- approve mode (post-edit settle)
t_approve() {
  start_nvim atm-t22 demo/README.md -c 'AgentType' -c 'AgentTypeApprove approve' || return 1
  assert_eq "approve mode is opt-in" "approve" "$(atm status --json | jget mode)"
  local cid
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." --text "Hello from the agent." \
    >"$ART/t22a.json" 2>&1
  assert_eq "claimed push lands in approve mode" "0" "$?"
  assert_eq "push answers pending_approval" "True" "$(jf pending_approval <"$ART/t22a.json")"
  assert_contains "text is already in the buffer" "Hello from the agent." "$(buffer)"
  assert_eq "region awaits approval" "pending" "$(region_status "$cid")"
  assert_eq "state counts the pending edit" "1" "$(atm status --json | jget edits_pending)"
  assert_contains "edit_pending is in the feed" '"kind": "edit_pending"' "$(atm notifications)"

  # hover the cursor in the region: the hint shows, undo takes it back
  remote atm-t22 ':13<CR>'
  remote atm-t22 '0'
  sleep 0.5
  local hints
  hints="$(rexpr atm-t22 'luaeval("#vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_create_namespace(\"agent_type\"), 0, -1, {})")')"
  if [ "$hints" -ge 1 ] 2>/dev/null; then
    pass "approve hint extmark shown with cursor in region ($hints)"
  else
    fail_test "approve hint missing (got [$hints])"
  fi
  remote atm-t22 ':AgentTypeUndo<CR>'
  sleep 0.5
  assert_contains "undo restored the original text" "Hello from the human." "$(line 13)"
  assert_eq "no pending edits after undo" "0" "$(atm status --json | jget edits_pending)"
  assert_eq "region gone after undo" "None" "$(region_status "$cid")"
  assert_contains "edit_undone is in the feed" '"kind": "edit_undone"' "$(atm notifications)"

  # again, then approve: text stays, region becomes sticky
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." --text "Hello from the agent." \
    >/dev/null 2>&1
  remote atm-t22 ':13<CR>'
  remote atm-t22 '0'
  remote atm-t22 ':AgentTypeApprove<CR>'
  sleep 0.5
  assert_eq "no pending edits after approve" "0" "$(atm status --json | jget edits_pending)"
  assert_eq "approved region is sticky" "sticky" "$(region_status "$cid")"
  assert_contains "approved text stays" "Hello from the agent." "$(line 13)"
  assert_contains "edit_approved is in the feed" '"kind": "edit_approved"' "$(atm notifications)"

  # in auto mode a human edit inside a sticky region clears its gutter too
  remote atm-t22 ':AgentTypeApprove auto<CR>'
  cid="$(claim_id "Hello from the agent.")"
  atm push --claim "$cid" --expect "Hello from the agent." --text "Hello again." >/dev/null 2>&1
  assert_eq "auto write is sticky" "sticky" "$(region_status "$cid")"
  remote atm-t22 ':13<CR>'
  remote atm-t22 'A'
  remote atm-t22 '!'
  remote atm-t22 '<Esc>'
  sleep 1
  assert_eq "human edit inside cleared the sticky gutter" "None" "$(region_status "$cid")"

  # saving settles a pending edit onto disk (pending -> sticky); a second
  # save then clears the sticky gutter. Saved via :saveas into /state so
  # the mounted repo file stays untouched.
  remote atm-t22 ':AgentTypeApprove approve<CR>'
  cid="$(claim_id "Hello again.!")"
  atm push --claim "$cid" --expect "Hello again.!" --text "Hello saved." >/dev/null 2>&1
  assert_eq "edit pending before save" "pending" "$(region_status "$cid")"
  remote atm-t22 ':saveas /state/saved-copy.md<CR>'
  sleep 0.8
  assert_eq "save settled pending to sticky" "sticky" "$(region_status "$cid")"
  assert_contains "edit_saved is in the feed" '"kind": "edit_saved"' "$(atm notifications)"
  remote atm-t22 ':w<CR>'
  sleep 0.8
  assert_eq "second save cleared the sticky gutter" "None" "$(region_status "$cid")"
  stop_nvim atm-t22
}

t_view_kept() {
  say "the agent typing above the human's cursor never moves the human's line on screen"
  start_nvim atm-t21 demo/README.md -c 'AgentType' || return 1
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
  local cid
  cid="$(claim_id "Hello from the human.")"
  atm push --claim "$cid" --expect "Hello from the human." \
    --text $'Hello from the agent.\nline a\nline b\nline c\nline d\nline e' >"$ART/t21a.json" 2>&1
  assert_eq "push above the human succeeded" "0" "$?"
  assert_eq "human still on the same text" "pad 7" "$("${rexpr[@]}" 'getline(".")')"
  assert_eq "human line stayed on its screen row while lines were added" "$before_row" \
    "$("${rexpr[@]}" 'winline()')"

  # and lines removed above the human's line
  cid="$(claim_id $'line a\nline b\nline c\n')"
  atm push --claim "$cid" --expect $'line a\nline b\nline c\n' --text "" >"$ART/t21b.json" 2>&1
  assert_eq "delete above the human succeeded" "0" "$?"
  assert_eq "human still on the same text after the delete" "pad 7" "$("${rexpr[@]}" 'getline(".")')"
  assert_eq "human line stayed on its screen row while lines were removed" "$before_row" \
    "$("${rexpr[@]}" 'winline()')"
  stop_nvim atm-t21
}

SCENARIOS=(t_iso t_start t_push t_stale t_interrupt t_changes t_ask t_buffers t_ambiguous t_wait t_undo t_stop t_note t_limits t_typing_speed t_mcp_live t_install_mcp t_mcp_cmd t_view_kept t_approve)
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
