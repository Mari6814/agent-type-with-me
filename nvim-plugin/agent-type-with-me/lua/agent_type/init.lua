-- agent_type: live human<->agent collaboration on one nvim buffer.
-- See README.md in the repository root for the protocol description.

local session = require("agent_type.session")

local M = {}

M.version = "0.1.0"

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

function M.debug_toggle()
  return session.debug_toggle()
end

-- internal, for tests
M._session = session

return M
