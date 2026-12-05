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

*You mark the Intro section and ask for a tighter rewrite. The agent
answers with a plan in a bottom scratch split, declares its working
section (gutter `»`, shaded lines, "section 5-6: tightening the intro"),
and types the replacement live across both lines. While it is still
typing, you mark the Flags section and ask the next change — no
interruption, the request simply queues. Both land in the buffer; the
file on disk is untouched. Re-record with `make record`.*

## What you see while it works

- gutter **`A`** + right-aligned **`@agent`** — the agent's caret, the
  line it is actively typing into
- gutter **`»`** + shaded background + a label like
  **`section 5-6: tightening the intro`** — the section the agent declared
  it is working on (it can attach its own note to it)
- gutter **`•`** + amber tint on your lines — **your changes the agent has
  not processed yet**; they clear the moment the agent's next op proves it
  re-read the buffer
- **`@agent (interrupted)`** in red — you typed into the line the agent is
  working in: its in-flight op fails and it re-reads before continuing.
  Editing anything else — inside or outside its section — is fine and
  never blocks you
- an optional scratch buffer the agent can open as a split or a
  copen-style bottom popup (plans, diffs it is about to apply, questions)

If you want the interruption close-up, it is kept out of the README on
purpose: `demo/interruption.gif` (re-record with `make record-interrupt`).

## Using it

Human side — nvim, plus docker (or a locally installed nvim) and python3:

```sh
make run        # nvim sandbox in docker, gates run first
```

| command                    | what it does                                    |
| -------------------------- | ----------------------------------------------- |
| `:AgentTypeStart [review]` | share this buffer; `review` prompts per edit, `auto` applies directly |
| `:AgentTypeAsk <prompt>`   | send a request about the **marked text**        |
| `:AgentTypeMode auto`      | switch between review/auto                      |
| `:AgentTypeStatus`         | revision, agent caret, section, scratch         |
| `:AgentTypeStop`           | end the session                                 |

Agent side — from the same repo, any shell (or MCP):

```sh
bin/atm status          # live state: revision, nonce, caret, marked text, section
bin/atm cat             # the LIVE buffer (unsaved edits included)
bin/atm requests        # your mark-and-ask requests
bin/atm submit region --line 5 --count 3 --text "tightening the intro"
bin/atm submit scratch --style bottom --text "plan: ..."
bin/atm type "hello "   # word-sized op at the agent caret
bin/atm submit apply_diff --file fix.patch
bin/atm watch           # block until you type or ask something
```

MCP server for agent harnesses:

```json
{ "mcpServers": { "agent-type": { "command": "/path/to/repo/bin/atm-mcp" } } }
```

Rejected or interrupted edits come back as failed tool calls (`stale_nonce`
and friends), so the agent always knows it must re-read before continuing.

Design notes, the protocol spec, why instant.nvim does not fit this
workflow, and how the docker sandbox keeps everything tidy:
see **RESEARCH.md**. Quality gates: `make check` (lua + python lint, unit
tests, docker integration suite with a deterministic fake agent).
