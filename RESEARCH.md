# Research: ways an agent can type into the same nvim buffer as a human

Requirements gathered from the objective:

1. the human edits buffers in nvim; the agent in another window collaborates
   on **those live buffers** — every normal buffer, with unsaved edits — and
   edits must appear in the human's view immediately; the agent never touches
   files on disk;
2. the agent works through a **CLI** (`atm`); the same commands are also
   available over **MCP** for harnesses that want native tools;
3. **text is the address**: the agent quotes the text it replaces and the
   text it wants there; a write only goes through if the quoted text is
   still in the buffer, so an edit by the human makes the agent's write fail
   instead of landing in the wrong place;
4. the human can talk to the agent **by typing** — any comment, no fixed
   style, is a candidate message the agent reads and judges; `:AgentTypeAsk`
   is the explicit form. The request carries the marked text or the cursor
   line — never a position the agent has to compute;
5. the agent is **notified when the human types**, buffered so bursts do not
   wake it per keystroke; every human change is an **unhandled change** the
   agent can list with its text, and marks handled by acting on it or
   acknowledging it — handled state is independent of what is saved on disk;
6. everything the agent writes is **typed live**, word by word; if the human
   types inside the text being written, that write stops and is undone;
7. sandboxing: the test rig runs inside docker (`Dockerfile`,
   `sandbox/`), nothing on the host;
8. the only existing plugin allowed was **instant.nvim** (first iteration).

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
  plugin's websocket protocol. An agent would have to emulate an entire
  instant.nvim client: websocket framing, the PID CRDT, fractional index
  generation, per-site ordering. There is no CLI, no file surface, no MCP.
- **No gating.** The CRDT model is a free-for-all by design: both sides may
  edit anywhere concurrently and the CRDT merges it. There is no notion of
  "prove you re-read the state", no accept/reject.
- **Wrong placement semantics.** It syncs buffers between two nvims; it does
  not expose "the buffer a human is editing" to an external process.

Verdict: excellent for human↔human editing; **agent-hostile** for this
workflow. (It remains a good reference for buffer-attachment mechanics —
the `on_lines` usage below follows the same primitive.)

### 2. Direct nvim RPC (msgpack over `--listen` socket)

nvim exposes its full API over a msgpack-rpc socket; an agent could
`nvim_buf_set_text` directly.

- pros: live-buffer semantics for free; immediate display.
- cons: **bypasses every check** — the socket is all-powerful (any edit, any
  time); the client must implement msgpack-rpc (not stdlib-friendly); and
  there is no built-in "the human typed" feed with debouncing.

### 3. `tmux send-keys` into the nvim TUI

Faking keystrokes works visually but is UI-coupled and fragile, has no
programmatic validation, and gives no protocol at all. Used here only to
*drive* the human side in tests and recordings, never the agent side.

### 4. Shared file + autoread/file-watching

The agent writes the file; nvim reloads it. Clobbers the human's unsaved
edits and violates "agent interacts with buffers, not files". Rejected.

### 5. Chosen: plugin-mediated file queue

A small nvim plugin owns the buffers; the agent CLI talks to it through
files in a session directory. Files are the transport because they work
identically from any process — including across the docker boundary via one
bind mount — with zero dependencies.

## Design and how it meets each requirement

**Every buffer, never a file.** `:AgentTypeStart` attaches
(`nvim_buf_attach`) to every normal, listed buffer of the nvim instance and
to each one opened later. Each change publishes a snapshot of that buffer
(`buffers/<nr>.txt`) that is exactly the buffer text, so what the agent
reads with `atm cat` is what it quotes back. Writes go through
`nvim_buf_set_text` on the live buffer; the file on disk is only ever
written by the human. Each agent piece is its own undo block, so `u` takes
it back (undo is detected as a human edit through `on_lines`, which fires
for undo too — unlike `TextChanged`).

**Talking by typing.** The human's comments have no fixed style: they just
type. Each debounced typing burst becomes an **unhandled change** — a record
in `changes.json` with the buffer, the line range and the text of the region,
tinted in the gutter (`•` + amber) — and a `human_edit` event in the feed
naming the change id. Consecutive bursts in the same region merge into one
change. The agent reads the change (`atm changes`, `atm cat`), judges whether
it is directed at it, and processes it: a push that replaces the changed text
handles it automatically; anything else is acknowledged with `atm handled`
(id or all, optionally with a note that flashes in the message area). Handled
state never depends on `:w` — the file on disk is the human's business.
`:AgentTypeAsk [prompt]` is the explicit channel: it records the **marked
text** (the last visual selection) or the **cursor line** with the prompt,
anchored with extmarks so it follows edits.

**Text is the address.** `atm push --expect A --text B`: the plugin searches
the live buffer for `A`; it must occur exactly once (or once inside the text
of the request given with `--request ID`). Zero matches is `stale_text` —
the human edited that text since the agent read it; several matches are
`ambiguous_text`. `A` is removed at once and `B` is typed live in its place.
Because the check is made against the buffer content at apply time, the
human's edit between the agent's read and its write can never be overwritten:
this replaces line numbers, version counters and region declarations, and it
is what makes "the LLM just sends text" safe.

**Typed live, interrupted by content.** While a write is being typed, the
text written so far is bounded by two extmarks. Every human change in that
buffer is compared against that block: as long as the block still equals
what the agent typed, the change was elsewhere and merely shifts the marks.
The moment the block differs, the human typed inside the agent's text: the
write stops, the block is replaced by the original text plus whatever the
human typed inside it (found with a longest-common-subsequence alignment of
the two short strings), and the agent's call fails with
`interrupted_by_human`. The agent re-reads (`atm requests`, `atm cat`) and
writes again.

**Human → agent notifications.** Human edits are debounced (~400 ms quiet
window, 2 s hard cap) into one `human_edit` event carrying the buffer and
line range; requests, review decisions and session start/stop are events
too. `atm wait` blocks until the next event, with no time limit unless
`--timeout` is given.

**Review gate.** Sessions start in `auto`: writes apply directly, and the
text-match check is the safety net (`review` is the opt-in for cautious
moods). In `review` mode every buffer write parks behind a floating prompt
(`y/n/a/q`) that shows the quoted text and its replacement; `a` switches to
`auto`. Closing the prompt any other way rejects the write; `handled` (an
acknowledgement, not a write) is never gated.

**One binary.** `bin/atm` is the only executable: the CLI, and `atm mcp`,
an MCP stdio server with one tool per command that runs the same entry point
in-process, so the two surfaces cannot drift. Registration is one step from
either side: `:AgentTypeMcp [claude|opencode|all]` starts the session and
wires the harnesses the project already uses (`.claude`/`.mcp.json` →
claude, `.opencode`/`opencode.json` → opencode, both when both; the shell
form is `atm install-mcp --harness …`). It writes into the project root:
`.mcp.json` (claude code, stdio server), `.claude/settings.json` (tool
allowlist so nothing needs confirmation) and `.opencode/opencode.json`
(opencode, in its own file so hand-written root configs stay untouched).
Both harnesses start `atm mcp` from the project root, so session discovery
scopes the agent to the right session without `--dir`; the MCP handshake's
instructions teach the agent to listen (atm_wait), read changes, judge and
only then type. `:AgentType` is the short form of `:AgentTypeStart`, and
`:AgentTypeAsk` starts the session when none is running.
`python/atm_core.py` holds the protocol logic (stdlib only);
`python/atm_mcp.py` the MCP wrapper.

## Isolation & placement research

- nvim follows XDG on **both linux and macos**: config
  `$XDG_CONFIG_HOME/nvim` (default `~/.config/nvim`), data
  `~/.local/share/nvim`, state `~/.local/state/nvim`, cache
  `~/.cache/nvim` — nvim does not use `~/Library`, so one layout works
  everywhere.
- The sandbox launchers (`sandbox/nvim-docker`, `sandbox/nvim-isolated`)
  only redirect **config** (a one-time copy of `sandbox/init.lua`) to the
  temp dir; data/state/cache keep their proper defaults. Verified by the
  `t_iso` integration test, which asserts `stdpath()` outputs directly.
- **Session discovery is keyed by project.** nvim takes its working
  directory, walks up to the containing git work tree (a `.git` file or
  directory) or uses the directory itself outside a repository, and names
  the session `<basename>-<sha256(root)[:8]>`. The Python CLI computes the
  identical name (`hashlib` ↔ `vim.fn.sha256`, `Path.name` ↔
  `fnamemodify(:t)`), so the two sides meet even when they were started in
  different subdirectories of the project. When no session exists for the
  agent's own project, the single active session anywhere is used; several
  active sessions are an error that asks for `--dir`.
- **Where the session lives.** Sessions are runtime state, not durable app
  state, so they live under the temp dir:
  `${TMPDIR:-/tmp}/type-with-me/<key>/`. The directory is created private
  (0700) and nvim refuses to use a `type-with-me` root owned by someone
  else: it holds buffer text.
- **lazy.nvim as the installer.** The plugin is a standard lazy plugin
  (`lua/` and `plugin/` at the repository root; the installed lazy version
  has no option to load a plugin from a sub-directory). The agent CLI
  travels inside the clone (`bin/atm`, committed executable), so the
  shell profile puts `<lazy dir>/agent-type-with-me/bin` on `PATH` and
  nothing is copied or linked outside the clone. The plugin finds its own
  directory from its source path, which is also how it names the CLI in the
  briefing.
- Docker mode: the repo is mounted at `/workspace`; the host session dir is
  bind-mounted at `/state` with `ATM_DIR=/state` inside the container, so
  host CLI and containerized nvim share the protocol files. The briefing
  names the host path of the CLI (`ATM_HOST_REPO`).
- Cross-platform details: `${TMPDIR:-/tmp}` for one-time configs, bash-3.2
  compatible launchers, `docker run` flags identical on Docker Desktop.

## What the tests prove (docker, deterministic)

`tests/integration/run_tests.sh` — real plugin in the sandbox, the real
`bin/atm` on the host making exactly the calls an agent would make:

| scenario           | proves                                                            |
| ------------------ | ----------------------------------------------------------------- |
| `t_iso`            | XDG stdpaths, plugin loaded from the repo root, CLI next to it, key parity lua↔python |
| `t_start`          | auto by default, session state, snapshot equals the file, the briefing teaches listening |
| `t_push`           | quoted text replaced, `type` continues where it ended, empty text deletes |
| `t_stale`          | `stale_text`, `ambiguous_text`, `no_such_request`, `bad_arg_expect`; buffer untouched |
| `t_interrupt`      | typing inside the agent's text fails the call and undoes the write; typing before it does not |
| `t_changes`        | a typed comment (no marker) is an unhandled change with text; bursts merge; a replacing push handles it; `atm handled` acknowledges |
| `t_ask`            | `:AgentTypeAsk` carries the marked text, or the cursor line without a mark |
| `t_buffers`        | buffers opened later are shared; `--buffer`; default = latest request's buffer |
| `t_requests_close` | a write that replaces a request's text closes it; `--request` scopes an ambiguous quote |
| `t_review`         | review is opt-in; prompt blocks until `y`; `n` rejects; `a` switches to auto; `:AgentTypeAnswer` |
| `t_wait`           | `atm wait` blocks, ends on an edit and on session stop          |
| `t_undo`           | human `u` reverts the last agent write; the agent is notified    |
| `t_stop`           | stop undoes a write in progress (`!` keeps it); late calls fail, never hang |
| `t_note`            | a write's `--note` is flashed and published; notes are capped; `handled` never touches the buffer |
| `t_limits`         | size limits, `type` before any `push`, default buffer with two buffers |
| `t_debug`          | opt-in debug panel shows the traffic                             |
| `t_typing_speed`   | animation pacing and its cap; speed 0 is instant                 |
| `t_mcp_live`       | `atm mcp` tools drive the live buffer end-to-end; the instructions teach listening |
| `t_install_mcp`    | `atm install-mcp` writes the three configs, idempotently, preserving unrelated content |
| `t_mcp_cmd`        | `:AgentType` starts; `:AgentTypeMcp` registers claude/opencode/all, auto-detected from the project; `:AgentTypeAsk` auto-starts the session |

Host-side unit tests (`python3 -m unittest discover -s tests/unit`) cover
the CLI and protocol logic against a fake plugin: project keys and session
discovery (git root, fallback to the single active session), buffer name
resolution, nonce and seq staleness, timeouts, the request/answer feed, the
change ledger and `handled`, notes on push/type, every command's exit codes,
`install-mcp` merging (fresh root, preserved servers, idempotency, root
opencode.json untouched), and the MCP handshake, tool list and failed
tool-call shape.

Quality gates (`make check`, all tooling via docker, nothing installed on
the host): `stylua --check` + `luacheck` (0 warnings) for lua, `ruff check`
+ `ruff format --check` (select=ALL with a small documented baseline) for
python, plus both test suites.

## Protocol reference

Files under the session dir
(`${ATM_DIR:-${TMPDIR:-/tmp}/type-with-me/<project>-<hash>}`):

```
state.json           live state: mode, revision, nonce, last_seq, buffers, caret, requests_open, changes_open, note, ...
buffers/<nr>.txt     exact text of each shared buffer (unsaved edits too)
req-%06d.json        agent request  {seq, nonce, op, args, echo}
resp-%06d.json       nvim response  {seq, echo, ok, revision?, error?, detail?}
notifications.jsonl  human feed: human_edit, human_request, review, session_start, session_stop
requests.json        [{id, source, prompt, buffer, region?, cursor, open, at}]
changes.json         [{id, buffer, first, last, text, open, at, revision, handled_at?}]
events.log           audit log of every applied/rejected write and state change
AGENT.md             the briefing for the agent
```

- Ops: `push {expect, text, buf?, request?, note?}`, `type {text, buf?, note?}`,
  `handled {id | all, note?}`.
- A request carries the current nonce and a random `echo` id; the CLI reads
  and attaches both for the agent, and a response only counts for the
  request whose echo it copies. A request prepared before a human edit
  (nonce rotated) is refused with `stale_nonce`.
- Every debounced human edit burst becomes an unhandled change (merged with
  overlapping ones); `atm changes` lists them with their text, a push that
  replaces a change's region handles it, and `atm handled` acknowledges the
  rest. `handled` is ledger state, so review mode never gates it.
- Error codes a failed call names: `stale_text`, `ambiguous_text`,
  `interrupted_by_human`, `no_such_request`, `no_such_change`,
  `no_such_buffer`, `buffer_required`, `no_position`, `too_large`,
  `bad_arg_*`, `stale_nonce`, `stale_seq`, `rejected_by_user`,
  `session_stopped`.
- Size caps: 4000 bytes per push (`--expect` and `--text`), 200 per
  `type`, 80 per `--note`, 4000 per stored change text (`g:agent_type_*`
  overrides).
- Modes: `auto` is the default — writes apply directly, the text-match
  check is the safety net; `review` (opt-in) prompts for every buffer
  write with y/n/a/q in a floating prompt.

## File placement (linux & mac)

- nvim's own data/state/cache stay at their XDG defaults
  (`~/.local/share/nvim`, `~/.local/state/nvim`, `~/.cache/nvim`).
- the one-time sandbox config is generated into `${TMPDIR:-/tmp}` at
  launch (`sandbox/init.lua` is the template) and removed afterwards.
- collaboration state is **ephemeral**: `${TMPDIR:-/tmp}/type-with-me/<key>`
  (0700; gone with the temp dir). `--dir` / `$ATM_DIR` override everything.
- docker mode bind-mounts that dir into the container at `/state`.
- bash 3.2 compatible launchers, no coreutils hash dependency.

## References

- instant.nvim: <https://github.com/jbyuki/instant.nvim> — README,
  wiki pages *Protocol*, *Design Document*, *Deploy a server*; architecture
  overview (PID-CRDT, websocket client/server, message types
  INFO/AVAILABLE/REQUEST/INITIAL/TEXT/MARK, broadcast-only server, buffer
  attachment via `nvim_buf_attach`).
- Neovim `:h api-buffer-updates` (the `on_lines` callback — fired
  synchronously on every change including undo), `:h stdpath()`,
  `:h nvim_buf_set_text()`, `:h nvim_buf_set_extmark()` (gravity),
  `:h nvim_win_get_cursor()`.
- lazy.nvim plugin spec: `url`, `commit`, `dev`, install directory
  `stdpath("data")/lazy/<name>` — <https://lazy.folke.io/spec>.
