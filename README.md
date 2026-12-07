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
buffer**: a line such as `# agent: tighten this paragraph` is a message, and
so is marking text and running `:AgentTypeAsk tighten this`. The agent reads
the live buffer and types its changes word by word while I watch. It never
writes the file — saving stays mine (`:w`).

![showcase](demo/recording.gif)

*You mark the Intro section and ask for a tighter rewrite. The agent reads
the request, replaces the marked text — the old text goes at once, the new
text streams in live — and while it still types you already mark the Flags
section and ask the next change. At the end you ask a *question* instead
("where else is the --plain-errors flag referenced?") and the agent answers
in a scratch panel rather than touching the text. The file on disk is
untouched. Re-record with `make record`.*

Typing inside the text the agent is writing is the close-up kept out of the
README on purpose: `demo/interruption.gif` — the write stops and is undone,
your words stay, the `@agent` marker turns red, and the agent re-reads and
tries again (re-record with `make record-interrupt`).

## What you see while it works

- gutter **`A`** + right-aligned **`@agent`** — where the agent will type next
- gutter **`»`** + shaded lines + a label like **`@agent typing 5-6`** — the
  text the agent is writing right now
- gutter **`•`** + amber tint on your lines — **your changes the agent has
  not processed yet**; they clear when the agent's next write completes
- **`@agent (interrupted)`** in red — you typed **inside the text the agent
  was writing**: that write was stopped and undone (your keystrokes stay),
  and the agent must re-read before continuing. Typing anywhere else never
  blocks you.
- a **scratch panel** the agent opens to **answer a question** instead of
  editing text (it replies there and removes your `agent:` line)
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

## Using it

Human side:

| command                      | what it does                                              |
| ---------------------------- | --------------------------------------------------------- |
| `:AgentTypeStart [auto]`     | share every normal buffer; `auto` applies writes directly |
| `:AgentTypeAsk [prompt]`     | send a request about the **marked text** (or the cursor line) |
| `:AgentTypeMode auto`        | switch between review/auto                                |
| `:AgentTypeStatus`           | shared buffers, open requests, scratch panel              |
| `:AgentTypeStop`             | end the session; undoes a write still in progress (`!` keeps it) |

Start a session, then tell your agent to read the briefing whose path the
start message shows:

```
agent_type: live on 3 buffer(s) (auto)
agent briefing: /tmp/type-with-me/my-project-1a2b3c4d/AGENT.md
agent tool: atm
```

The briefing is written for the agent: what it can do, the commands, and the
rules. After that you just edit and talk:

- **`agent:` lines.** Type a line that starts with `agent:` (after optional
  comment characters such as `#`, `//` or `<!--`) in any shared buffer, for
  example `# agent: is this section still accurate?`. It becomes a request
  the moment you stop typing; the agent answers and removes the line.
- **Mark and ask.** Mark text (`V`, `vip`, …) and run `:AgentTypeAsk rewrite
  this tighter`. The request carries the marked text and where it is.
- **Just point.** Run `:AgentTypeAsk` without a mark and the request carries
  the line your cursor was on.

Agent side — `atm`, from any directory of the project:

```sh
atm wait                                  # block until you edit, ask, answer or stop
atm requests                              # what you asked, newest last (open ones only)
atm buffers                               # the shared buffers
atm cat [BUFFER]                          # live buffer text, unsaved edits included
atm push --expect "<current text>" --text "<new text>"
atm type "more words "                    # keep typing where the last push ended
atm scratch --text "an answer"            # answer panel (--text "" closes it)
atm status                                # mode, buffers, open requests
```

**Text is the address.** The agent never sends a position. A push quotes the
text it wants to replace, and the text it wants there instead:

```sh
atm push --expect "Errors come back as plain text." --text "Errors come back as JSON."
atm push --expect "# agent: is this section still accurate?\n" --text ""   # remove a handled line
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
let g:agent_type_max_scratch = 4000    " bytes in the answer panel
```

### MCP, if you want it

`atm mcp` serves the same commands over MCP (stdio): one tool per command
(`atm_wait`, `atm_requests`, `atm_push`, …), each running the very code the
binary runs. Register it with your harness yourself if you prefer native
tools; the session starts and stops with nvim either way.

```json
{ "mcpServers": { "agent-type": { "command": "/path/to/bin/atm", "args": ["mcp"] } } }
```

## For maintainers

Quality gates (lua and python lint, unit tests, and an integration suite
that drives a real nvim in docker): `make check`. `make run` opens the
docker sandbox on a demo file. Design notes and the protocol reference are
in **RESEARCH.md**.
