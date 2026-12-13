-- agent_type.ops: pure text helpers for the agent's writes.
--
-- Buffer text is the address: the agent never sends positions, it quotes the
-- text it wants to replace. All helpers work on `lines` (nvim_buf_get_lines
-- output) joined with "\n" and 0-based byte offsets into that joined text.
-- Positions past the end (extmarks legitimately sit one row past the last
-- line after deletions) are clamped instead of indexing nil lines.

local M = {}

function M.split_lines(text)
  return vim.split(text, "\n", { plain = true })
end

-- 0-based byte offset of a 0-based (row, col) position. A row past the last
-- line is the virtual position after the final newline (offset #text + 1).
function M.pos_to_offset(lines, row, col)
  local n = #lines
  if n == 0 then
    return 0
  end
  row = math.max(0, math.min(row, n))
  local off = 0
  for i = 1, row do
    off = off + #lines[i] + 1
  end
  if row < n then
    off = off + math.min(math.max(col, 0), #lines[row + 1])
  end
  return off
end

-- 0-based (row, col) of a 0-based byte offset.
function M.offset_to_pos(lines, off)
  off = math.max(0, off)
  for i = 1, #lines do
    local len = #lines[i]
    if off <= len then
      return { i - 1, off }
    end
    off = off - len - 1
  end
  local last = lines[#lines]
  return { #lines - 1, last and #last or 0 }
end

-- Text between two 0-based positions (start inclusive, end exclusive).
-- Positions are clamped to the buffer; an end on the virtual row past the
-- last line includes that final newline.
function M.range_text(lines, sp, ep)
  if #lines == 0 then
    return ""
  end
  local joined = table.concat(lines, "\n")
  local a = M.pos_to_offset(lines, sp[1], sp[2])
  local b = M.pos_to_offset(lines, ep[1], ep[2])
  if b <= a then
    return ""
  end
  if b > #joined then
    return joined:sub(a + 1) .. "\n"
  end
  return joined:sub(a + 1, b)
end

-- 0-based start offsets of every occurrence of `needle` in `text` that lies
-- inside [from, to).
function M.find_all(text, needle, from, to)
  local hits = {}
  local init = from + 1
  while true do
    local s, e = text:find(needle, init, true)
    if not s or e > to then
      return hits
    end
    hits[#hits + 1] = s - 1
    init = s + 1
  end
end

return M
