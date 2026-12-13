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

local function complete_approve(arg_lead)
  local matches = {}
  for _, m in ipairs({ "all", "auto", "approve" }) do
    if vim.startswith(m, arg_lead) then
      table.insert(matches, m)
    end
  end
  return matches
end

-- :AgentTypeApprove [all|auto|approve] — approve the pending edit under the
-- cursor, every pending edit with `all`, or set the writing mode (auto:
-- writes apply directly; approve: writes land pending for you to settle).
vim.api.nvim_create_user_command("AgentTypeApprove", function(opts)
  local at = require("agent_type")
  local arg = vim.trim(opts.args or ""):lower()
  if arg == "" then
    at.approve_edit()
  elseif arg == "all" then
    at.approve_all()
  elseif arg == "auto" or arg == "approve" then
    at.set_mode(arg)
  else
    at.notify("agent_type: expected all, auto or approve (or no argument)", vim.log.levels.ERROR)
  end
end, {
  nargs = "?",
  complete = complete_approve,
  desc = "Approve the edit under the cursor (all: every pending; auto|approve: set the mode)",
})

-- :AgentTypeUndo [all] — take back the agent edit under the cursor, or
-- every pending edit with `all`.
vim.api.nvim_create_user_command("AgentTypeUndo", function(opts)
  local at = require("agent_type")
  local arg = vim.trim(opts.args or ""):lower()
  if arg == "" then
    at.undo_edit()
  elseif arg == "all" then
    at.undo_all()
  else
    at.notify("agent_type: expected all (or no argument)", vim.log.levels.ERROR)
  end
end, {
  nargs = "?",
  complete = function(arg_lead)
    return vim.startswith("all", arg_lead) and { "all" } or {}
  end,
  desc = "Undo the agent edit under the cursor (all: every pending edit)",
})
