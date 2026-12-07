# Agent, type with me!

## The idea

I often want to work through a README or some code interactively with an
agent: go over it, and for one paragraph have the agent update it — while
making sure the related parts of the file get adjusted to match. The usual
setup is one window with the agent and another with the file open. That
works, but every round trip means reloading the file, switching windows, and
*referencing* what I mean ("the paragraph after the flags list") instead of
just **marking the text and asking**, or typing a comment right on the
paragraph. So: what if the agent could see and edit the buffer I'm editing,
live, while I keep reading?

This is that. I enable the session once; from then on the agent sees every
buffer I have open, with my unsaved edits. I talk to it by **typing in the
buffer** — any comment, no marker, no fixed style — or by marking text and
running `:AgentTypeAsk tighten this` when I want to be explicit. The agent
listens for my changes, reads them, and when it is clear what I mean it
types its answer or edit right into the buffer, word by word while I watch.
It never writes the file — saving stays mine (`:w`).

![showcase](demo/recording.gif)

*You mark the Intro section and ask for a tighter rewrite. The agent reads
the request, replaces the marked text — the old text goes at once, the new
text streams in live — and while it still types you already mark the Flags
section and ask the next change. At the end you ask a *question* instead
("where else is the --plain-errors flag referenced?") and the agent types
the answer into the buffer, right below your text. The file on disk is
untouched. Re-record with `make record`.*

Typing inside the text the agent is writing is the close-up kept out of the
README on purpose: `demo/interruption.gif` — the write stops and is undone,
your words stay, the `@agent` marker turns red, and the agent re-reads and
tries again (re-record with `make record-interrupt`).

## What you see while it works

- gutter **`A`** + right-aligned **`@agent`** — where the agent will type next
- gutter **`»`** + shaded lines + a label like **`@agent typing 5-6`** — the
  text the agent is writing right now
- gutter **`•`** + amber tint on your lines — **your unhandled changes**;
  they clear when the agent acts on them or acknowledges them, never on save
- **`@agent (interrupted)`** in red — you typed **inside the text the agent
  was writing**: that write was stopped and undone (your keystrokes stay),
  and the agent must re-read before continuing. Typing anywhere else never
  blocks you.
- a short **agent note** in the message area — what the agent is doing,
  shown briefly with every write (`--note`, at most 80 characters)
- `:AgentTypeDebug` — **opt-in** side panel with the live protocol traffic:
  what the agent sends and what nvim answers. Closed and absent by default

## Install

You need Neovim 0.10 or newer, `python3`, and `git`. The plugin is a normal
lazy.nvim plugin; nothing has to be built or linked.

```lua
-- lazy spec: the repository is private, so it is fetched over ssh
{ url = "git@github.com:Mari6814/agent-type-with-me.git", commit = "<commit>" },
-- a public repository would use the short form: "Mari6814/agent-type-with-me"
```

The agent's tool is a single script, `bin/atm`, inside the plugin's clone.
Put that directory on `PATH` so any agent can run it — one line in your
shell profile:

```bash
[ -d "$HOME/.local/share/nvim/lazy/agent-type-with-me/bin" ] &&
  export PATH="$PATH:$HOME/.local/share/nvim/lazy/agent-type-with-me/bin"
```

That is the whole install, and all of it is tracked: lazy pins the commit in
`lazy-lock.json` and removes the clone with `:Lazy clean`; there are no
copies or symlinks elsewhere. To work on a local checkout instead, use
`{ "Mari6814/agent-type-with-me", dev = true }` and put its `bin/` on `PATH`.

Once per repository, wire your agent harnesses in. From inside nvim it is
one command: `:AgentTypeMcp` starts the session (when none is running) and
registers the MCP for the harnesses this project already uses — `.claude`
or `.mcp.json` means claude, `.opencode` or an `opencode.json` means
opencode, both when both exist; pass `claude`, `opencode` or `all` to
choose yourself. From a shell, `atm install-mcp [--harness claude|opencode|all]`
does the same. Either way the configs land in the git root — `.mcp.json`
and a tool allowlist for claude code, `.opencode/opencode.json` for
opencode — each pointing at this plugin's `atm`, started from the project
root so the agent is scoped to this project's session automatically.
Idempotent; unrelated config is preserved. The MCP registered by
`:AgentTypeMcp` lives as long as the session: `:AgentTypeStop` (or quitting
nvim) removes exactly those entries again — unrelated servers and settings
stay, and a file or `.claude`/`.opencode` dir left empty is deleted. From a
shell, `atm uninstall-mcp` does the same. Wiring that was there before
(a shell `atm install-mcp`, or hand-written) is kept. Starting is reentrant:
if nvim crashed before its stop, the next session in that project takes over
the leftover wiring and removes it when it stops. The written files hold absolute
paths for this machine, so they are gitignored.

## Using it

Human side:

| command                      | what it does                                              |
| ---------------------------- | --------------------------------------------------------- |
| `:AgentType [auto\|review]`  | start a session — the short form of `:AgentTypeStart`     |
| `:AgentTypeMcp [harness]`   | start a session **and** register the MCP (see below)      |
| `:AgentTypeAsk [prompt]`     | ask about the **marked text** (or the cursor line); starts the session |
| `:AgentTypeMode auto`        | switch between review/auto                                |
| `:AgentTypeStatus`           | shared buffers, open requests, unhandled changes          |
| `:AgentTypeStop`             | end the session and remove the MCP it registered; undoes a write still in progress (`!` keeps it) |

Start a session, then tell your agent in the other window that it has
started. With `atm install-mcp` run once, the agent's harness already knows
the tool and the workflow — the MCP instructions teach it to listen for your
changes and act only when they are clearly directed at it. The start message
also shows where the briefing lives for anything else:

```
agent_type: live on 3 buffer(s) (auto)
agent mcp: run :AgentTypeMcp (or 'atm install-mcp') to wire your harnesses
agent briefing: /tmp/type-with-me/my-project-1a2b3c4d/AGENT.md
agent tool: atm
```

The briefing is written for the agent: what it can do, the commands, and the
rules. After that you just edit and talk:

- **Just type.** Comments have no fixed style: write "can you tighten this
  paragraph?" on the paragraph, and the moment you stop typing it is an
  unhandled change the agent reads. If it is clear what to do, the agent
  does exactly that — the answer or edit arrives in the buffer — and the
  mark clears. If it is not, the agent keeps listening.
- **Mark and ask.** Mark text (`V`, `vip`, …) and run `:AgentTypeAsk rewrite
  this tighter` when you want to be explicit. The request carries the
  marked text and where it is.
- **Just point.** Run `:AgentTypeAsk` without a mark and the request carries
  the line your cursor was on.

Agent side — `atm`, from any directory of the project:

```sh
atm wait                                  # block until you edit, ask, answer or stop
atm changes                               # your edits, not yet handled (with their text)
atm cat [BUFFER]                          # live buffer text, unsaved edits included
atm buffers                               # the shared buffers
atm requests                              # what you marked and asked
atm push --expect "<current text>" --text "<new text>" [--note "what I do"]
atm type "more words "                    # keep typing where the last push ended
atm handled --id N | --all                # mark a change read (no action needed)
atm status                                # mode, buffers, unhandled changes
```

**Text is the address.** The agent never sends a position. A push quotes the
text it wants to replace, and the text it wants there instead:

```sh
atm push --expect "Errors come back as plain text." --text "Errors come back as JSON."
atm handled --id 3                        # read it, no action needed
```

- The quoted text must appear **exactly once** in the buffer. It is removed
  at once and the new text is typed live.
- Did you edit that text since the agent read it? The quote no longer
  matches and the call fails with `stale_text`: the agent re-reads and
  quotes what is there now. That is the interruption check, and it needs no
  line numbers or version counters from the agent.
- Does the quote appear several times? The call fails with
  `ambiguous_text`; the agent quotes a longer piece, or passes
  `--request ID` to match inside the text of that request.
- With several buffers open, `--buffer <nr>` picks one (the numbers come
  from `atm buffers`); without it the write goes to the buffer of your
  latest request.
- If you type **inside** the text the agent is writing at that moment, nvim
  stops the write, undoes it and fails the agent's call with
  `interrupted_by_human`. What you typed stays.

Sessions are found by project. nvim keys the session by the git root of its
working directory (or the directory itself outside a repository) and keeps
it at `${TMPDIR:-/tmp}/type-with-me/<project>-<hash>/`; `atm` computes the
same path wherever in the project it runs, and falls back to the only active
session otherwise. `--dir` and `$ATM_DIR` override the lookup.

Tuning the typing animation and the size limits:

```vim
let g:agent_type_typing_ms = 25        " ms per character
let g:agent_type_typing_cap_ms = 700   " no write takes longer than this
let g:agent_type_max_push = 4000       " bytes per push (--expect and --text)
let g:agent_type_max_type = 200        " bytes per atm type
let g:agent_type_max_note = 80         " bytes per --note flashed in the message area
let g:agent_type_max_change = 4000     " bytes stored per change in the ledger
```

### MCP, wired in for your harness

`atm mcp` serves the same commands over MCP (stdio): one tool per command
(`atm_wait`, `atm_changes`, `atm_handled`, `atm_push`, …), each running the
very code the binary runs. Its handshake instructions teach the agent the
workflow: listen with `atm_wait`, read your unhandled changes, judge
whether they are directed at it, act only when clear, reply in the buffer.
Run `atm install-mcp` once per repository and both opencode and claude code
pick it up automatically — started from the project root, so the agent is
scoped to the right session with no `--dir`:

```json
{ "mcpServers": { "agent-type": { "command": "/path/to/bin/atm", "args": ["mcp"] } } }
```

## For maintainers

Quality gates (lua and python lint, unit tests, and an integration suite
that drives a real nvim in docker): `make check`. `make run` opens the
docker sandbox on a demo file. Design notes and the protocol reference are
in **RESEARCH.md**.
