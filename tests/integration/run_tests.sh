#!/usr/bin/env bash
# End-to-end integration tests: real nvim in the docker sandbox on one side,
# the real agent tooling on the other. The agent is faked deterministically
# (tests/integration/fake_agent.py) through the exact tool calls a real agent
# window would make (bin/atm / bin/atm-mcp / python.atm_core).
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

# ---------------------------------------------------------------- iso layout
t_iso() {
  say "nvim file placement: XDG defaults, one-time config in temp"
  ALL_CONTAINERS+=("atm-iso")
  ATM_CONTAINER=atm-iso "$REPO/bin/nvim-docker" nvim --headless \
    -c 'lua print("CFG=" .. vim.fn.stdpath("config")); print("DATA=" .. vim.fn.stdpath("data")); print("STATE=" .. vim.fn.stdpath("state")); print("CACHE=" .. vim.fn.stdpath("cache")); print("SHA=" .. vim.fn.sha256("/workspace"):sub(1, 12))' \
    -c 'qa!' >"$ART/iso.out" 2>&1
  local out
  out="$(cat "$ART/iso.out")"
  assert_contains "config is one-time, in temp" "CFG=/tmp/atmcfg" "$out"
  assert_contains "data at XDG default in container home" "DATA=/tmp/atm-home/.local/share/nvim" "$out"
  assert_contains "state at XDG default in container home" "STATE=/tmp/atm-home/.local/state/nvim" "$out"
  assert_contains "cache at XDG default in container home" "CACHE=/tmp/atm-home/.cache/nvim" "$out"
  local py_sha lua_sha
  py_sha="$(python3 -c "import hashlib; print(hashlib.sha256(b'/workspace').hexdigest()[:12])")"
  lua_sha="$(sed -n 's/^SHA=//p' "$ART/iso.out")"
  assert_eq "sha256 key parity lua vs python (linux/mac same formula)" "$py_sha" "$lua_sha"
  assert_not_contains "no stray config in the repo" "CFG=/workspace" "$out"
}

# ------------------------------------------------------------------- session
t_start_auto() {
  start_nvim atm-t2 demo/README.md -c 'AgentTypeStart auto' || return 1
  assert_eq "mode is auto" "auto" "$(atm status --json | jget mode)"
  assert_eq "revision starts at 0" "0" "$(atm status --json | jget revision)"
  assert_eq "lines counted" "13" "$(atm status --json | jget lines)"
  if cmp -s <(atm cat) demo/README.md; then
    pass "atm cat equals the file content"
  else
    fail_test "atm cat differs from the file on disk"
  fi
  assert_contains "session_start notification" '"kind": "session_start"' "$(atm notifications)"
  assert_contains "session_start in audit log" "session_start" "$(cat "$STATE/events.log")"
  # the agent briefing: nvim tells the agent where to look and how to call it
  assert_eq "agent briefing written" "yes" "$([ -f "$STATE/AGENT.md" ] && echo yes || echo no)"
  assert_contains "briefing points at the repo CLI" "$REPO/bin/atm status" "$(cat "$STATE/AGENT.md")"
  assert_contains "briefing names the session dir" "$STATE" "$(cat "$STATE/AGENT.md")"
  assert_contains "briefing explains watch" "watch" "$(cat "$STATE/AGENT.md")"
  stop_nvim atm-t2
}

# --------------------------------------------------------- word-by-word live
t_type_words() {
  start_nvim atm-t3 demo/README.md -c 'AgentTypeStart auto' || return 1
  # the agent moves to the end of line 13, then types word by word
  python3 tests/integration/fake_agent.py \
    --sentence " The agent is typing live." \
    --goto-line 13 --delay-ms 150 --out "$ART/t3.jsonl" >"$ART/t3.out" 2>&1 &
  local fake=$!
  # LIVE proof: the words show up in the buffer while the agent is still typing
  wait_for "first words visible in the live buffer" 100 bash -c \
    'bin/atm cat | grep -q " The agent"'
  wait "$fake"
  assert_eq "fake agent exit code" "0" "$?"
  assert_contains "every word applied, nonces distinct" '"distinct_nonces": true' "$(cat "$ART/t3.out")"
  assert_contains "sentence landed in buffer" \
    "Hello from the human. The agent is typing live." "$(atm cat)"
  assert_eq "revision == number of inserts (move is free)" "6" "$(atm status --json | jget revision)"
  assert_eq "caret advanced past the sentence" "13,47" \
    "$(atm status --json | jget caret | tr -d '[] ')"
  assert_eq "audit log: one move" "1" "$(grep -c $'\tmove\t' "$STATE/events.log")"
  assert_eq "audit log: six inserts" "6" "$(grep -c $'\tinsert\t' "$STATE/events.log")"
  stop_nvim atm-t3
}

# --------------------------------------------------------- stale nonce fails
t_stale_nonce() {
  start_nvim atm-t4 demo/README.md -c 'AgentTypeStart auto' || return 1
  local old_nonce
  old_nonce="$(atm status --json | jget nonce)"
  # a content op rotates the nonce (move would not: it changes no content)
  atm submit insert --text "first " >/dev/null
  assert_eq "content op applied" "0" "$?"
  assert_eq "revision bumped by the content op" "1" "$(atm status --json | jget revision)"
  local out
  out="$(atm submit insert --text "stale " --nonce "$old_nonce" 2>&1)"
  assert_eq "submit with the OLD nonce is a failed tool call" "1" "$?"
  assert_contains "error names the reason" "stale_nonce" "$out"
  assert_eq "revision untouched by the rejected op" "1" "$(atm status --json | jget revision)"
  assert_not_contains "rejected text NOT in buffer" "stale " "$(atm cat)"
  stop_nvim atm-t4
}

# ---------------------------------------------- human interrupts the agent
t_interrupt() {
  start_nvim atm-t5 demo/README.md -c 'AgentTypeStart auto' || return 1
  # the agent declares the section it is about to stream into
  atm submit region --line 13 --count 1 --text "agent stream" >/dev/null
  rm -f "$STATE/human_signal" "$STATE/agent_paused"
  # the agent reads state, then pauses (word 2); the human edits THE AGENT'S
  # ACTIVE LINE during the pause, so the agent's prepared submit MUST fail
  python3 tests/integration/fake_agent.py \
    --sentence "Agent words flow here." \
    --goto-line 13 --delay-ms 120 \
    --pause-before-word 2 --wait-file "$STATE/human_signal" \
    --pause-marker "$STATE/agent_paused" \
    --out "$ART/t5.jsonl" >"$ART/t5.out" 2>&1 &
  local fake=$!
  wait_for "agent typed the first word" 100 grep -q $'\tinsert\t' "$STATE/events.log"
  # wait until the agent is parked on a PRE-EDIT snapshot of the state
  wait_for "agent paused holding pre-edit state" 100 test -f "$STATE/agent_paused"
  # the human types INTO the line the agent is working in (line 13)
  remote atm-t5 ':13<CR>'
  remote atm-t5 'A'
  remote atm-t5 ' [human: keep the tone]'
  remote atm-t5 '<Esc>'
  wait_for "human edit landed in the agent's line" 100 bash -c \
    'bin/atm cat | grep -q "keep the tone"'
  assert_eq "interruption flag set in live state" "True" "$(atm status --json | jget interrupted)"
  assert_contains "interruption recorded in the audit log" $'interrupt\t' "$(cat "$STATE/events.log")"
  touch "$STATE/human_signal"
  wait "$fake"
  assert_eq "agent recovered and finished" "0" "$?"
  assert_contains "the interruption was reported" '"interrupted": true' "$(cat "$ART/t5.jsonl")"
  assert_contains "interruption reason is stale_nonce" "stale_nonce" "$(cat "$ART/t5.jsonl")"
  assert_contains "agent re-read state and retried" '"retried": true' "$(cat "$ART/t5.jsonl")"
  assert_contains "agent text landed in its line" "Hello from the human.Agent words flow here." "$(atm cat)"
  assert_contains "human note coexists in the same line" "keep the tone" "$(atm cat)"
  assert_eq "interruption cleared after recovery" "False" "$(atm status --json | jget interrupted)"
  # an interruption cancels the in-flight write but never reverts the section
  assert_eq "interruption did not revert the section" "True" "$(atm status --json | jget restorable)"
  assert_eq "region still declared after interruption" "[13,13]" \
    "$(atm status --json | jget region | tr -d ' ')"
  assert_contains "human edit is in the audit log" "human_edit" "$(cat "$STATE/events.log")"
  # buffered notifications: a burst of keystrokes => ONE human_edit notice
  # (nvim debounces the feed; give the 400ms flush time to land)
  wait_for "human_edit notification flushed" 100 sh -c \
    'bin/atm notifications | grep -q "\"kind\": \"human_edit\""'
  assert_eq "typing burst coalesced into one notification" "1" \
    "$(atm notifications | grep -c '"kind": "human_edit"')"
  local watched
  watched="$(atm watch --after 1 --timeout 5)"
  assert_contains "atm watch surfaces the human edit" '"kind": "human_edit"' "$watched"
  stop_nvim atm-t5
}

# ------------------------------------------- edits elsewhere do NOT interrupt
t_soft_edit() {
  start_nvim atm-t14 demo/README.md -c 'AgentTypeStart auto' || return 1
  # the agent claims lines 10-12 as its region, with its caret parked outside
  atm submit region --line 10 --count 3 --text "working the notes" >/dev/null
  atm submit move --line 13 --col 21 >/dev/null
  local nonce
  nonce="$(atm status --json | jget nonce)"

  # OUTSIDE the claimed region: no interruption, prepared ops still apply
  remote atm-t14 'Gohuman edits elsewhere<Esc>'
  wait_for "human edit landed outside the region" 100 bash -c \
    'bin/atm cat | grep -q "human edits elsewhere"'
  assert_eq "no interruption outside the claimed region" "False" \
    "$(atm status --json | jget interrupted)"
  atm submit insert --text "still " --nonce "$nonce" >"$ART/t14.out" 2>&1
  assert_eq "pre-edited submit still applies" "0" "$?"
  wait_for "human_edit notification flushed" 100 sh -c \
    'bin/atm notifications | grep -q "\"kind\": \"human_edit\""'
  assert_contains "human notified anyway" '"kind": "human_edit"' "$(atm notifications)"
  assert_eq "interruption flag still clear" "False" "$(atm status --json | jget interrupted)"

  # INSIDE the claimed region (not the caret line): that IS an interruption
  local nonce2
  nonce2="$(atm status --json | jget nonce)"
  remote atm-t14 ':11<CR>'
  remote atm-t14 'A'
  remote atm-t14 ' human tweak inside the region'
  remote atm-t14 '<Esc>'
  wait_for "human edit landed inside the region" 100 bash -c \
    'bin/atm cat | grep -q "human tweak inside the region"'
  assert_eq "typing in the claimed region interrupts" "True" \
    "$(atm status --json | jget interrupted)"
  assert_contains "interruption recorded as region-scoped" "region" "$(cat "$STATE/events.log")"
  atm submit insert --text "stale " --nonce "$nonce2" >"$ART/t14b.out" 2>&1
  assert_eq "op prepared before the in-region edit is refused" "1" "$?"
  assert_contains "refusal names stale_nonce" "stale_nonce" "$(cat "$ART/t14b.out")"
  stop_nvim atm-t14
}

# ------------------------------------------------------------- review prompt
t_review() {
  start_nvim atm-t6 demo/README.md -c 'AgentTypeStart' || return 1
  assert_eq "default mode is review" "review" "$(atm status --json | jget mode)"

  # (a) nothing happens until the human accepts (keypress y in the prompt)
  atm submit insert --text "reviewed " --timeout 30 >"$ART/t6a.out" 2>&1 &
  local sub=$!
  sleep 0.8
  if [ -f "$STATE/resp-000001.json" ]; then
    fail_test "edit applied without human confirmation"
  else
    pass "edit waits for the human (review mode)"
  fi
  remote atm-t6 'y'
  wait "$sub"
  assert_eq "accepted edit exit code" "0" "$?"
  assert_contains "accepted edit response" '"ok": true' "$(cat "$ART/t6a.out")"
  assert_contains "accepted text in buffer" "reviewed " "$(atm cat)"

  # (b) reject
  atm submit insert --text "rejected " --timeout 30 >"$ART/t6b.out" 2>&1 &
  sub=$!
  sleep 0.8
  remote atm-t6 'n'
  wait "$sub"
  assert_eq "rejected edit exit code" "1" "$?"
  assert_contains "rejection reason" "rejected_by_user" "$(cat "$ART/t6b.out")"
  assert_not_contains "rejected text NOT in buffer" "rejected " "$(atm cat)"

  # (c) accept-all switches to auto mode and applies the pending edit
  atm submit insert --text "autoword " --timeout 30 >"$ART/t6c.out" 2>&1 &
  sub=$!
  sleep 0.8
  remote atm-t6 'a'
  wait "$sub"
  assert_eq "accept-all exit code" "0" "$?"
  assert_eq "mode switched to auto" "auto" "$(atm status --json | jget mode)"
  assert_contains "autoword applied" "autoword " "$(atm cat)"

  # (d) auto mode applies directly, no prompt
  atm type "direct " >"$ART/t6d.out" 2>&1
  assert_eq "auto mode direct apply" "0" "$?"

  # (e) back to review; decide via :AgentTypeAnswer (no focus needed)
  remote atm-t6 ':AgentTypeMode review<CR>'
  atm submit insert --text "answered " --timeout 30 >"$ART/t6e.out" 2>&1 &
  sub=$!
  sleep 0.8
  remote atm-t6 ':AgentTypeAnswer y<CR>'
  wait "$sub"
  assert_eq "answer-by-command exit code" "0" "$?"
  assert_contains "answered text in buffer" "answered " "$(atm cat)"
  stop_nvim atm-t6
}

# ------------------------------------------------------------------ ops soup
t_ops() {
  start_nvim atm-t7 demo/README.md -c 'AgentTypeStart auto' || return 1

  atm submit move --line 1 --col 0 >/dev/null
  assert_eq "move ok" "0" "$?"
  assert_eq "move does not bump revision" "0" "$(atm status --json | jget revision)"

  atm submit insert_at --line 1 --col 0 --text "HDR " >/dev/null
  assert_eq "insert_at ok" "0" "$?"
  assert_contains "insert_at landed at the top" "HDR # agent-type-with-me demo document" "$(atm cat)"

  atm submit backspace --count 4 >/dev/null
  assert_eq "backspace ok" "0" "$?"
  assert_not_contains "backspace removed the prefix" "HDR # agent-type-with-me" "$(atm cat)"

  atm submit replace_line --line 5 --text "## Notes (agent edited)" >/dev/null
  assert_eq "replace_line ok" "0" "$?"
  assert_contains "replace_line landed" "## Notes (agent edited)" "$(atm cat)"

  atm submit delete_line --line 5 >/dev/null
  assert_eq "delete_line ok" "0" "$?"
  assert_not_contains "delete_line removed the line" "Notes (agent edited)" "$(atm cat)"

  atm submit insert --text "$(python3 -c 'print("x" * 300)')" >"$ART/t7big.out" 2>&1
  assert_eq "oversized insert is rejected" "1" "$?"
  assert_contains "size limit reason" "too_large" "$(cat "$ART/t7big.out")"

  atm submit insert_at --line 999 --col 0 --text hi >"$ART/t7oor.out" 2>&1
  assert_eq "out-of-range insert rejected" "1" "$?"
  assert_contains "range reason" "line_out_of_range" "$(cat "$ART/t7oor.out")"

  atm submit move --line 1 --col 0 >/dev/null
  atm submit backspace --count 3 >"$ART/t7bs.out" 2>&1
  assert_eq "backspace at line start rejected" "1" "$?"
  assert_contains "line-start reason" "backspace_at_line_start" "$(cat "$ART/t7bs.out")"

  # unknown op through the raw protocol (CLI choices would catch it earlier)
  python3 -c '
import sys
sys.path.insert(0, "python")
import atm_core as core
try:
    core.raise_on_reject(core.submit(core.find_dir(None), "bogus", {}, timeout=5))
    sys.exit("bogus op unexpectedly applied")
except core.AtmError as exc:
    assert "unknown_op" in str(exc), str(exc)
' >"$ART/t7unk.out" 2>&1
  assert_eq "unknown op rejected by the plugin" "0" "$?"

  # replayed seq is stale
  python3 -c '
import sys
sys.path.insert(0, "python")
import atm_core as core
resp = core.submit(core.find_dir(None), "insert", {"text": "x "}, expect={"seq": 1}, timeout=5)
assert resp["ok"] is False and resp["error"] == "stale_seq", resp
print("stale_seq ok")
' >"$ART/t7seq.out" 2>&1
  assert_eq "replayed seq rejected" "0" "$?"
  assert_contains "stale_seq reason present" "stale_seq ok" "$(cat "$ART/t7seq.out")"
  stop_nvim atm-t7
}

# ---------------------------------------------------------------------- diff
t_diff() {
  start_nvim atm-t8 demo/README.md -c 'AgentTypeStart auto' || return 1

  cat >"$ART/d1.patch" <<'EOF'
--- a/demo/README.md
+++ b/demo/README.md
@@ -13 +13 @@
-Hello from the human.
+Hello from the agent (patched by a unified diff).
EOF
  atm submit apply_diff --file "$ART/d1.patch" >"$ART/t8a.out" 2>&1
  assert_eq "diff applied" "0" "$?"
  assert_contains "patched line in buffer" \
    "Hello from the agent (patched by a unified diff)." "$(atm cat)"
  assert_eq "one revision per diff" "1" "$(atm status --json | jget revision)"

  # same diff again: context no longer matches -> rejected, buffer untouched
  atm submit apply_diff --file "$ART/d1.patch" >"$ART/t8b.out" 2>&1
  assert_eq "mismatched diff rejected" "1" "$?"
  assert_contains "context mismatch reason" "context_mismatch" "$(cat "$ART/t8b.out")"
  assert_eq "revision untouched by rejected diff" "1" "$(atm status --json | jget revision)"

  cat >"$ART/d2.patch" <<'EOF'
--- a/demo/README.md
+++ b/demo/README.md
@@ -1 +1 @@
-# agent-type-with-me demo document
+# agent-type-with-me demo document (co-edited)
@@ -3 +3 @@
-This buffer is what the human and the agent edit together, live.
+This buffer is what the human and the agent edit together, LIVE, via diffs.
EOF
  atm submit apply_diff --file "$ART/d2.patch" >"$ART/t8c.out" 2>&1
  assert_eq "multi-hunk diff applied" "0" "$?"
  assert_contains "hunk 1 applied" "demo document (co-edited)" "$(atm cat)"
  assert_contains "hunk 2 applied" "together, LIVE, via diffs." "$(atm cat)"
  assert_eq "one revision for the whole multi-hunk diff" "2" "$(atm status --json | jget revision)"
  stop_nvim atm-t8
}

# ---------------------------------------------------------------- human undo
t_undo() {
  start_nvim atm-t9 demo/README.md -c 'AgentTypeStart auto' || return 1
  python3 tests/integration/fake_agent.py \
    --sentence "one two three." --goto-line 13 --delay-ms 60 \
    >"$ART/t9.out" 2>&1
  assert_eq "agent typed three words" "0" "$?"
  assert_contains "words in buffer" "Hello from the human.one two three." "$(atm cat)"

  # the human hits u: nvim's own undo reverts exactly the last agent op
  remote atm-t9 'u'
  sleep 0.3
  assert_contains "last agent op reverted by human undo" "one two" "$(atm cat)"
  assert_not_contains "last word gone" "one two three." "$(atm cat)"
  assert_contains "undo counted as a human edit in the audit log" "human_edit" "$(cat "$STATE/events.log")"
  assert_contains "agent gets notified of the undo" '"kind": "human_edit"' "$(atm notifications)"
  stop_nvim atm-t9
}

# ---------------------------------------------------------------- stop cleanly
t_stop() {
  start_nvim atm-t10 demo/README.md -c 'AgentTypeStart auto' || return 1
  remote atm-t10 ':AgentTypeStop<CR>'
  sleep 0.3
  atm status >"$ART/t10.out" 2>&1
  assert_eq "cli sees the session stopped" "3" "$?"
  assert_contains "stopped reason reported" "user_stop" "$(atm status --json 2>/dev/null || cat "$STATE/state.json")"
  assert_contains "session_stop notification" '"kind": "session_stop"' "$(atm notifications)"
  stop_nvim atm-t10

  # bang: stop WITHOUT reverting the agent's declared section
  start_nvim atm-t10b demo/README.md -c 'AgentTypeStart auto' || return 1
  atm submit region --line 13 --count 1 --text "reworking" >/dev/null
  atm submit replace_line --line 13 --text "Keep me." >/dev/null
  remote atm-t10b ':AgentTypeStop!<CR>'
  sleep 0.4
  assert_contains "bang keeps the agent's edits" "Keep me." "$(atm cat)"
  stop_nvim atm-t10b
}

# ------------------------- stop while a section is active: abort and restore
t_abort_restore() {
  start_nvim atm-t17 demo/README.md -c 'AgentTypeStart auto' || return 1
  # the agent declares its section and edits it
  atm submit region --line 13 --count 1 --text "reworking the greeting" >/dev/null
  assert_eq "declared section is restorable" "True" "$(atm status --json | jget restorable)"
  atm submit replace_line --line 13 --text "Agent was here." >/dev/null
  assert_contains "agent edit applied" "Agent was here." "$(atm cat)"

  # the human stops: the section reverts, and the agent's calls start failing
  remote atm-t17 ':AgentTypeStop<CR>'
  sleep 0.4
  assert_contains "working section reverted" "Hello from the human." "$(atm cat)"
  assert_not_contains "agent edit gone" "Agent was here." "$(atm cat)"
  assert_contains "restore recorded in the audit log" $'\trestore\t' "$(cat "$STATE/events.log")"
  atm status >"$ART/t17.out" 2>&1
  assert_eq "session is over for the agent" "3" "$?"
  assert_contains "the abort reason is explicit" "user_abort_restored" "$(cat "$ART/t17.out")"
  atm submit insert --text "late " >"$ART/t17b.out" 2>&1
  assert_eq "late submit is a failed tool call" "3" "$?"
  assert_contains "late submit explains why" "not active" "$(cat "$ART/t17b.out")"
  stop_nvim atm-t17
}

# ------------------------------------------------- MCP server against live nvim
t_mcp_live() {
  start_nvim atm-t11 demo/README.md -c 'AgentTypeStart auto' || return 1
  python3 - >"$ART/t11.out" <<'EOF'
import json
import subprocess
import sys
from pathlib import Path

repo = Path.cwd()
calls = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
     "params": {"name": "atm_status", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
     "params": {"name": "atm_type", "arguments": {"text": "via mcp "}}},
    {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
     "params": {"name": "atm_cat", "arguments": {}}},
]
payload = "".join(json.dumps(c) + "\n" for c in calls)
proc = subprocess.run(
    [sys.executable, str(repo / "bin" / "atm-mcp")],
    input=payload, capture_output=True, text=True, timeout=60,
)
replies = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
by_id = {r["id"]: r for r in replies}
status_text = by_id[2]["result"]["content"][0]["text"]
assert json.loads(status_text)["active"] is True, status_text
type_text = by_id[3]["result"]["content"][0]["text"]
assert json.loads(type_text)["ok"] is True, type_text
cat_text = json.loads(by_id[4]["result"]["content"][0]["text"])["content"]
assert "via mcp" in cat_text, cat_text
print("mcp live ok")
EOF
  assert_eq "mcp tools drove the live buffer" "0" "$?"
  assert_contains "mcp evidence line" "mcp live ok" "$(cat "$ART/t11.out")"
  assert_contains "mcp-typed text in buffer" "via mcp " "$(atm cat)"
  stop_nvim atm-t11
}

# ------------------------------------------------- marked text (selection)
t_selection() {
  start_nvim atm-t12 demo/README.md -c 'AgentTypeStart auto' || return 1
  remote atm-t12 ':13<CR>'
  remote atm-t12 'V'
  remote atm-t12 '<Esc>'
  wait_for "human marked line 13 (linewise)" 100 python3 -c '
import json, os
state = json.load(open(os.path.join(os.environ["ATM_DIR"], "state.json")))
sel = state.get("selection")
assert sel == [13, 0, 13, 21], sel
'
  assert_contains "selection visible in atm status" "13,0 -> 13,21" "$(atm status)"
  stop_nvim atm-t12
}

# ------------------------------------------- agent declares a work section
t_region() {
  start_nvim atm-t13 demo/README.md -c 'AgentTypeStart auto' || return 1

  atm submit region --line 5 --count 3 --text "tightening the intro" >"$ART/t13a.out" 2>&1
  assert_eq "region declared" "0" "$?"
  assert_eq "region published in state" "[5,7]" "$(atm status --json | jget region | tr -d ' ')"
  assert_eq "region note published" "tightening the intro" "$(atm status --json | jget region_note)"
  assert_contains "region visible in atm status" "5-7: tightening the intro" "$(atm status)"
  assert_eq "region does not bump revision" "0" "$(atm status --json | jget revision)"

  atm submit region --line 0 >"$ART/t13b.out" 2>&1
  assert_eq "region cleared" "0" "$?"
  assert_eq "region gone from state" "None" "$(atm status --json | jget region)"

  atm submit region --line 999 --count 2 >"$ART/t13c.out" 2>&1
  assert_eq "out-of-range region rejected" "1" "$?"
  assert_contains "range reason" "line_out_of_range" "$(cat "$ART/t13c.out")"
  stop_nvim atm-t13
}

# --------------------------------------------------- agent scratch buffers
t_scratch() {
  start_nvim atm-t16 demo/README.md -c 'AgentTypeStart auto' || return 1

  atm submit scratch --style bottom --text "agent plan:
1. tighten the intro
2. update the flags" >"$ART/t16a.out" 2>&1
  assert_eq "copen-style scratch opened" "0" "$?"
  local probe
  probe="$(atm status --json | python3 -c 'import json,sys; s=json.load(sys.stdin).get("scratch") or {}; print((s.get("style") or "-"), (s.get("lines") or 0), (s.get("preview") or "-"), "yes" if s.get("win") else "no")')"
  assert_eq "scratch state (style lines preview win)" "bottom 3 agent plan: yes" "$probe"

  atm submit scratch --text "updated plan, window stays" >"$ART/t16b.out" 2>&1
  assert_eq "scratch content updated in place" "0" "$?"
  assert_contains "updated content visible" "updated plan, window stays" "$(atm status --json)"

  atm submit scratch --text "" >"$ART/t16c.out" 2>&1
  assert_eq "empty text closes the scratch" "0" "$?"
  assert_eq "scratch gone from state" "None" "$(atm status --json | jget scratch)"

  python3 -c '
import sys
sys.path.insert(0, "python")
import atm_core as core
try:
    core.raise_on_reject(core.submit(core.find_dir(None), "scratch", {"text": "x", "style": "diagonal"}, timeout=5))
    sys.exit("diagonal style unexpectedly accepted")
except core.AtmError as exc:
    assert "bad_arg_style" in str(exc), str(exc)
' >"$ART/t16d.out" 2>&1
  assert_eq "bad style rejected by the plugin" "0" "$?"
  stop_nvim atm-t16
}

# ------------------------------------- mark-and-ask (:AgentTypeAsk) flow
t_ask() {
  start_nvim atm-t15 demo/README.md -c 'AgentTypeStart auto' || return 1
  remote atm-t15 ':5<CR>V2j<Esc>'
  remote atm-t15 ':AgentTypeAsk rewrite this section tighter<CR>'
  wait_for "request recorded" 100 bash -c 'bin/atm requests | grep -q "rewrite this section tighter"'
  local req
  req="$(atm requests | head -1)"
  assert_contains "request carries the selection" '"selection": [5, 0, 7, 55]' "$req"
  assert_contains "request carries the marked content" "- The agent types word by word" "$req"
  assert_contains "prompt recorded in audit log" "human_request" "$(cat "$STATE/events.log")"
  stop_nvim atm-t15
}

# ---------------------------------------------------------------------- main
# ------------------------------------------- opt-in debug side panel
t_debug() {
  start_nvim atm-t18 demo/README.md -c 'AgentTypeStart auto' || return 1
  debug_probe() { # write the debug buffer + window count into /state
    remote atm-t18 ':lua local b=vim.fn.bufnr("agent_type://debug"); local w=0; for _,x in ipairs(vim.api.nvim_list_wins()) do if vim.api.nvim_win_get_buf(x)==b then w=w+1 end end; local f=io.open("/state/debug.txt","w"); if b == -1 then f:write("missing wins="..w) else f:write("wins="..w.."\n"..table.concat(vim.api.nvim_buf_get_lines(b,0,-1,false),"\n")) end; f:close()<CR>'
    sleep 0.3
  }

  atm submit insert --text "debugme " >/dev/null
  debug_probe
  assert_contains "debug panel is closed by default" "missing" "$(cat "$STATE/debug.txt")"

  remote atm-t18 ':AgentTypeDebug<CR>'
  sleep 0.4
  debug_probe
  local probe
  probe="$(cat "$STATE/debug.txt")"
  assert_contains "debug panel opens in a split" "wins=1" "$probe"
  assert_contains "panel shows the op the agent sent" "insert" "$probe"
  assert_contains "panel shows the answer nvim returned" "ok (revision" "$probe"

  remote atm-t18 ':AgentTypeDebug<CR>'
  sleep 0.3
  debug_probe
  assert_contains "debug panel toggles off" "wins=0" "$(cat "$STATE/debug.txt")"
  stop_nvim atm-t18
}

# ------------------------------------------- configurable typing animation
t_typing_speed() {
  now_ms() { python3 -c 'import time; print(time.monotonic_ns() // 1_000_000)'; }

  # animated: 80 ms/char, capped; one logical op = one revision
  start_nvim atm-t19 demo/README.md -c 'lua vim.g.agent_type_typing_ms = 80' -c 'AgentTypeStart auto' || return 1
  local rev0 rev1 t0 t1 delta
  rev0="$(atm status --json | jget revision)"
  t0="$(now_ms)"
  atm submit insert --text "abcdefghijklmnopqrst" >/dev/null
  t1="$(now_ms)"
  delta=$((t1 - t0))
  rev1="$(atm status --json | jget revision)"
  assert_eq "animated write bumps revision once" "$((rev0 + 1))" "$rev1"
  assert_eq "typing speed published in state" "80" \
    "$(atm status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["limits"]["typing_ms"])')"
  if [ "$delta" -ge 400 ]; then
    pass "typing animation paced the write (${delta}ms)"
  else
    fail_test "typing animation too fast: ${delta}ms"
  fi
  stop_nvim atm-t19

  # instant: speed 0 disables the animation
  start_nvim atm-t19b demo/README.md -c 'lua vim.g.agent_type_typing_ms = 0' -c 'AgentTypeStart auto' || return 1
  t0="$(now_ms)"
  atm submit insert --text "abcdefghijklmnopqrst" >/dev/null
  t1="$(now_ms)"
  delta=$((t1 - t0))
  if [ "$delta" -le 500 ]; then
    pass "typing animation disabled (${delta}ms)"
  else
    fail_test "instant write too slow: ${delta}ms"
  fi
  stop_nvim atm-t19b

  # a human keystroke mid-write stops the animation immediately (failed call)
  start_nvim atm-t19c demo/README.md -c 'lua vim.g.agent_type_typing_ms = 150' -c 'AgentTypeStart auto' || return 1
  atm submit move --line 13 --col 21 >/dev/null
  atm submit insert --text "0123456789abcdefghij" --timeout 10 >"$ART/t19.out" 2>&1 &
  local sub=$!
  sleep 0.45
  remote atm-t19c ':13<CR>'
  remote atm-t19c 'A'
  remote atm-t19c ' human interrupt'
  remote atm-t19c '<Esc>'
  wait "$sub"
  local rc=$?
  assert_eq "mid-write interruption fails the tool call" "1" "$rc"
  assert_contains "failure names the interruption" "interrupted_by_human" "$(cat "$ART/t19.out")"
  assert_eq "interruption flag set" "True" "$(atm status --json | jget interrupted)"
  assert_contains "human text survived" "human interrupt" "$(atm cat)"
  stop_nvim atm-t19c
}

SCENARIOS=(t_iso t_start_auto t_type_words t_selection t_stale_nonce t_interrupt t_soft_edit t_review t_ops t_diff t_undo t_stop t_abort_restore t_region t_scratch t_ask t_debug t_typing_speed t_mcp_live)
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
