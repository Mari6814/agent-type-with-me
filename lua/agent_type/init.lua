-- agent_type: live human<->agent collaboration on the nvim buffers.
-- See README.md in the repository root for how it works.

local session = require("agent_type.session")
local util = require("agent_type.util")

local M = {}

M.version = "0.3.0"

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

-- internal, for tests
M._session = session

return M
