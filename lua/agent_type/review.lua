-- agent_type.review: the human's accept/reject prompt (review mode).
-- A floating window shows the pending op; y/n/a/q decide it. If the window is
-- closed any other way the edit is rejected, never left half-answered.

local M = {}

local api = vim.api

local win = nil
local buf = nil
local on_decide = nil
local closed_aucmd = nil

local function close()
  if closed_aucmd then
    pcall(api.nvim_del_autocmd, closed_aucmd)
    closed_aucmd = nil
  end
  if win then
    pcall(api.nvim_win_close, win, true)
    win = nil
  end
  if buf then
    pcall(api.nvim_buf_delete, buf, { force = true })
    buf = nil
  end
end

function M.is_open()
  return win ~= nil
end

-- pending: { seq, op, where, preview }
-- decide:  called with "accept" | "reject" | "accept_all" | "stop"
function M.open(pending, decide)
  if M.is_open() then
    return false
  end
  on_decide = decide
  buf = api.nvim_create_buf(false, true)
  local lines = {
    "agent-type: confirm " .. pending.op .. " #" .. pending.seq,
    "where:  " .. pending.where,
    "edit:   " .. pending.preview,
    "",
    "  [y] accept   [n] reject   [a] accept all (auto)   [q] stop session",
  }
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_set_option_value("modifiable", false, { buf = buf })

  local width = 68
  local columns = api.nvim_get_option_value("columns", {})
  local rows = api.nvim_get_option_value("lines", {})
  width = math.min(width, columns - 4)
  -- long edits wrap: grow the window so every line stays visible
  local height = 0
  for _, line in ipairs(lines) do
    height = height + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / math.max(1, width - 2)))
  end
  win = api.nvim_open_win(buf, true, {
    relative = "editor",
    anchor = "NW",
    width = width,
    height = math.min(height, rows - 4),
    col = math.max(0, math.floor((columns - width) / 2)),
    row = math.max(0, math.floor(rows / 2) - 4),
    style = "minimal",
    border = "rounded",
    title = " agent-type ",
    title_pos = "center",
    noautocmd = true,
  })
  if not win then
    buf = nil
    on_decide = nil
    return false
  end

  closed_aucmd = api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      M.decide("reject")
    end,
  })

  local function map(key, decision)
    api.nvim_buf_set_keymap(buf, "n", key, "", {
      nowait = true,
      silent = true,
      noremap = true,
      callback = function()
        M.decide(decision)
      end,
    })
  end

  map("y", "accept")
  map("n", "reject")
  map("a", "accept_all")
  map("q", "stop")
  map("<Esc>", "stop")
  return true
end

function M.decide(decision)
  if not win then
    return
  end
  local cb = on_decide
  close()
  if cb then
    cb(decision)
  end
end

function M.close_all()
  close()
end

return M
