-- agent_type plugin entry point: user commands.
if vim.g.loaded_agent_type then
  return
end
vim.g.loaded_agent_type = true

local function complete_mode(arg_lead)
  local matches = {}
  for _, m in ipairs({ "auto", "review" }) do
    if vim.startswith(m, arg_lead) then
      table.insert(matches, m)
    end
  end
  return matches
end

local function complete_harness(arg_lead)
  local matches = {}
  for _, h in ipairs({ "claude", "opencode", "all" }) do
    if vim.startswith(h, arg_lead) then
      table.insert(matches, h)
    end
  end
  return matches
end

local function start_session(opts)
  local mode = vim.trim(opts.args or ""):lower()
  if mode == "" then
    mode = "auto"
  end
  if mode ~= "auto" and mode ~= "review" then
    vim.notify("agent_type: mode must be 'auto' or 'review'", vim.log.levels.ERROR)
    return
  end
  require("agent_type").start({ mode = mode })
end

-- :AgentTypeStart [auto|review] — share every normal buffer of this nvim for
-- collaboration. Default mode is auto: writes apply directly, the text-match
-- check is the safety net. Review mode prompts for every write.
vim.api.nvim_create_user_command("AgentTypeStart", function(opts)
  start_session(opts)
end, {
  nargs = "?",
  complete = complete_mode,
  desc = "Start agent-type collaboration on all buffers (auto|review)",
})

-- :AgentType [auto|review] — the short form of :AgentTypeStart.
vim.api.nvim_create_user_command("AgentType", function(opts)
  start_session(opts)
end, {
  nargs = "?",
  complete = complete_mode,
  desc = "Start agent-type collaboration (short for :AgentTypeStart)",
})

-- Stop the session. A write still being typed is put back; use
-- :AgentTypeStop! to leave what was typed so far.
vim.api.nvim_create_user_command("AgentTypeStop", function(opts)
  require("agent_type").stop(nil, { restore = not opts.bang })
end, {
  bang = true,
  desc = "Stop the session; undoes the write in progress (! keeps it)",
})

vim.api.nvim_create_user_command("AgentTypeMode", function(opts)
  local m = vim.trim(opts.args or ""):lower()
  if m == "" then
    require("agent_type").status()
    return
  end
  if not require("agent_type").set_mode(m) then
    vim.notify("agent_type: mode must be 'auto' or 'review'", vim.log.levels.ERROR)
  end
end, {
  nargs = "?",
  complete = complete_mode,
  desc = "Show or set the agent-type mode (auto|review)",
})

vim.api.nvim_create_user_command("AgentTypeStatus", function()
  require("agent_type").status()
end, { desc = "Show agent-type session status" })

-- Answer a pending review edit without focusing the prompt window.
-- y = accept, n = reject, a = accept this and switch to auto, q = stop session.
vim.api.nvim_create_user_command("AgentTypeAnswer", function(opts)
  local a = vim.trim(opts.args or ""):lower()
  if not require("agent_type").answer(a) then
    vim.notify(
      "agent_type: answer must be y/n/a/q (a also works without a pending edit)",
      vim.log.levels.WARN
    )
  end
end, {
  nargs = 1,
  desc = "Answer the pending review edit: y|n|a|q",
})

-- :AgentTypeAsk [prompt] — send an explicit request to the agent without
-- touching the buffer. It carries the marked text, or the cursor line when
-- nothing is marked. Asking starts the session when none is running.
-- Ordinary typed comments need no style: the agent reads every change and
-- judges; use this when you want to be unambiguous.
vim.api.nvim_create_user_command("AgentTypeAsk", function(opts)
  require("agent_type").ask(vim.trim(opts.args or ""))
end, {
  nargs = "*",
  desc = "Ask the agent about the marked text (starts the session)",
})

-- :AgentTypeMcp [claude|opencode|all] — start the session and register the
-- MCP for the harnesses this project uses. Without an argument it wires
-- what it finds: .claude (or .mcp.json) → claude, .opencode (or an
-- opencode.json) → opencode, both when both exist.
vim.api.nvim_create_user_command("AgentTypeMcp", function(opts)
  require("agent_type").mcp(vim.trim(opts.args or ""))
end, {
  nargs = "?",
  complete = complete_harness,
  desc = "Start the session and register the MCP (claude|opencode|all, auto-detected)",
})

-- Toggle an optional debug side panel: what the agent sends and what nvim
-- answers, live. Off by default; purely for when the human wants to look.
vim.api.nvim_create_user_command("AgentTypeDebug", function()
  require("agent_type").debug_toggle()
end, { desc = "Toggle the agent-type debug side panel (protocol traffic)" })
