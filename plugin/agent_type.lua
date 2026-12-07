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

-- :AgentTypeStart [auto|review] — share every normal buffer of this nvim for
-- collaboration. Default mode is review: every agent write is prompted.
vim.api.nvim_create_user_command("AgentTypeStart", function(opts)
  local mode = vim.trim(opts.args or ""):lower()
  if mode == "" then
    mode = "review"
  end
  if mode ~= "auto" and mode ~= "review" then
    vim.notify("agent_type: mode must be 'auto' or 'review'", vim.log.levels.ERROR)
    return
  end
  require("agent_type").start({ mode = mode })
end, {
  nargs = "?",
  complete = complete_mode,
  desc = "Start agent-type collaboration on all buffers (review|auto)",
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

-- :AgentTypeAsk [prompt] — send a request to the agent without touching the
-- buffer. It carries the marked text, or the cursor line when nothing is
-- marked. Typing an `agent:` line into a buffer works the same way.
vim.api.nvim_create_user_command("AgentTypeAsk", function(opts)
  require("agent_type").ask(vim.trim(opts.args or ""))
end, {
  nargs = "*",
  desc = "Ask the agent about the marked text (or the cursor line)",
})

-- Toggle an optional debug side panel: what the agent sends and what nvim
-- answers, live. Off by default; purely for when the human wants to look.
vim.api.nvim_create_user_command("AgentTypeDebug", function()
  require("agent_type").debug_toggle()
end, { desc = "Toggle the agent-type debug side panel (protocol traffic)" })
