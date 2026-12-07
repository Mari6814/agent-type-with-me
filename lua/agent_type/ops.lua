-- agent_type.ops: pure text helpers for the agent's writes.
--
-- Buffer text is the address: the agent never sends positions, it quotes the
-- text it wants to replace. All helpers work on `lines` (nvim_buf_get_lines
-- output) joined with "\n" and 0-based byte offsets into that joined text.

local M = {}

function M.split_lines(text)
  return vim.split(text, "\n", { plain = true })
end

-- 0-based byte offset of a 0-based (row, col) position.
function M.pos_to_offset(lines, row, col)
  local off = col
  for i = 1, row do
    off = off + #lines[i] + 1
  end
  return off
end

-- 0-based (row, col) of a 0-based byte offset.
function M.offset_to_pos(lines, off)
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
function M.range_text(lines, sp, ep)
  if sp[1] == ep[1] then
    return lines[sp[1] + 1]:sub(sp[2] + 1, ep[2])
  end
  local out = { lines[sp[1] + 1]:sub(sp[2] + 1) }
  for i = sp[1] + 2, ep[1] do
    out[#out + 1] = lines[i]
  end
  out[#out + 1] = lines[ep[1] + 1]:sub(1, ep[2])
  return table.concat(out, "\n")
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

-- Shortened one-line form of a text, for prompts and the debug panel.
function M.preview(text, keep)
  local out = tostring(text or ""):gsub("\n", "\\n")
  if #out > (keep or 60) then
    return out:sub(1, (keep or 60) - 3) .. "..."
  end
  return out
end

return M
