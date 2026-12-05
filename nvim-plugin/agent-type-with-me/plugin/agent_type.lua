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

-- :AgentTypeStart [auto|review] — make the current buffer available for
-- collaboration. Default mode is review: every agent edit is prompted.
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
  desc = "Start agent-type collaboration on this buffer (review|auto)",
})

-- Stop the session. If the agent has a declared working section, stopping
-- reverts it to its pre-edit snapshot and the agent's next call fails with
-- session_stopped. Use :AgentTypeStop! to keep the agent's edits.
vim.api.nvim_create_user_command("AgentTypeStop", function(opts)
  require("agent_type").stop(nil, { restore = not opts.bang })
end, {
  bang = true,
  desc = "Stop the session; reverts the agent's working section (! keeps its edits)",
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

-- Send a request about the MARKED text (last visual selection) without
-- touching the buffer: the prompt, the selection and the marked content go
-- straight to the agent's feed.
vim.api.nvim_create_user_command("AgentTypeAsk", function(opts)
  local prompt = vim.trim(opts.args or "")
  require("agent_type").ask(prompt)
end, {
  nargs = "+",
  desc = "Ask the agent to do something with the marked text (no comment inserted)",
})

-- Toggle an optional debug side panel: what the agent sends and what nvim
-- answers, live. Off by default; purely for when the human wants to look.
vim.api.nvim_create_user_command("AgentTypeDebug", function()
  require("agent_type").debug_toggle()
end, { desc = "Toggle the agent-type debug side panel (protocol traffic)" })
