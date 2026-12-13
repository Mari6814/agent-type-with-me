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
- **Just type.** Any comment, no marker. Or send a prompt with
  `:AgentType <prompt>` (or over a visual range). The agent listens in the
  background and acts when it is clear what you mean.
- The agent acts only in a turn opened by your input: it claims the areas
  it may write into (gutter `A`) and types there, or answers with a comment.
- Type inside a claimed area and its write stops and is undone. Your words
  stay, the claim is lost, and the agent re-reads and tries again
  ([close-up](demo/interruption.gif)). Typing anywhere else never blocks you.
- Optional **approve mode** (`:AgentTypeApprove approve`): writes land
  pending, and you keep or take them back with the cursor in the area
  (`:AgentTypeApprove` / `:AgentTypeUndo`).
- The agent never saves. `:w` stays yours.

## Install

Neovim 0.10+ and `python3` (the gutter signs need `signcolumn` not to be
`no`; the default `auto` is fine). With lazy.nvim:

```lua
{ url = "git@github.com:Mari6814/agent-type-with-me.git" },
```

For CLI use, put the plugin's `bin/` on your `PATH`.

## Commands

| command | what it does |
| --- | --- |
| `:AgentType` | start the session and register the MCP |
| `:'<,'>AgentType [prompt]` | send the marked lines (or the cursor line) to the agent |
| `:AgentTypeStop` | end the session and remove the MCP (`!` keeps an in-progress/pending write) |
| `:AgentTypeApprove` | keep the pending edit under the cursor (`all`: every pending edit) |
| `:AgentTypeApprove auto\|approve` | set the writing mode |
| `:AgentTypeUndo` | take back the agent edit under the cursor (`all`: every pending edit) |

The first `:AgentType` in a project wires the MCP for the agent setup it
finds; if it finds none it asks which one to create. Set
`let g:agent_type_mcp = "claude"` (or `"opencode"`, `"all"`, `v:false`) to
skip the question.

## On screen

- **`A`**: the agent claimed this area, is writing it, or awaits your
  approval. Red `A`: you interrupted it.
- **`•`**: your change, not read by the agent yet.
- Messages show on the bottom line; a long one opens a scratchpad at the
  bottom (close it with `q` in the pad).
- In approve mode a hint sits under the pending area:
  `@pending: :AgentTypeApprove / :AgentTypeUndo` (it shortens in narrow
  windows).

## For agents and scripts

`bin/atm` is the interface (the MCP server wraps it). `atm --help` lists
the commands.

```sh
$ atm --help
usage: atm [-h] [-v]
           {status,buffers,cat,changes,claim,push,release,consume,note,wait,notifications,state-dir,sessions,install-mcp,uninstall-mcp,mcp} ...
```

- `atm wait` blocks until the human does something; `atm changes` (or
  `atm cat`) shows what they wrote. Reading clears the dots.
- Act inside a turn. `atm consume --id N` (or only part of the change
  with `--expect`) opens one; a `:AgentType <prompt>` ask already opened
  one, so claim directly. In the turn, claim areas
  (`atm claim --expect "..."`) or send one note (`atm note "..."`). One
  turn allows several claims.
- Write inside a claim with `atm push --claim N --text "..."`. If the
  human edits inside it while you write, the write is undone: re-read and
  try again.
- Exit codes: 0 ok, 1 rejected, 2 timeout, 3 no session.
