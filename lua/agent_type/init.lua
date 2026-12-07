-- agent_type: live human<->agent collaboration on the nvim buffers.
-- See README.md in the repository root for how it works.

local session = require("agent_type.session")
local util = require("agent_type.util")

local M = {}

M.version = "0.3.0"

-- The directory this plugin was installed into (its bin/ holds the agent CLI).
M.root = util.plugin_root()

function M.start(opts)
  return session.start(opts)
end

function M.stop(reason, opts)
  return session.stop(reason, opts)
end

function M.set_mode(mode)
  return session.set_mode(mode)
end

function M.status()
  session.status()
end

function M.answer(arg)
  return session.answer(arg)
end

function M.ask(prompt)
  return session.ask(prompt)
end

function M.mcp(arg)
  return session.mcp(arg)
end

function M.debug_toggle()
  return session.debug_toggle()
end

-- internal, for tests
M._session = session

return M
