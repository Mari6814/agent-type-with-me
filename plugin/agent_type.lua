-- agent_type plugin entry point: user commands.
if vim.g.loaded_agent_type then
  return
end
vim.g.loaded_agent_type = true

-- :AgentType — start the session and register the MCP.
-- :'<,'>AgentType [prompt] — send the marked text (with an optional prompt)
-- to the agent; :AgentType <prompt> sends the cursor line. Both start the
-- session when none is running.
vim.api.nvim_create_user_command("AgentType", function(opts)
  local prompt = vim.trim(opts.args or "")
  local at = require("agent_type")
  if opts.range > 0 then
    at.ask(prompt, { opts.line1, opts.line2 })
  elseif prompt ~= "" then
    at.ask(prompt)
  elseif at.active() then
    vim.notify("agent_type: session already active")
  else
    at.start()
  end
end, {
  nargs = "*",
  range = true,
  desc = "Start the agent session; with a selection, send it to the agent",
})

-- Stop the session. A write still being typed is put back; use
-- :AgentTypeStop! to leave what was typed so far.
vim.api.nvim_create_user_command("AgentTypeStop", function(opts)
  require("agent_type").stop(nil, { restore = not opts.bang })
end, {
  bang = true,
  desc = "Stop the session; undoes the write in progress (! keeps it)",
})
