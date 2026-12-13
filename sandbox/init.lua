-- ONE-TIME nvim config for agent-type-with-me (copied into a temp dir by
-- sandbox/nvim-isolated / sandbox/nvim-docker; XDG_CONFIG_HOME points there for the
-- duration of the session).
--
-- Placement follows the XDG conventions on both Linux and macOS:
--   config  -> temp dir (this file; it is disposable)
--   data    -> $XDG_DATA_HOME/nvim    (~/.local/share/nvim)   nvim default
--   state   -> $XDG_STATE_HOME/nvim  (~/.local/state/nvim)   nvim default
--   cache   -> $XDG_CACHE_HOME/nvim  (~/.cache/nvim)         nvim default
-- The collaboration session dir itself defaults to
--   ${TMPDIR:-/tmp}/type-with-me/<project key>
-- (see lua/agent_type/util.lua and python/atm_core.py).

local repo = os.getenv("ATM_REPO")
if repo == nil or repo == "" then
  repo = "."
end

-- load the agent-type-with-me plugin from the repo checkout
vim.opt.runtimepath:prepend(repo)

-- sane session options; undo history lands in the XDG data dir, not the repo
vim.opt.swapfile = false
vim.opt.undofile = true
vim.opt.undodir = { vim.fn.stdpath("data") .. "/undo//" }
vim.opt.backup = false
vim.opt.writebackup = false
vim.opt.updatetime = 250
vim.opt.number = true

-- the sandbox runs on the host repo mounted at /workspace: never wire the
-- MCP into it with container paths (tests opt in per case)
vim.g.agent_type_mcp = false

vim.api.nvim_set_hl(0, "AgentTypeRegionApprove", { default = true, bg = "#4a3b26" })
