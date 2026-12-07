-- Recording probe, evaluated in the recorded nvim once per frame (see
-- demo/rec_capture.sh). Returns "<you row> <you col> <agent row> <agent col>
-- <mode>": 1-based terminal cells of the human's cursor and of the agent's
-- caret (0 0 when there is none on screen).
local api = vim.api

-- the screen cell of byte column `col` (0-based) in line `lnum` of `win`;
-- one cell past the end when the column is past the line's last character
local function cell(win, lnum, col)
  local buf = api.nvim_win_get_buf(win)
  local line = api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
  if #line == 0 then
    local p = vim.fn.screenpos(win, lnum, 1)
    return p.row, p.col
  end
  if col >= #line then
    local p = vim.fn.screenpos(win, lnum, #line)
    return p.row, p.row > 0 and p.endcol + 1 or 0
  end
  local p = vim.fn.screenpos(win, lnum, col + 1)
  return p.row, p.col
end

local mode = api.nvim_get_mode().mode
local hr, hc
if mode:sub(1, 1) == "c" then
  hr, hc = vim.o.lines, vim.fn.getcmdpos() + 1
else
  local c = api.nvim_win_get_cursor(0)
  hr, hc = cell(0, c[1], c[2])
end

local ar, ac = 0, 0
local ok, session = pcall(function()
  return require("agent_type")._session
end)
local caret = ok and session.caret and session.caret()
if caret then
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_get_buf(win) == caret.buf then
      ar, ac = cell(win, caret.lnum, caret.col)
      break
    end
  end
end

return string.format("%d %d %d %d %s", hr, hc, ar, ac, mode)
