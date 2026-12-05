-- agent_type.diff: apply a unified diff to the live buffer.
-- Every hunk's context must match the buffer exactly. All hunks are validated
-- BEFORE any is applied, so a rejected diff leaves the buffer untouched.

local M = {}

local api = vim.api

local function parse_header(raw)
  local o, oc, n, nc
  o, oc, n, nc = raw:match("^@@ %-(%d+),(%d+) %+(%d+),(%d+) @@")
  if o then
    return tonumber(o), tonumber(oc), tonumber(n), tonumber(nc)
  end
  o, n, nc = raw:match("^@@ %-(%d+) %+(%d+),(%d+) @@")
  if o then
    return tonumber(o), 1, tonumber(n), tonumber(nc)
  end
  o, oc, n = raw:match("^@@ %-(%d+),(%d+) %+(%d+) @@")
  if o then
    return tonumber(o), tonumber(oc), tonumber(n), 1
  end
  o, n = raw:match("^@@ %-(%d+) %+(%d+) @@")
  if o then
    return tonumber(o), 1, tonumber(n), 1
  end
  return nil
end

-- hunks, err = parse(text)
local function parse(text)
  local hunks = {}
  local cur = nil
  local is_header = function(raw)
    return vim.startswith(raw, "--- ") or vim.startswith(raw, "+++ ")
  end
  for _, raw in ipairs(vim.split(text, "\n", { plain = true })) do
    -- trailing blank piece and file-header lines carry no hunk content
    if raw ~= "" and not is_header(raw) then
      if vim.startswith(raw, "@@") then
        local o, oc, n, nc = parse_header(raw)
        if not o then
          return nil, "bad_hunk_header"
        end
        cur = { old_start = o, old_count = oc, new_start = n, new_count = nc, body = {} }
        table.insert(hunks, cur)
      elseif raw == "\\ No newline at end of file" then
        return nil, "no_newline_marker_unsupported"
      elseif cur == nil then
        return nil, "content_before_hunk"
      else
        local tag = raw:sub(1, 1)
        if tag == " " or tag == "-" or tag == "+" then
          table.insert(cur.body, { tag = tag, text = raw:sub(2) })
        else
          return nil, "bad_diff_line"
        end
      end
    end
  end
  if #hunks == 0 then
    return nil, "no_hunks"
  end
  for _, h in ipairs(hunks) do
    local old, new = 0, 0
    for _, l in ipairs(h.body) do
      if l.tag ~= "+" then
        old = old + 1
      end
      if l.tag ~= "-" then
        new = new + 1
      end
    end
    if old ~= h.old_count or new ~= h.new_count then
      return nil, "hunk_count_mismatch"
    end
  end
  return hunks
end

-- 0-based [start, end) slice of the old buffer covered by hunk h, or nil err
local function slice_range(h, line_count)
  if h.old_count == 0 then
    -- pure insertion after 1-based line h.old_start ("@@ -0,0" = top of file)
    if h.old_start < 0 or h.old_start > line_count then
      return nil, "hunk_out_of_range"
    end
    return h.old_start, h.old_start, true
  end
  local start0 = h.old_start - 1
  local end0 = start0 + h.old_count
  if h.old_start < 1 or end0 > line_count then
    return nil, "hunk_out_of_range"
  end
  return start0, end0, false
end

function M.apply(buf, text)
  local hunks, perr = parse(text)
  if not hunks then
    return nil, perr
  end
  local line_count = api.nvim_buf_line_count(buf)

  -- phase 1: validate every hunk against the untouched buffer
  local plans = {}
  for _, h in ipairs(hunks) do
    local start0, end0, insert_only = slice_range(h, line_count)
    if not start0 then
      return nil, end0
    end
    local new_lines = {}
    local idx = 1
    local actual = {}
    if not insert_only then
      actual = api.nvim_buf_get_lines(buf, start0, end0, false)
    end
    for _, l in ipairs(h.body) do
      if l.tag == "-" or l.tag == " " then
        if actual[idx] ~= l.text then
          return nil, "context_mismatch"
        end
        idx = idx + 1
      end
      if l.tag == "+" or l.tag == " " then
        table.insert(new_lines, l.text)
      end
    end
    table.insert(plans, { start0 = start0, end0 = end0, new_lines = new_lines })
  end

  -- phase 2: apply bottom-up so earlier positions stay valid
  for i = #plans, 1, -1 do
    local p = plans[i]
    api.nvim_buf_set_lines(buf, p.start0, p.end0, false, p.new_lines)
  end

  local last = hunks[#hunks]
  local caret_line = math.max(1, last.new_start + last.new_count - 1)
  caret_line = math.min(caret_line, api.nvim_buf_line_count(buf))
  return { caret = { caret_line, 0 }, content = true }
end

return M
