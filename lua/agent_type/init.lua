-- agent_type: live human<->agent collaboration on the nvim buffers.
-- See README.md in the repository root for how it works.

local session = require("agent_type.session")
local util = require("agent_type.util")

local M = {}

M.version = "0.5.0"

-- The directory this plugin was installed into (its bin/ holds the agent CLI).
M.root = util.plugin_root()

-- Start the session and register the MCP for this project.
function M.start(opts)
  return session.start(opts)
end

function M.stop(reason, opts)
  return session.stop(reason, opts)
end

function M.active()
  return session.active()
end

-- Send `range` ({line1, line2}, or nil for the cursor line) to the agent.
function M.ask(prompt, range)
  return session.ask(prompt, range)
end

function M.approve_edit(id)
  return session.approve_edit(id)
end

function M.approve_all()
  return session.approve_all()
end

function M.undo_edit(id)
  return session.undo_edit(id)
end

function M.undo_all()
  return session.undo_all()
end

function M.set_mode(mode)
  return session.set_mode(mode)
end

function M.mode()
  return session.mode()
end

function M.notify(msg, level)
  return session.notify(msg, level)
end

function M.wire_mcp()
  return session.wire_mcp()
end

-- internal, for tests
M._session = session

return M
