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
    at.wire_mcp()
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

local function complete_mode(arg_lead)
  local matches = {}
  for _, m in ipairs({ "auto", "approve" }) do
    if vim.startswith(m, arg_lead) then
      table.insert(matches, m)
    end
  end
  return matches
end

-- auto: writes apply directly. approve: writes land as pending regions
-- settled afterwards with the cursor in the region (see below). The mode
-- can also be preset with g:agent_type_mode.
vim.api.nvim_create_user_command("AgentTypeMode", function(opts)
  local m = vim.trim(opts.args or ""):lower()
  if m == "" then
    require("agent_type").notify("agent_type: mode = " .. require("agent_type").mode())
    return
  end
  if not require("agent_type").set_mode(m) then
    require("agent_type").notify(
      "agent_type: mode must be 'auto' or 'approve'",
      vim.log.levels.ERROR
    )
  end
end, {
  nargs = "?",
  complete = complete_mode,
  desc = "Show or set the agent-type mode (auto|approve)",
})

vim.api.nvim_create_user_command("AgentTypeApprove", function(opts)
  require("agent_type").approve_edit(tonumber(opts.args))
end, { nargs = "?", desc = "Approve the pending agent edit under the cursor (or by region id)" })

vim.api.nvim_create_user_command("AgentTypeUndoEdit", function(opts)
  require("agent_type").undo_edit(tonumber(opts.args))
end, { nargs = "?", desc = "Undo the agent edit under the cursor (or by region id)" })
