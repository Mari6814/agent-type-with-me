# Agent, type with me!

Work on a file **together** with your coding agent, live in Neovim. Type a
comment right on a paragraph; the agent reads it and types its edit into
your buffer while you keep working. No copying, no switching windows, no
"the paragraph after the flags list".

![showcase](demo/recording.gif)

*Orange is you, green is the agent. You type a comment on the intro; the
agent replaces it with the rewrite, typing live, while you ask a question
further down. It answers that one in the status line.*

## How it works

- `:AgentType` shares your open buffers (unsaved edits included) with the
  agent and registers its MCP server for Claude Code or opencode.
- **Just type.** Any comment, no marker. The agent listens in the
  background, and when it's clear what you mean, it acts. When it isn't, it
  keeps listening.
- The agent answers **in the text** (typed live, with a short comment in
  the status line) or **with only the comment** when there's nothing to
  change.
- Type inside the text the agent is writing and its write stops and is
  undone. Your words stay, and the agent re-reads and tries again
  ([close-up](demo/interruption.gif)). Typing anywhere else never blocks you.
- The agent never saves. `:w` stays yours.

## Install

Neovim 0.10+ and `python3`. With lazy.nvim:

```lua
{ url = "git@github.com:Mari6814/agent-type-with-me.git" },
```

## Use

| command                    | what it does                                              |
| -------------------------- | --------------------------------------------------------- |
| `:AgentType`               | start the session and register the MCP for your agent     |
| `:'<,'>AgentType [prompt]` | send the marked text to the agent (starts the session)    |
| `:AgentType <prompt>`      | send the cursor line with a prompt                        |
| `:AgentTypeStop`           | end the session and remove the MCP again                  |

Then tell your agent the session is running. It picks up the MCP and
starts listening.

The first `:AgentType` in a project registers the MCP for the agent setup it
finds (`.claude`/`.mcp.json` → Claude Code, `.opencode` → opencode). If it
finds none, it asks which one to create. Set
`let g:agent_type_mcp = "claude"` (or `"opencode"`, `"all"`, `v:false`) to
skip the question.

On screen:

- **`@agent`** and a green caret: where the agent types next
- shaded lines with **`@agent typing 5-6`**: what it's writing right now
- **`•`** and amber lines: your changes it hasn't handled yet
- **`@agent (interrupted)`** in red: you typed into its text, so it backed off
- `agent: …` in the message line: its comment (kept in `:messages`)

## For agents and scripts

Everything goes through one CLI, `bin/atm`. The MCP server (`atm mcp`)
exposes the same commands as tools.

```sh
atm wait                                   # block until the human edits, asks or stops
atm changes / atm requests                 # what they typed / marked, not yet handled
atm cat [BUFFER]                           # live buffer text
atm push --expect "<old>" --text "<new>" --note "what I did"   # replace text, typed live
atm handled --id N --note "the answer"     # answer with only a comment
```

Text is the address: `--expect` must appear exactly once in the buffer, or
the call fails (`stale_text`, `ambiguous_text`), and the agent re-reads.

Tuning: `g:agent_type_typing_ms` (default 25 ms per character) and
`g:agent_type_typing_cap_ms` (no write takes longer, default 700).

## For maintainers

`make check` runs lint, unit tests and the docker nvim integration suite.
`make record` and `make record-interrupt` re-record the GIFs. Design notes
and the protocol reference are in [RESEARCH.md](RESEARCH.md).
