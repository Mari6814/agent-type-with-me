-- agent_type.ops: validation + application of agent edit operations.
-- Ops mutate the LIVE buffer through the nvim API; the file on disk is never
-- touched. Saving stays a human-only action (:w).

local M = {}

local api = vim.api

local function to_int(v)
  if type(v) == "number" and v % 1 == 0 then
    return v
  end
  return nil
end

local function line_length(buf, lnum)
  local lines = api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)
  return lines[1] and #lines[1] or 0
end

local function split_lines(text)
  return vim.split(text, "\n", { plain = true })
end

local function bad(field)
  return nil, "bad_arg_" .. field
end

-- ok, err = check_pos(buf, lnum, col)
local function check_pos(buf, lnum, col)
  local n = api.nvim_buf_line_count(buf)
  if lnum < 1 or lnum > n then
    return nil, "line_out_of_range"
  end
  if col < 0 or col > line_length(buf, lnum) then
    return nil, "col_out_of_range"
  end
  return true, nil
end

local function insert_at(buf, lnum, col, text)
  local pieces = split_lines(text)
  api.nvim_buf_set_text(buf, lnum - 1, col, lnum - 1, col, pieces)
  if #pieces == 1 then
    return { lnum, col + #text }
  end
  return { lnum + #pieces - 1, #pieces[#pieces] }
end

-- M.apply(buf, caret, op, args, limits)
--   -> { caret = {lnum, col}, content = bool } on success (buffer was changed
--      when content is true; move never changes content)
--   -> nil, error_code on failure (nothing was modified)
--
-- caret is 1-based line, 0-based byte column (nvim API convention).
function M.apply(buf, caret, op, args, limits)
  args = args or {}
  limits = limits or {}

  if op == "move" then
    local lnum, col = to_int(args.line), to_int(args.col)
    if not lnum or not col then
      return bad("line_col")
    end
    local ok, err = check_pos(buf, lnum, col)
    if not ok then
      return nil, err
    end
    return { caret = { lnum, col }, content = false }
  end

  if op == "region" then
    -- announce the section the agent is about to work on:
    -- {line=L, count=N, text="note"} declares lines L..L+N-1; {line=0} clears
    local line = to_int(args.line) or 0
    local note = args.text
    if note ~= nil and (type(note) ~= "string" or #note > 80) then
      return nil, "too_large"
    end
    if line == 0 then
      return { caret = { caret[1], caret[2] }, content = false, region = {}, region_note = note }
    end
    local count = to_int(args.count) or 1
    if count < 1 then
      return nil, "bad_count"
    end
    local n = api.nvim_buf_line_count(buf)
    if line < 1 or line + count - 1 > n then
      return nil, "line_out_of_range"
    end
    return {
      caret = { caret[1], caret[2] },
      content = false,
      region = { line, line + count - 1 },
      region_note = note,
    }
  end

  if op == "scratch" then
    -- show a read-only scratch buffer in the human's nvim:
    -- style "split" = side-by-side, style "bottom" = copen-like bottom popup
    local text = args.text
    if type(text) ~= "string" then
      return bad("text")
    end
    if limits.scratch_bytes and #text > limits.scratch_bytes then
      return nil, "too_large"
    end
    local style = args.style or "bottom"
    if style ~= "split" and style ~= "bottom" then
      return nil, "bad_arg_style"
    end
    return {
      caret = { caret[1], caret[2] },
      content = false,
      scratch = { text = text, style = style },
    }
  end

  if op == "insert" or op == "insert_at" then
    local text = args.text
    if type(text) ~= "string" or #text == 0 then
      return bad("text")
    end
    if limits.insert_bytes and #text > limits.insert_bytes then
      return nil, "too_large"
    end
    local lnum, col = caret[1], caret[2]
    if op == "insert_at" then
      lnum, col = to_int(args.line), to_int(args.col)
      if not lnum or not col then
        return bad("line_col")
      end
    end
    local ok, err = check_pos(buf, lnum, col)
    if not ok then
      return nil, err
    end
    local new_caret = insert_at(buf, lnum, col, text)
    return { caret = new_caret, content = true }
  end

  if op == "backspace" then
    local count = to_int(args.count) or 1
    if count < 1 or (limits.backspace_bytes and count > limits.backspace_bytes) then
      return nil, "bad_count"
    end
    local lnum, col = caret[1], caret[2]
    if col == 0 then
      return nil, "backspace_at_line_start"
    end
    local start = math.max(0, col - count)
    api.nvim_buf_set_text(buf, lnum - 1, start, lnum - 1, col, { "" })
    return { caret = { lnum, start }, content = true }
  end

  if op == "delete_line" then
    local lnum = to_int(args.line) or caret[1]
    local n = api.nvim_buf_line_count(buf)
    if lnum < 1 or lnum > n then
      return nil, "line_out_of_range"
    end
    api.nvim_buf_set_lines(buf, lnum - 1, lnum, false, {})
    local new_lnum = math.min(lnum, api.nvim_buf_line_count(buf))
    return { caret = { new_lnum, 0 }, content = true }
  end

  if op == "replace_line" then
    local text = args.text
    if type(text) ~= "string" then
      return bad("text")
    end
    if limits.insert_bytes and #text > limits.insert_bytes then
      return nil, "too_large"
    end
    local lnum = to_int(args.line) or caret[1]
    local n = api.nvim_buf_line_count(buf)
    if lnum < 1 or lnum > n then
      return nil, "line_out_of_range"
    end
    api.nvim_buf_set_lines(buf, lnum - 1, lnum, false, { text })
    return { caret = { lnum, #text }, content = true }
  end

  if op == "apply_diff" then
    local text = args.text
    if type(text) ~= "string" or #text == 0 then
      return bad("text")
    end
    if limits.diff_lines then
      local n = 1
      for _ in text:gmatch("\n") do
        n = n + 1
      end
      if n > limits.diff_lines then
        return nil, "too_large"
      end
    end
    return require("agent_type.diff").apply(buf, text)
  end

  return nil, "unknown_op"
end

return M
