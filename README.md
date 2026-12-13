# Agent, type with me!

Work on a file **together** with your coding agent, live in Neovim. Type a
comment right on a paragraph; the agent reads it and types its edit into
your buffer while you keep working. No copying, no switching windows, no
"the paragraph after the flags list".

![showcase](demo/recording.gif)

*Orange is you, green is the agent. You type a comment on the intro; the
agent replaces it with the rewrite, typing live, while you ask a question
further down. It answers that one with a note on screen.*

## How it works

- `:AgentType` shares your open buffers (unsaved edits included) with the
  agent and registers its MCP server for Claude Code or opencode.
- **Just type.** Any comment, no marker. The agent listens in the
  background, and when it's clear what you mean, it acts. When it isn't, it
  keeps listening.
- The agent answers **in the text** (typed live, with a short comment on
  screen) or **with only the comment** when there's nothing to change.
- The agent only writes inside a region it **claimed** first (gutter `A`) —
  the claim is the border it must not cross. A finished write keeps its `A`
  gutter until you save or edit that region.
- Type inside a claimed region and its write stops and is undone. Your
  words stay (kept at the end of the restored region), the claim is lost,
  and the agent re-reads and tries again
  ([close-up](demo/interruption.gif)). Typing anywhere else never blocks you.
- Optional **approve mode** (`:AgentTypeMode approve`): writes land pending,
  and you approve/undo them with the cursor in the region
  (`:AgentTypeApprove` / `:AgentTypeUndoEdit`) instead of confirming first.
  Native `u` in a pending region also settles it (as undone); redoing after
  an undo brings the text back as your own change, without the region mark.
- The agent never saves. `:w` stays yours.

## Install

Neovim 0.10+ and `python3` (the gutter signs `•`/`A` need `signcolumn` to not
be `no`; the default `auto` is fine). With lazy.nvim:

```lua
{ url = "git@github.com:Mari6814/agent-type-with-me.git" },
```

For CLI use (scripts, a manually-started agent), put the plugin's `bin/` on
your `PATH` — the MCP wiring uses the absolute path either way.

## Use

| command                    | what it does                                              |
| -------------------------- | --------------------------------------------------------- |
| `:AgentType`               | start the session and register the MCP for your agent     |
| `:'<,'>AgentType [prompt]` | send the marked text to the agent (starts the session)    |
| `:AgentType <prompt>`      | send the cursor line with a prompt                        |
| `:AgentTypeStop`           | end the session and remove the MCP again (`!` keeps an in-progress/pending write) |
| `:AgentTypeMode auto\|approve` | writing mode: direct (default), or settle-after (approve) |
| `:AgentTypeApprove` / `:AgentTypeUndoEdit` | settle the agent edit under your cursor (`UndoEdit` also undoes sticky edits in auto mode) |

Then tell your agent the session is running. It picks up the MCP and
starts listening. (If your agent session started before the MCP was
registered and your harness does not hot-reload its config, restart the
agent session — or drive `bin/atm` directly.)

The first `:AgentType` in a project registers the MCP for the agent setup it
finds (`.claude`/`.mcp.json` → Claude Code, `.opencode` or a root
`opencode.json` → opencode). If it
finds none, it asks which one to create. Set
`let g:agent_type_mcp = "claude"` (or `"opencode"`, `"all"`, `v:false`) to
skip the question.

On screen:

- **`A`** on every line of a region the agent claimed or just wrote —
  shaded while it writes. Sticky until you save or edit that region. (In
  approve mode the first save only settles a pending edit to sticky —
  a second save clears it.)
- **`•`** and amber lines: your changes the agent hasn't read yet; the dot
  clears the moment it reads them
- **`A`** in red: you typed into a claimed region, so it backed off
- in approve mode, `A` in amber with a hint while your cursor is in the
  region: approve or undo it right there
- `agent: …` in a float at the top-right: its comment (full text journalled
  in the session's `events.log`, latest also in `state.json`)

## For agents and scripts

Everything goes through one CLI, `bin/atm`. The MCP server (`atm mcp`)
exposes the same commands as tools.

```sh
atm wait                                   # block until the human edits, asks or stops
atm changes                                # what they changed since you looked
atm cat [BUFFER]                           # live buffer text
atm consume --id N                         # take an ask in: delete it, edit nothing
atm claim --expect "<current text>"        # claim the region you may write into
atm push --claim N --expect "<claimed>" --text "<new>" --note "what I did"
atm release --claim N                      # give a claim back, unwritten
atm note "the answer"                      # answer with only a comment
```

Text is the address, claims are the border: `--expect` must appear exactly
once inside the claimed region, or the call fails (`stale_text`,
`ambiguous_text`), and the agent re-reads. To answer below a line it claims
with `--insert-after` and pushes with `--expect ""`. An ask
(`:'<,'>AgentType`) is consumed first — deleted without editing its text —
then any editing goes through a fresh claim.

Tuning: `g:agent_type_typing_ms` (default 25 ms per character),
`g:agent_type_typing_cap_ms` (no write takes longer, default 700), and
`g:agent_type_mode = "approve"` to start in approve mode. Also
available: `g:agent_type_claim_ttl_ms` (unwritten claims expire after
this, default 10 min), `g:agent_type_poll_ms` (plugin poll interval),
`g:agent_type_notify_debounce_ms` (typing-burst quiet window),
`g:agent_type_keep_responses` (response files kept, default 40),
`g:agent_type_mcp` / `g:agent_type_mcp_root`
(MCP wiring), `g:agent_type_dir` (session dir override), and
`g:agent_type_max_push` / `g:agent_type_max_note` /
`g:agent_type_max_change` (protocol size caps, published in
`state.json`). A session whose heartbeat is older than 30 s counts as
stale: reads fail closed with a stale-heartbeat error until Neovim is
back or a fresh session takes over the dir.

## For maintainers

`make check` runs lint, unit tests and the docker nvim integration suite.
`make record` and `make record-interrupt` re-record the GIFs.
