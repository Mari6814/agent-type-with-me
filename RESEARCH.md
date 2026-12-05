# Research: ways an agent can type into the same nvim buffer as a human

Requirements gathered from the objective:

1. the human edits a buffer in nvim; the agent in another window collaborates
   on **that live buffer** — edits must appear in the human's view
   immediately, and the file on disk must not be touched by the agent;
2. the agent works through a **CLI or MCP tool surface**;
3. submissions are gated by a **state machine**: every submit must prove
   fresh knowledge of the buffer state (a nonce only a current read can
   provide); if the human interrupts, the in-flight submit **fails**;
4. the agent is **notified when the human types**, buffered so bursts do not
   wake it per keystroke;
5. preferred granularity: **word-by-word**, with diffs supported but
   size-limited;
6. sandboxing: everything runs inside this repo / a docker setup;
7. the only existing plugin allowed is **instant.nvim**.

## Candidates considered

### 1. instant.nvim (the allowed existing plugin)

Architecture (from the repository, wiki and its generated docs):

- client-server over **websockets**; the server is a broadcast relay only
  (node.js `ws_server.js`, or a built-in lua websocket server inside nvim);
- clients are **full nvim instances** running the plugin; first client shares
  via `:InstantStartSingle`, others join via `:InstantJoinSingle`;
- initial sync sends the **whole buffer content** (`MSG_TYPE.INITIAL`);
  afterwards edits flow as `MSG_TYPE.TEXT` operations through a
  **PID-based CRDT** (fractional indexing with site ids, per-character
  position identifiers), plus cursors (`TEXT`/`MARK` messages);
- no text is stored server-side; resync = stop and reconnect.

Why it does not fit this workflow:

- **No agent surface.** The only clients are nvim instances speaking the
  plugin's websocket protocol (handshake → `INFO`/`AVAILABLE`/`REQUEST` →
  `INITIAL` → CRDT `TEXT` ops with PIDs). An agent would have to emulate an
  entire instant.nvim client: websocket framing, the PID CRDT, fractional
  index generation, per-site ordering. There is no CLI, no file surface, no
  MCP anything.
- **No gating.** The CRDT model is a free-for-all by design: both sides may
  edit anywhere concurrently and the CRDT merges it. There is no notion of
  "prove you re-read the state", no per-op confirmation, no accept/reject —
  precisely the state machine required here. Conflicting concurrent typing
  interleaves character-by-character (both hands on one keyboard), with no
  way for the human to interrupt/reject an agent edit.
- **Wrong placement semantics.** It syncs buffers between two nvims; it does
  not expose "the buffer a human is editing" to an external process.
- Practical notes on this machine: the standalone node server needs
  node/npm (absent here), and the built-in nvim server works only inside an
  nvim that also plays host — neither gives the required repo-contained
  sandbox with a host-side agent tool.

Verdict: excellent for human↔human editing; **agent-hostile** for this
workflow. (It remains a good reference for buffer-attachment mechanics —
see the `on_lines` usage below, which follows the same primitive.)

### 2. Direct nvim RPC (msgpack over `--listen` socket)

nvim exposes its full API over a msgpack-rpc socket; an agent could
`nvim_buf_set_text` directly.

- pros: live-buffer semantics for free; immediate display.
- cons: **bypasses the state machine entirely** — the socket is
  all-powerful (any edit, any time, no nonce, no review gate); the client
  must implement msgpack-rpc (not stdlib-friendly for a quick agent tool);
  and there is no built-in "the human typed" feed with debouncing.

### 3. `tmux send-keys` into the nvim TUI

Faking keystrokes works visually but is UI-coupled and fragile (depends on
mode, focus, keymaps), has no programmatic validation, and gives no
protocol at all. Used here only to *drive* the human side in tests/demo
(`docker exec … tmux send-keys`), never the agent side.

### 4. Shared file + autoread/file-watching

The agent writes the file; nvim reloads it. Clobbers the human's unsaved
edits, has no review/interrupt semantics, and violates "agent interacts
with buffers, not files". Rejected outright.

### 5. Chosen: plugin-mediated file queue with a nonce-chained state machine

A small nvim plugin owns the buffer; an external agent (CLI or MCP) talks
to it through files in the XDG state dir. Files are the transport because
they work identically from any process — including across the docker
boundary via one bind mount — with zero dependencies.

## Design and how it meets each requirement

**Buffers, not files.** Ops go through `nvim_buf_set_text` /
`nvim_buf_set_lines` on the live buffer; the plugin never writes the file.
`buffer.txt` is a *snapshot* published for the agent (unsaved human edits
included); saving remains `:w`, a human action. Each op is its own undo
block, so the human can `u` away agent edits (undo is detected as a human
edit via `on_lines` — the same `nvim_buf_attach` primitive instant.nvim
uses — because `TextChanged` does not fire for undo).

**Immediate visibility.** Buffer mutation in nvim is inherently live: the
human's window redraws the moment the plugin applies the op. The tmux demo
(`make demo`) captures this mid-typing — a half-finished sentence visible
on screen with the `@agent` caret marker tracking it.

**The state machine.** `state.json` carries a `revision` and a random
`nonce`; requests must echo the current nonce (proof of a fresh read) and
carry the next `seq`. Any content change — agent op or human edit —
bumps `revision` and rotates the nonce. Consequences:

- an interrupted stream fails fast: the CLI checks the nonce before writing
  the request, and nvim re-checks before applying; both sides can reject,
  and a rejection is a failed tool call (CLI exit 1 / MCP `isError`);
- a replayed or stale request can never apply;
- each successful response contains the fresh nonce + advanced caret, so
  the natural agent loop is: read response → decide next word → submit.
  A random `echo` id per request (matched into the response) makes receipts
  unforgeable across seq reuse; the CLI consumes its receipt file.

**Word-for-word, with diffs as an option.** `insert` defaults to the agent
caret and is capped (200 bytes default) — long text means many small
confirmed ops, which is exactly the intended rhythm and what keeps the
human's screen coherent. `apply_diff` accepts a unified diff (≤ 80 lines)
but verifies every hunk's context against the live buffer and applies all
hunks atomically (validate-all, then apply bottom-up) — a mismatch rejects
the whole diff with `context_mismatch` and the buffer is untouched.

**Human → agent notifications.** Every human edit (typing, paste, undo,
external API edits) is detected synchronously via `on_lines`; the plugin
debounces (~400 ms quiet window, 2 s hard cap) and appends one
`human_edit` notification to `notifications.jsonl` with the new
revision + nonce. `bin/atm watch` / the `atm_watch` MCP tool block until
the next notification — the integration test shows 13 keystrokes landing
as exactly one notification.

**Review gate.** In `review` mode every request parks behind a floating
prompt (`y/n/a/q`) — the human sees op, position and text before anything
applies; `a` switches to `auto` (still fully nonce-gated). Closing the
prompt any other way rejects the edit, never leaves it pending.

## Isolation & placement research

- nvim follows XDG on **both linux and macos**: config
  `$XDG_CONFIG_HOME/nvim` (default `~/.config/nvim`), data
  `~/.local/share/nvim`, state `~/.local/state/nvim`, cache
  `~/.cache/nvim` — nvim does not use `~/Library`, so one layout works
  everywhere.
- The wrappers therefore only redirect **config** (a one-time generated
  copy of `sandbox/init.lua`) to `${TMPDIR:-/tmp}`; data/state/cache keep
  their proper defaults. Verified inside the sandbox by the `t_iso`
  integration test, which asserts `stdpath()` outputs directly.
- Collaboration state is **ephemeral by design** and lives in the runtime
  temp root: `$XDG_RUNTIME_DIR` (per login, 0700, wiped at logout on linux)
  → `$TMPDIR` (per-user on macos) → `/tmp`, under
  `agent-type-with-me/<sha256(cwd)[:12]>`. Sessions are runtime state, not
  durable app data, so they must not accumulate in `~/.local/state`.
  The key is computed identically on both sides with portable primitives
  (python `hashlib` ↔ nvim's built-in `vim.fn.sha256`) — no
  `sha256sum`-vs-`shasum` divergence between linux and mac.
- Docker mode: the repo is mounted at `/workspace`; the host state dir is
  bind-mounted at `/state` with `ATM_DIR=/state` inside the container, so
  host CLI and containerized nvim literally share the protocol files. The
  container's own nvim data/state/cache stay inside the ephemeral container
  (`/tmp/atm-home/...`), disposed with `--rm`.
- Cross-platform details: `${TMPDIR:-/tmp}` for one-time config, bash-3.2
  compatible scripts (macOS default shell), `mktemp -d` templates work on
  both, `docker run` flags identical on Docker Desktop. One caveat
  documented for mac: bind-mount file ownership depends on the Docker
  Desktop uid mapping; test state is disposable (`make clean`).

## What the tests prove (docker, deterministic)

`tests/integration/run_tests.sh` — 104 asserts, real plugin in the sandbox,
agent faked with deterministic tool calls:

| scenario        | proves                                                            |
| --------------- | ----------------------------------------------------------------- |
| `t_iso`         | XDG stdpaths, one-time temp config, lua↔python sha256 parity      |
| `t_start_auto`  | session state, live snapshot equals file, session notification    |
| `t_type_words`  | word-by-word typing visible **mid-stream**, 1 revision per word, |
|                 | distinct nonces, caret advance, audit log order                   |
| `t_stale_nonce` | old nonce → failed tool call, buffer and revision untouched        |
| `t_interrupt`   | human edit mid-pause → stale_nonce → agent re-reads and retries; |
|                 | both texts in buffer; burst = ONE notification; `atm watch` works |
| `t_review`      | prompt blocks until `y`; `n` rejects; `a` switches to auto;      |
|                 | `:AgentTypeAnswer` works without focus                            |
| `t_ops`         | move/insert_at/backspace/replace_line/delete_line, size + range   |
|                 | limits, unknown op, replayed seq (`stale_seq`)                    |
| `t_diff`        | context-verified diff apply, mismatch rejection, multi-hunk atomic|
| `t_undo`       | human `u` reverts the last agent op; agent gets notified of undo  |
| `t_stop`        | clean stop: CLI sees inactive session, session_stop notification |
| `t_mcp_live`    | MCP tools drive the live nvim buffer end-to-end                   |

Host-side unit tests (`python3 -m unittest discover -s tests/unit`,
32 tests) cover the CLI/protocol logic against a deterministic fake plugin:
dir resolution (XDG walk-up, `ATM_DIR`), nonce staleness (fast-fail and
plugin-side), timeouts, notifications, exit codes, and the MCP handshake +
failed-tool-call shape.

Quality gates (`make check`, all tooling via docker, nothing installed on
the host): `stylua --check` + `luacheck` (0 warnings) for lua,
`ruff check` + `ruff format --check` (select=ALL with a small documented
baseline) for python, plus both test suites.

## Design updates (second iteration)

Feedback after using the first version reshaped the interaction model:

**Interruption is region-scoped.** Typing anywhere inside the section the
agent declared as its working region — or on its active line when no
region is claimed — interrupts it: the nonce rotates, the in-flight/next
submit fails with `stale_nonce` (a failed tool call), the `@agent` marker
turns red until its next successful op, and control is yielded back to the
human. Edits outside the claimed region only notify the agent (debounced
`human_edit`) and never block it. An interruption cancels the write but
never reverts the section — `:AgentTypeStop` is the explicit rollback (see
below). Safety holds because every op is validated against the live buffer
at apply time (positions are absolute; diffs verify context).

**Pointing without touching the buffer.** `:AgentTypeAsk <prompt>` sends
the last visual selection, the prompt, and the marked content straight to
the agent's feed (`human_request` in `notifications.jsonl`, listed by
`bin/atm requests`). No comment is inserted; inline comments still work
for people who prefer them.

**The agent declares its work.** A `region` op announces the section it
is about to change: gutter sign `»`, background highlight, and a
right-aligned label with an optional note (`section 5-6: tightening the
intro`); `{line: 0}` clears it. The region is published in `state.json`
(`region`, `region_note`).

**Scratch is the answer surface.** The default is that the agent simply
types into the buffer — no plans, no status panels. When the human's
request is a *question* (an inline `# agent: where else is this
referenced?` comment, or `:AgentTypeAsk`), the agent answers in a
`scratch` buffer instead of editing text: `style: "bottom"` (default, a
copen-style split) or `style: "split"` (side by side). The human keeps
cursor and focus (`enter=false`); an empty text closes it; cap 4000 bytes
(`g:agent_type_max_scratch`).

**Typing animation (view-level).** Writes into the real buffer are applied
in paced chunks (`g:agent_type_typing_ms` per character, capped by
`g:agent_type_typing_cap_ms`; `0` disables it) so the human sees the agent
type instead of text snapping in. One logical op still bumps the revision
once and gets one response; `state.json`/`buffer.txt` follow the visible
chunks. Scratch panels, the debug panel and the CLI are never delayed.
A human keystroke in the claimed region cancels an in-progress chunked
write immediately — the agent's call fails with `interrupted_by_human` —
and only `:AgentTypeStop` reverts the section.

**Opt-in debug panel.** `:AgentTypeDebug` toggles a read-only right-hand
split showing the live protocol traffic: every op the agent sends, every
answer nvim returns, and your edits/asks — in memory only, nothing on
disk, closed and absent by default.

**Visual state indicators** (colors, backgrounds, gutters):

| indicator                        | meaning                                              |
| -------------------------------- | ---------------------------------------------------- |
| gutter `A` + `@agent` label      | the agent's caret: the line it is typing into        |
| `@agent (interrupted)` in red    | you edited the agent's active line; it must re-read  |
| gutter `»` + shaded lines        | the agent's declared working section (+ note)        |
| gutter `•` + amber tint         | your changes the agent has NOT yet processed         |

The `•` marks are per-line extmarks placed from the `on_lines` change range
(`firstline..last_touched`); they are cleared when the agent's next
successful op proves it re-read the buffer (`agent_informed` in the audit
log). Everything is driven by the same buffer-attachment primitive, so
typing, paste and undo all behave identically.

**Session bootstrap & install.** `:AgentTypeStart` writes `<session>/AGENT.md`
and prints its path — the handoff to the agent window. It carries the
buffer, mode, session dir, the tool (`atm` when installed, otherwise the
absolute repo path; docker mode passes `ATM_HOST_REPO` so the briefing
names the *host* path), example commands, the rules (nonce, never save the
file), and a ready MCP snippet. It is refreshed on mode changes and deleted
on stop. `make install` links `atm` and `atm-mcp` into `$(PREFIX)/bin`
(default `~/.local/bin`); both resolve their repo through the symlink, so
the checkout stays the implementation, and `make uninstall` removes only
those two links. The CLI is a one-shot client — each call is a complete
request over the session files, there is no daemon to start.

**Recordings.** `make record` produces `demo/recording.gif` — the READMEshowcase: mark → `:AgentTypeAsk` → scratch plan → declared region → live
multi-line rewrite, with a second request arriving mid-typing (which does
NOT interrupt). `make record-interrupt` produces `demo/interruption.gif`
for the maintainers: the same-line intrusion, the red `@agent
(interrupted)` marker, the failed submit and the recovery. Both are real
TUI recordings: frames are tmux pane captures inside the docker sandbox,
stamped with the human's cursor from the live protocol state, rendered to
GIF with the region/pending/interrupt overlays restored (plain captures
lose cell attributes).

## Protocol reference (moved out of the README)

Files under the session dir
(`${ATM_DIR:-${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/agent-type-with-me/<sha12(cwd)>}`):

```
state.json           live state: revision, nonce, last_seq, mode, caret,
                     selection, interrupted, region, region_note, scratch, ...
buffer.txt           exact snapshot of the LIVE buffer (unsaved edits too)
req-%06d.json        agent request  {seq, nonce, op, args, echo}
resp-%06d.json       nvim response  {seq, echo, ok, revision?, nonce?, ...}
notifications.jsonl  human feed: debounced human_edit, human_request, session events
events.log           audit log of every applied/rejected op and state change
```

- A request must carry the CURRENT nonce — proof of a fresh read. Content
  changes bump `revision`; the nonce rotates on agent ops and on
  caret-line human edits (see above).
- Each request carries a random `echo` id matched into the response, so
  receipts can never be confused across replays; the CLI consumes its
  receipt file.
- Ops: `move`, `region`, `scratch`, `insert`, `insert_at`, `backspace`,
  `delete_line`, `replace_line`, `apply_diff` (context-verified, atomic).
  Size caps: 200 bytes per insert/replace, 80 diff lines, 4000 scratch
  bytes, 64 backspace bytes (`g:agent_type_max_*` overrides).
- Human typing is debounced (~400 ms, 2 s cap) into single `human_edit`
  notifications; `:AgentTypeAsk` appends a `human_request` notification
  immediately (selection, prompt, marked content).
- Modes: `review` (every agent op waits for y/n/a/q in a floating prompt)
  and `auto` (nonce-gated direct apply).

## File placement (linux & mac)

- nvim's own data/state/cache stay at their XDG defaults
  (`~/.local/share/nvim`, `~/.local/state/nvim`, `~/.cache/nvim`) —
  identical on linux and macos; nvim never uses `~/Library`.
- the one-time sandbox config is generated into `${TMPDIR:-/tmp}` at
  launch (`sandbox/init.lua` is the template) and removed afterwards.
- collaboration state is **ephemeral** and lives at
  `${ATM_DIR:-${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/agent-type-with-me/<sha12(cwd)>}`
  (0700; wiped at logout on linux, at temp cleanup on macos — sessions are
  runtime state, not durable app data) — both sides compute the identical
  path (python `hashlib` ↔ nvim `vim.fn.sha256`); `--dir` / `$ATM_DIR`
  override everything.
- docker mode bind-mounts that dir into the container at `/state`, so the
  host CLI and containerized nvim share the same protocol files.
- bash 3.2 compatible scripts, `${TMPDIR:-/tmp}` for one-time files, no
  coreutils hash dependency — one layout works on linux and mac.

## References

- instant.nvim: <https://github.com/jbyuki/instant.nvim> — README,
  wiki pages *Protocol*, *Design Document*, *Deploy a server*; architecture
  overview and core-components write-ups (PID-CRDT, websocket client/server,
  message types INFO/AVAILABLE/REQUEST/INITIAL/TEXT/MARK, broadcast-only
  server, buffer attachment via `nvim_buf_attach`).
- Neovim `:h api-buffer-updates` (the `on_lines` callback: event name,
  bufnr, changedtick, … — fired synchronously on every change including
  undo), `:h stdpath()`, `:h nvim_buf_set_text()`.
