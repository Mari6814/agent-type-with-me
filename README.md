# Agent, type with me!

## The idea

I often want to work through a README or some code interactively with an
agent: go over it, and for one paragraph have the agent update it — while
making sure the related parts of the file get adjusted to match. The usual
setup is one window with the agent and another with the file open. That
works, but every round trip means reloading the file, switching windows,
and *referencing* what I mean ("the paragraph after the flags list") instead
of just **marking the text and asking**, or typing a comment right on the
paragraph. So: what if the agent could see and edit the buffer I'm editing,
live, while I keep reading?

This is that. The agent is connected to my nvim buffer. I point at text by
marking it (`V`, `vip`, …) and running `:AgentTypeAsk <prompt>` — nothing
is inserted into the file — or by typing an inline comment. The agent sees
the request plus the live buffer, and types its changes into the buffer
word by word while I watch; I can already be marking the next request while
it does. It never writes the file — saving stays mine (`:w`).

![showcase](demo/recording.gif)

*You mark the Intro section and ask for a tighter rewrite. The agent just
types: it declares its working section (gutter `»`, shaded lines,
"section 5-6: tightening the intro") and the replacement streams live
across both lines. While it is still typing, you mark the Flags section
and queue the next edit — no interruption. At the end you ask a
*question* instead ("where else is the --plain-errors flag referenced?")
and the agent answers in a scratch panel rather than touching the text.
The file on disk is untouched. Re-record with `make record`.*

## What you see while it works

- gutter **`A`** + right-aligned **`@agent`** — the agent's caret, the
  line it is actively typing into
- gutter **`»`** + shaded background + a label like
  **`section 5-6: tightening the intro`** — the section the agent declared
  it is working on (it can attach its own note to it)
- gutter **`•`** + amber tint on your lines — **your changes the agent has
  not processed yet**; they clear the moment the agent's next op proves it
  re-read the buffer
- **`@agent (interrupted)`** in red — you typed **inside the section the
  agent claimed** (or into its active line): its in-flight op fails and it
  must re-read before continuing — control is back in your hands. Edits
  outside the claimed section only notify it and never block you. An
  interruption never reverts the section; only `:AgentTypeStop` does that
  (`:AgentTypeStop!` keeps the agent's edits).
- a **scratch panel** the agent opens only to **answer a question** you
  asked in the buffer (e.g. `# agent: where else is this referenced?`) —
  it replies there instead of inserting text. Otherwise the agent just
  types; there are no plans or status panels
- `:AgentTypeDebug` — **opt-in** side panel with the live protocol traffic:
  what the agent sends and what nvim answers. Closed and absent by default

If you want the interruption close-up, it is kept out of the README on
purpose: `demo/interruption.gif` (re-record with `make record-interrupt`).

## Using it

Human side — nvim, plus docker (or a locally installed nvim) and python3:

```sh
make install    # links `atm` + `atm-mcp` onto ~/.local/bin (PREFIX=... to change)
make run        # nvim sandbox in docker, gates run first
```

When you run `:AgentTypeStart`, nvim sets up the session and hands you the
briefing for the other window:

```
agent_type: live on demo/README.md (auto)
agent briefing: /run/user/1000/agent-type-with-me/<key>/AGENT.md
first call: atm watch
```

Tell your agent to **read that one file** — it contains the live buffer,
the mode, the session dir, the tool (installed `atm`, or the absolute repo
path), the first commands to call, the rules (nonce, never save the file)
and an MCP snippet. `atm` is not a daemon — every call is a complete
request over the session files, so there is nothing to start or keep
running.

| command                    | what it does                                    |
| -------------------------- | ----------------------------------------------- |
| `:AgentTypeStart [review]` | share this buffer; `review` prompts per edit, `auto` applies directly |
| `:AgentTypeAsk <prompt>`   | send a request about the **marked text**        |
| `:AgentTypeDebug`          | toggle the opt-in protocol-traffic side panel   |
| `:AgentTypeMode auto`      | switch between review/auto                      |
| `:AgentTypeStatus`         | revision, agent caret, section, scratch         |
| `:AgentTypeStop`           | end the session (reverts the agent's working section; `!` keeps it) |

Agent side — from anywhere once installed (`make install`), or as
`bin/atm` from the repo:

```sh
atm status              # live state: revision, nonce, caret, marked text, section
atm cat                 # the LIVE buffer (unsaved edits included)
atm requests            # your mark-and-ask requests
atm submit region --line 5 --count 3 --text "tightening the intro"
atm submit scratch --style bottom --text "answer: ..."   # reply to a question
atm type "hello "       # word-sized op at the agent caret
atm submit apply_diff --file fix.patch
atm watch               # block until you type or ask something
```

Tuning the typing animation (buffer view only — scratch, debug and state
stay instant):

```vim
let g:agent_type_typing_ms = 25        " ms per character; 0 turns it off
let g:agent_type_typing_cap_ms = 700   " cap per op so long text does not crawl
```

MCP server for agent harnesses (the briefing file prints a ready snippet):

```json
{ "mcpServers": { "agent-type": { "command": "/path/to/bin/atm-mcp" } } }
```

Rejected or interrupted edits come back as failed tool calls (`stale_nonce`
and friends), so the agent always knows it must re-read before continuing.

Design notes, the protocol spec, why instant.nvim does not fit this
workflow, and how the docker sandbox keeps everything tidy:
see **RESEARCH.md**. Quality gates: `make check` (lua + python lint, unit
tests, docker integration suite with a deterministic fake agent).
