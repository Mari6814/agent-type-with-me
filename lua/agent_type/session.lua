-- agent_type.session: the human<->agent collaboration state machine.
--
-- Files under the session dir ($ATM_DIR or
-- ${TMPDIR:-/tmp}/type-with-me/<project key>, see util.default_dir):
--   state.json           live state (buffers, revision, nonce, mode, ...)
--   buffers/<nr>.txt     exact snapshot of each shared buffer, unsaved edits too
--   req-%06d.json        agent request written by the CLI  {seq, nonce, op, args, echo}
--   resp-%06d.json       plugin response: ok, or an error the agent must handle
--   notifications.jsonl  feed of human events (debounced edits, requests, ...)
--   requests.json        what the human asked, and whether it is still open
--   events.log           audit log of every applied/rejected write
--   AGENT.md             the briefing the human hands to the agent
--
-- Text is the address. The agent never sends a position:
--   push  {expect, text, buf?, request?}  `expect` must be in the buffer
--         exactly once; it is removed at once and `text` is typed live
--   type  {text, buf?}                    keep typing where the last write ended
--   scratch {text, style}                 answer panel (empty text closes it)
--
-- While a write is being typed its block is bounded by two extmarks. If the
-- human types inside that block, its text no longer equals what the agent
-- typed: the write stops and is undone, and the human's keystrokes stay.
--
-- A request must carry the CURRENT nonce (the CLI reads it for the agent),
-- so a request prepared before a human edit is refused with `stale_nonce`.

local util = require("agent_type.util")
local ops = require("agent_type.ops")
local review = require("agent_type.review")

local api = vim.api
local uv = vim.uv or vim.loop

local M = {}

-- a line addressed to the agent: optional comment punctuation, "agent:", text
local COMMENT_LINE = "^%s*[%p%s]-agent:%s*(.-)%s*$"
local MAXCOL = 2147483647

local S = {
  active = false,
  dir = nil,
  session = nil,
  revision = 0,
  nonce = nil,
  last_seq = 0,
  mode = "review",
  caret = nil, -- {buf, lnum, col}: where the agent types next
  buffers = {}, -- [bufnr] = true for every shared buffer
  ticks = {}, -- [bufnr] = changedtick right after the plugin's own change
  human_marks = {}, -- [bufnr] = extmarks of unprocessed human lines
  requests = {}, -- the human's requests, oldest first
  last_request_buf = nil,
  limits = { push_bytes = 4000, type_bytes = 200, scratch_bytes = 4000 },
  poll_ms = 50,
  notify_debounce_ms = 400,
  notify_hard_cap_ms = 2000,
  keep_responses = 40,
  started_at = nil,
  notify_count = 0,
  pending_notify = nil,
  notify_deadline = nil,
  timer = nil,
  notify_timer = nil,
  augroup = nil,
  ns = nil, -- what is drawn: agent caret, in-flight block
  human_ns = nil,
  anchor_ns = nil, -- positions that must survive redraws
  comment_ns = nil,
  scratch = nil,
  traffic = {},
  debug = nil,
  typing_ms = 25,
  typing_cap_ms = 700,
  drip = nil, -- the write being typed right now
  pending = nil, -- the request parked behind the review prompt
  applying = nil, -- buffer the plugin itself is changing right now
  interrupted = false,
}

local function log_event(kind, detail)
  util.append_line(
    S.dir .. "/events.log",
    string.format("%s\t%s\t%s", util.now(), kind, detail or "")
  )
end

-- The agent's scratch buffer: a named, read-only buffer the agent can show
-- in a split (side by side) or a bottom popup, copen-style.
local function scratch_win()
  if not S.scratch or not S.scratch.buf then
    return nil
  end
  for _, w in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_is_valid(w) and api.nvim_win_get_buf(w) == S.scratch.buf then
      return w
    end
  end
  return nil
end

local function handle_scratch(d)
  if d.text == "" then
    local w = scratch_win()
    if w then
      pcall(api.nvim_win_close, w, true)
    end
    if S.scratch and S.scratch.buf then
      pcall(api.nvim_buf_delete, S.scratch.buf, { force = true })
    end
    S.scratch = nil
    return
  end
  if not S.scratch or not S.scratch.buf or not api.nvim_buf_is_valid(S.scratch.buf) then
    local buf = api.nvim_create_buf(false, true)
    pcall(api.nvim_buf_set_name, buf, "agent_type://scratch")
    S.scratch = { buf = buf, style = d.style }
  end
  local lines = ops.split_lines(d.text)
  pcall(api.nvim_set_option_value, "modifiable", true, { buf = S.scratch.buf })
  api.nvim_buf_set_lines(S.scratch.buf, 0, -1, false, lines)
  pcall(api.nvim_set_option_value, "modifiable", false, { buf = S.scratch.buf })
  if not scratch_win() then
    -- enter=false (positional): the human keeps their cursor and focus
    local config = { split = (d.style == "split") and "right" or "below" }
    local ok, win = pcall(api.nvim_open_win, S.scratch.buf, false, config)
    if ok and win and d.style == "bottom" then
      pcall(api.nvim_win_set_height, win, math.max(3, math.min(12, #lines + 2)))
      pcall(api.nvim_set_option_value, "winfixheight", true, { win = win })
    end
  end
end

local function scratch_state()
  if not S.scratch or not S.scratch.buf or not api.nvim_buf_is_valid(S.scratch.buf) then
    return nil
  end
  local lines = api.nvim_buf_line_count(S.scratch.buf)
  local preview = lines > 0 and (api.nvim_buf_get_lines(S.scratch.buf, 0, 1, false)[1] or "") or ""
  return {
    style = S.scratch.style,
    buf = S.scratch.buf,
    win = scratch_win() ~= nil,
    lines = lines,
    preview = ops.preview(preview),
  }
end

-- Optional debug side panel: only opened when the human asks for it. It shows
-- the protocol traffic in a read-only right-hand split; nothing is written.
local function render_debug()
  if not S.debug or not S.debug.buf or not api.nvim_buf_is_valid(S.debug.buf) then
    return
  end
  pcall(api.nvim_set_option_value, "modifiable", true, { buf = S.debug.buf })
  api.nvim_buf_set_lines(S.debug.buf, 0, -1, false, S.traffic)
  pcall(api.nvim_set_option_value, "modifiable", false, { buf = S.debug.buf })
end

local function log_traffic(line)
  S.traffic[#S.traffic + 1] = string.format("%s  %s", os.date("%H:%M:%S"), line)
  if #S.traffic > 200 then
    table.remove(S.traffic, 1)
  end
  render_debug()
end

local function debug_win()
  if not S.debug or not S.debug.buf then
    return nil
  end
  for _, w in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_is_valid(w) and api.nvim_win_get_buf(w) == S.debug.buf then
      return w
    end
  end
  return nil
end

function M.debug_toggle()
  if not S.active then
    vim.notify("agent_type: no active session", vim.log.levels.WARN)
    return false
  end
  local w = debug_win()
  if w then
    pcall(api.nvim_win_close, w, true)
    vim.notify("agent_type: debug panel hidden")
    return true
  end
  if not S.debug or not S.debug.buf or not api.nvim_buf_is_valid(S.debug.buf) then
    local buf = api.nvim_create_buf(false, true)
    pcall(api.nvim_buf_set_name, buf, "agent_type://debug")
    S.debug = { buf = buf }
  end
  local ok, win = pcall(api.nvim_open_win, S.debug.buf, false, { split = "right" })
  if ok and win then
    pcall(api.nvim_win_set_width, win, 64)
    pcall(api.nvim_set_option_value, "winfixwidth", true, { win = win })
    S.debug.win = win
  end
  render_debug()
  return true
end

local function respond(seq, obj, echo)
  obj.seq = seq
  if echo then
    -- request id: lets the CLI match this response to ITS request and never
    -- confuse it with an older response file for the same seq
    obj.echo = echo
  end
  util.write_json(string.format("%s/resp-%06d.json", S.dir, seq), obj)
  log_traffic(
    string.format(
      "<- #%d %s",
      seq,
      obj.ok and ("ok (revision " .. tostring(obj.revision) .. ")")
        or ("error: " .. tostring(obj.error))
    )
  )
end

local function prune_responses()
  local names = util.list_dir(S.dir, "resp-")
  if names and #names > S.keep_responses then
    for i = 1, #names - S.keep_responses do
      util.unlink(S.dir .. "/" .. names[i])
    end
  end
end

-- ------------------------------------------------------------ shared buffers

local function shared_buffers()
  local list = {}
  for buf in pairs(S.buffers) do
    list[#list + 1] = buf
  end
  table.sort(list)
  return list
end

-- normal file buffers only: no help, terminal, quickfix or scratch buffers
local function is_shareable(buf)
  if not api.nvim_buf_is_valid(buf) then
    return false
  end
  if api.nvim_get_option_value("buftype", { buf = buf }) ~= "" then
    return false
  end
  return api.nvim_get_option_value("buflisted", { buf = buf })
end

local function buffer_obj(buf)
  local name = api.nvim_buf_get_name(buf)
  return {
    nr = buf,
    name = name,
    bufname = vim.fn.fnamemodify(name, ":t"),
    modified = api.nvim_get_option_value("modified", { buf = buf }),
    lines = api.nvim_buf_line_count(buf),
  }
end

local function lines_of(buf)
  return api.nvim_buf_get_lines(buf, 0, -1, false)
end

-- The snapshot is exactly the buffer text: what the agent reads is what it
-- quotes back in an `expect`.
local function write_snapshot(buf)
  util.write_file(S.dir .. "/buffers/" .. buf .. ".txt", table.concat(lines_of(buf), "\n"))
end

local function line_text(buf, lnum)
  return (api.nvim_buf_get_lines(buf, math.max(0, lnum - 1), lnum, false)[1] or "")
end

local function state_obj()
  local buffers = {}
  for _, buf in ipairs(shared_buffers()) do
    buffers[#buffers + 1] = buffer_obj(buf)
  end
  local open = 0
  for _, r in ipairs(S.requests) do
    if r.open then
      open = open + 1
    end
  end
  local caret = nil
  if S.caret then
    caret = { buf = S.caret.buf, lnum = S.caret.lnum, col = S.caret.col }
  end
  return {
    active = true,
    session = S.session,
    mode = S.mode,
    revision = S.revision,
    nonce = S.nonce,
    last_seq = S.last_seq,
    buffers = buffers,
    caret = caret,
    interrupted = S.interrupted,
    scratch = scratch_state(),
    limits = S.limits,
    typing_ms = S.typing_ms,
    typing_cap_ms = S.typing_cap_ms,
    notify_count = S.notify_count,
    requests_open = open,
    started_at = S.started_at,
    updated_at = util.now(),
  }
end

local function write_state()
  util.write_json(S.dir .. "/state.json", state_obj())
end

local function rotate_nonce()
  S.nonce = util.nonce()
end

-- ------------------------------------------------------- human notifications

local function log_notification(kind, obj)
  S.notify_count = S.notify_count + 1
  obj = obj or {}
  obj.n = S.notify_count
  obj.kind = kind
  obj.at = util.now()
  obj.revision = S.revision
  obj.nonce = S.nonce
  util.append_line(S.dir .. "/notifications.jsonl", vim.json.encode(obj))
end

local detect_comments -- forward declaration (needs request helpers below)

-- One notification per typing burst, after the quiet window.
local function flush_notify()
  local p = S.pending_notify
  if not p then
    return
  end
  S.pending_notify = nil
  S.notify_deadline = nil
  -- an `agent:` line counts once it is fully typed, not on every keystroke
  detect_comments(p.buffer.nr, p.firstline - 1, p.lastline)
  log_notification(
    "human_edit",
    { buffer = p.buffer, firstline = p.firstline, lastline = p.lastline }
  )
end

-- Typing bursts are announced once, after a short quiet window.
local function schedule_notify(buf, firstline, lastline)
  local p = S.pending_notify
  if p and p.buffer.nr == buf then
    p.firstline = math.min(p.firstline, firstline + 1)
    p.lastline = math.max(p.lastline, lastline)
  elseif not p then
    p = { buffer = buffer_obj(buf), firstline = firstline + 1, lastline = lastline }
  end
  S.pending_notify = p
  if not S.notify_deadline then
    S.notify_deadline = uv.now() + S.notify_hard_cap_ms
  end
  if uv.now() >= S.notify_deadline - S.notify_debounce_ms then
    flush_notify()
    return
  end
  if S.notify_timer then
    S.notify_timer:stop()
  else
    S.notify_timer = uv.new_timer()
  end
  S.notify_timer:start(S.notify_debounce_ms, 0, vim.schedule_wrap(flush_notify))
end

-- ------------------------------------------------------------ request anchors

-- 0-based {row, col} of an extmark, or nil when it is gone. (The Lua API
-- returns the position as one table, like nvim_win_get_cursor.)
local function extmark_pos(buf, ns, id)
  local ok, pos = pcall(api.nvim_buf_get_extmark_by_id, buf, ns, id, {})
  if not ok or type(pos) ~= "table" or type(pos[1]) ~= "number" then
    return nil
  end
  return { pos[1], pos[2] }
end

local function mark_pos(buf, id)
  return extmark_pos(buf, S.anchor_ns, id)
end

local function add_anchor(req, buf, sp, ep)
  local left = api.nvim_buf_set_extmark(buf, S.anchor_ns, sp[1], sp[2], { right_gravity = false })
  local right = api.nvim_buf_set_extmark(buf, S.anchor_ns, ep[1], ep[2], {})
  req.anchors[#req.anchors + 1] = { left = left, right = right }
end

-- [from, to) byte offsets of every surviving anchor of a request.
local function anchor_offsets(req, lines)
  local out = {}
  for _, a in ipairs(req.anchors) do
    local lp, rp = mark_pos(req.buffer.nr, a.left), mark_pos(req.buffer.nr, a.right)
    if lp and rp then
      out[#out + 1] = {
        ops.pos_to_offset(lines, lp[1], lp[2]),
        ops.pos_to_offset(lines, rp[1], rp[2]),
      }
    end
  end
  return out
end

local function find_request(id)
  for _, r in ipairs(S.requests) do
    if r.id == id then
      return r
    end
  end
  return nil
end

-- The human's last visual selection in buf: {sline, scol, eline, ecol, linewise}
-- (1-based lines, 0-based byte cols) or nil when nothing was ever marked.
local function last_selection(buf)
  local s = api.nvim_buf_get_mark(buf, "<")
  local e = api.nvim_buf_get_mark(buf, ">")
  if type(s) ~= "table" or type(e) ~= "table" then
    return nil
  end
  if not s[1] or not e[1] or s[1] < 1 or e[1] < 1 then
    return nil
  end
  local n = api.nvim_buf_line_count(buf)
  local s_line, e_line = math.min(s[1], n), math.min(e[1], n)
  local s_len = #line_text(buf, s_line)
  local e_len = #line_text(buf, e_line)
  local linewise = e[2] >= MAXCOL
  return {
    s_line,
    math.min(s[2], s_len),
    e_line,
    linewise and e_len or math.min(e[2], e_len),
    linewise,
  }
end

local function selection_text(buf, sel)
  local lines = api.nvim_buf_get_lines(buf, sel[1] - 1, sel[3], false)
  local out
  if #lines == 1 then
    out = lines[1]:sub(sel[2] + 1, sel[4])
  else
    out = lines[1]:sub(sel[2] + 1)
    for i = 2, #lines - 1 do
      out = out .. "\n" .. lines[i]
    end
    out = out .. "\n" .. lines[#lines]:sub(1, sel[4])
  end
  if sel[5] and sel[3] < api.nvim_buf_line_count(buf) then
    out = out .. "\n" -- a linewise mark includes the line break
  end
  return out
end

local function human_cursor(buf)
  for _, w in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_is_valid(w) and api.nvim_win_get_buf(w) == buf then
      local c = api.nvim_win_get_cursor(w)
      return { c[1], c[2] }
    end
  end
  return nil
end

local function request_obj(req)
  local o = {
    id = req.id,
    kind = "human_request",
    source = req.source,
    prompt = req.prompt,
    buffer = req.buffer,
    comment = req.comment,
    region = req.region,
    cursor = req.cursor,
    open = req.open,
    at = req.at,
  }
  if req.closed_at then
    o.closed_at = req.closed_at
  end
  return o
end

local function write_requests()
  local list = {}
  for _, r in ipairs(S.requests) do
    local o = request_obj(r)
    o.kind = nil
    list[#list + 1] = o
  end
  util.write_json(S.dir .. "/requests.json", list)
end

-- A request is how the human talks to the agent: an `agent:` line typed into
-- a buffer, or :AgentTypeAsk. It carries the marked text (region) or, when
-- nothing is marked, the line the cursor was on.
local function new_request(buf, source, prompt, comment)
  local sel = last_selection(buf)
  local cur = human_cursor(buf) or { comment and comment.line or 1, 0 }
  local req = {
    id = 0,
    source = source,
    prompt = prompt,
    buffer = buffer_obj(buf),
    comment = comment,
    region = nil,
    cursor = { line = cur[1], col = cur[2], text = line_text(buf, cur[1]) },
    anchors = {},
    open = true,
    at = util.now(),
  }
  if sel then
    req.region = {
      line1 = sel[1],
      col1 = sel[2],
      line2 = sel[3],
      col2 = sel[4],
      text = selection_text(buf, sel),
    }
    local n = api.nvim_buf_line_count(buf)
    local ep = (sel[5] and sel[3] < n) and { sel[3], 0 } or { sel[3] - 1, sel[4] }
    add_anchor(req, buf, { sel[1] - 1, sel[2] }, ep)
  end
  if comment then
    add_anchor(req, buf, { comment.line - 1, 0 }, { comment.line - 1, #comment.text })
  end
  S.requests[#S.requests + 1] = req
  if #S.requests > 200 then
    table.remove(S.requests, 1)
  end
  S.last_request_buf = buf
  return req
end

local function announce_request(req)
  local note = request_obj(req)
  note.id = nil
  log_notification("human_request", note)
  req.id = note.n
  write_requests()
  log_event("human_request", string.format("buf=%d %s: %s", req.buffer.nr, req.source, req.prompt))
  log_traffic(
    string.format(
      "you  asked (buffer %d, %s): %s",
      req.buffer.nr,
      req.region and "marked text" or "cursor line",
      req.prompt
    )
  )
end

-- A newly typed line that starts with optional comment characters followed
-- by "agent:" is a message to the agent.
local function parse_agent_comment(line)
  local prompt = line:match(COMMENT_LINE)
  if not prompt then
    return nil
  end
  return (prompt:gsub("%s*%-%->%s*$", ""))
end

local function seen_comment(buf, row)
  local marks = api.nvim_buf_get_extmarks(
    buf,
    S.comment_ns,
    { row, 0 },
    { row + 1, 0 },
    { limit = 1 }
  )
  return #marks > 0 and marks[1][2] == row
end

-- Newly typed lines (0-based rows [first, last)) that start with optional
-- comment characters followed by "agent:" are messages to the agent.
detect_comments = function(buf, first, last)
  local lines = api.nvim_buf_get_lines(buf, first, last, false)
  for i, line in ipairs(lines) do
    local row = first + i - 1
    local prompt = parse_agent_comment(line)
    if prompt and not seen_comment(buf, row) then
      api.nvim_buf_set_extmark(buf, S.comment_ns, row, 0, { right_gravity = false })
      announce_request(new_request(buf, "comment", prompt, { line = row + 1, text = line }))
    end
  end
end

-- ------------------------------------------------------- human change marks

-- Mark the human's fresh changes so they can SEE which of their edits the
-- agent has not processed yet; cleared by the agent's next completed write.
local function clear_human_marks(buf)
  for _, id in ipairs(S.human_marks[buf] or {}) do
    pcall(api.nvim_buf_del_extmark, buf, S.human_ns, id)
  end
  S.human_marks[buf] = {}
end

local function mark_human_lines(buf, a, b)
  local n = api.nvim_buf_line_count(buf)
  a = math.max(0, math.min(a, n - 1))
  b = math.max(a, math.min(b, n - 1))
  local keep = {}
  for _, id in ipairs(S.human_marks[buf] or {}) do
    local pos = extmark_pos(buf, S.human_ns, id)
    if not pos or pos[1] < a or pos[1] > b then
      keep[#keep + 1] = id
    else
      pcall(api.nvim_buf_del_extmark, buf, S.human_ns, id)
    end
  end
  S.human_marks[buf] = keep
  for row = a, b do
    local id = api.nvim_buf_set_extmark(buf, S.human_ns, row, 0, {
      end_row = row,
      end_col = 0,
      line_hl_group = "AgentTypePendingHuman",
      sign_text = "•",
      sign_hl_group = "AgentTypeSignPending",
      priority = 100,
    })
    if id then
      S.human_marks[buf][#S.human_marks[buf] + 1] = id
    end
  end
end

-- ----------------------------------------------------------------- drawing

local function redraw()
  for buf in pairs(S.buffers) do
    pcall(api.nvim_buf_clear_namespace, buf, S.ns, 0, -1)
  end
  if not S.active then
    return
  end
  local d = S.drip
  if d then
    local lp, rp = mark_pos(d.buf, d.left), mark_pos(d.buf, d.right)
    if lp and rp then
      pcall(api.nvim_buf_set_extmark, d.buf, S.ns, lp[1], lp[2], {
        end_row = rp[1],
        end_col = rp[2],
        line_hl_group = "AgentTypeRegion",
        sign_text = "»",
        sign_hl_group = "AgentTypeSignBlock",
        virt_text = {
          { string.format("  @agent typing %d-%d", lp[1] + 1, rp[1] + 1), "Comment" },
        },
        virt_text_pos = "right_align",
        priority = 150,
      })
    end
  end
  if S.caret and S.buffers[S.caret.buf] then
    local buf = S.caret.buf
    local n = api.nvim_buf_line_count(buf)
    local lnum = math.max(1, math.min(S.caret.lnum, n))
    local line = line_text(buf, lnum)
    local col = math.max(0, math.min(S.caret.col, #line))
    local label = "  @agent"
    local label_group = "Comment"
    local cell_group = "AgentTypeCaret"
    local sign_group = "AgentTypeSignAgent"
    if S.interrupted then
      label = "  @agent (interrupted)"
      label_group = "AgentTypeInterrupted"
      cell_group = "AgentTypeCaretInterrupted"
      sign_group = "AgentTypeSignInterrupted"
    end
    pcall(api.nvim_buf_set_extmark, buf, S.ns, lnum - 1, col, {
      hl_group = cell_group,
      end_col = math.min(col + 1, #line),
      sign_text = "A",
      sign_hl_group = sign_group,
      virt_text = { { label, label_group } },
      virt_text_pos = "right_align",
      priority = 200,
    })
  end
end

-- ------------------------------------------------------------ agent writes

-- Which buffer a write goes to: the one named by the agent, else the buffer
-- of the human's latest request, else the only shared buffer.
local function resolve_buffer(arg)
  if arg ~= nil then
    if type(arg) ~= "number" or not S.buffers[arg] then
      return nil, "no_such_buffer", "pass the number shown by atm buffers"
    end
    return arg
  end
  if S.last_request_buf and S.buffers[S.last_request_buf] then
    return S.last_request_buf
  end
  local shared = shared_buffers()
  if #shared == 1 then
    return shared[1]
  end
  if S.caret and S.buffers[S.caret.buf] then
    return S.caret.buf
  end
  return nil, "buffer_required", "several buffers are shared: pass --buffer <nr> (see atm buffers)"
end

local function stop_timer(d)
  if d.timer then
    d.timer:stop()
    d.timer:close()
    d.timer = nil
  end
end

-- Insert `piece` at the end of the agent's block (just before its right
-- anchor) and move the agent caret behind it.
local function insert_piece(d, piece)
  local p = mark_pos(d.buf, d.right)
  if not p then
    return "block_lost"
  end
  local lines = ops.split_lines(piece)
  if d.fresh then
    -- every piece of one write joins the undo block the previous piece
    -- started, so nvim's own `u` takes back the whole write
    pcall(api.nvim_buf_call, d.buf, function()
      vim.cmd("undojoin")
    end)
  end
  S.applying = d.buf
  local ok, err = pcall(api.nvim_buf_set_text, d.buf, p[1], p[2], p[1], p[2], lines)
  S.applying = nil
  if not ok then
    return tostring(err)
  end
  d.fresh = true
  S.ticks[d.buf] = api.nvim_buf_get_changedtick(d.buf)
  if #lines == 1 then
    S.caret = { buf = d.buf, lnum = p[1] + 1, col = p[2] + #piece }
  else
    S.caret = { buf = d.buf, lnum = p[1] + #lines, col = #lines[#lines] }
  end
  return nil
end

local function block_text(d)
  local lp, rp = mark_pos(d.buf, d.left), mark_pos(d.buf, d.right)
  if not lp or not rp then
    return nil
  end
  return ops.range_text(lines_of(d.buf), lp, rp)
end

-- Put the buffer back as if the write had never happened, keeping whatever
-- the human typed inside the block meanwhile.
local function undo_write(d)
  local lp, rp = mark_pos(d.buf, d.left), mark_pos(d.buf, d.right)
  if not lp or not rp then
    return false
  end
  local keep = util.human_insertions(d.typed, ops.range_text(lines_of(d.buf), lp, rp))
  S.applying = d.buf
  local ok = pcall(
    api.nvim_buf_set_text,
    d.buf,
    lp[1],
    lp[2],
    rp[1],
    rp[2],
    ops.split_lines(d.expect .. keep)
  )
  S.applying = nil
  if not ok then
    return false
  end
  S.ticks[d.buf] = api.nvim_buf_get_changedtick(d.buf)
  S.caret = { buf = d.buf, lnum = lp[1] + 1, col = lp[2] + #d.expect }
  return true
end

local function finish_write(d)
  S.drip = nil
  stop_timer(d)
  S.revision = S.revision + 1
  rotate_nonce()
  if S.interrupted then
    S.interrupted = false
    log_event("resume", "rev=" .. S.revision)
  end
  clear_human_marks(d.buf)
  local closed = false
  for _, id in ipairs(d.closes) do
    local r = find_request(id)
    if r and r.open then
      r.open = false
      r.closed_at = util.now()
      closed = true
    end
  end
  if closed then
    write_requests()
  end
  write_snapshot(d.buf)
  write_state()
  redraw()
  log_event(d.op, string.format("seq=%d rev=%d buf=%d", d.seq, S.revision, d.buf))
  local caret = nil
  if S.caret then
    caret = { buf = S.caret.buf, lnum = S.caret.lnum, col = S.caret.col }
  end
  respond(d.seq, {
    ok = true,
    revision = S.revision,
    nonce = S.nonce,
    buffer = buffer_obj(d.buf),
    caret = caret,
    requests_open = state_obj().requests_open,
  }, d.echo)
end

-- Stop an in-flight write with a failed call; `undo` puts the buffer back.
local function stop_write(d, code, detail, undo)
  if S.drip ~= d then
    return
  end
  S.drip = nil
  stop_timer(d)
  local reverted = false
  if undo then
    reverted = undo_write(d)
  end
  local suffix = reverted and " (undone)" or ""
  log_event("reject", string.format("seq=%d op=%s err=%s%s", d.seq, d.op, code, suffix))
  respond(
    d.seq,
    { ok = false, error = code, detail = detail, reverted = reverted, revision = S.revision },
    d.echo
  )
  log_traffic(
    string.format("<- #%d error: %s%s", d.seq, code, reverted and " (write undone)" or "")
  )
  write_snapshot(d.buf)
  write_state()
  redraw()
end

local drip_tick -- forward declaration: the timer reschedules it

-- One paced piece of the write lands; the last piece finishes it.
local function drip_step(d)
  local piece = d.text:sub(d.pos, d.pos + d.chunk - 1)
  local err = insert_piece(d, piece)
  if err then
    stop_write(d, "internal_error", err, true)
    return
  end
  d.typed = d.typed .. piece
  d.pos = d.pos + d.chunk
  write_snapshot(d.buf)
  write_state()
  redraw()
  if d.pos > #d.text then
    finish_write(d)
    return
  end
  d.timer:start(d.interval, 0, vim.schedule_wrap(drip_tick))
end

-- Runs from a timer: a Lua error must still end in a rejected call, never in
-- a write that blocks every later request.
drip_tick = function()
  local d = S.drip
  if not d or d.stopping then
    return
  end
  local ok, err = pcall(drip_step, d)
  if not ok then
    stop_write(d, "internal_error", tostring(err), true)
  end
end

-- Type `d.text` into the block bounded by d.left/d.right. Empty text (a pure
-- deletion) completes at once; everything else is paced so the human sees
-- the agent type: g:agent_type_typing_ms per character, one write never
-- longer than g:agent_type_typing_cap_ms.
local function start_write(d)
  d.closes = d.closes or {}
  d.typed = ""
  d.pos = 1
  if S.typing_ms <= 0 or #d.text <= 1 then
    if #d.text > 0 then
      local err = insert_piece(d, d.text)
      if err then
        stop_write(d, "internal_error", err, true)
        return
      end
      d.typed = d.text
    end
    finish_write(d)
    return
  end
  local duration = math.min(#d.text * S.typing_ms, S.typing_cap_ms)
  local steps = math.min(#d.text, math.max(1, math.floor(duration / S.typing_ms)))
  d.chunk = math.ceil(#d.text / steps)
  d.interval = duration / steps
  d.timer = uv.new_timer()
  S.drip = d
  redraw()
  drip_tick()
end

local STALE_TEXT = "the expected text is not in the buffer (edited since you read it?); "
  .. "run atm cat and quote the current text"

-- push: the expected text must be in the buffer exactly once (or once inside
-- the request the agent answers); it is removed at once, then the new text
-- is typed in its place.
local function begin_push(seq, echo, args)
  local buf, err, detail = resolve_buffer(args.buf)
  if not buf then
    return nil, err, detail
  end
  if type(args.expect) ~= "string" or args.expect == "" then
    return nil, "bad_arg_expect", "quote the text to replace with --expect"
  end
  if type(args.text) ~= "string" then
    return nil, "bad_arg_text", "pass the new text with --text (may be empty to delete)"
  end
  if #args.expect > S.limits.push_bytes or #args.text > S.limits.push_bytes then
    return nil, "too_large", "at most " .. S.limits.push_bytes .. " bytes per push"
  end
  local req = nil
  if args.request ~= nil then
    req = find_request(args.request)
    if not req or req.buffer.nr ~= buf then
      return nil, "no_such_request", "not a request for this buffer"
    end
  end
  local lines = lines_of(buf)
  local text = table.concat(lines, "\n")
  local ranges = { { 0, #text } }
  if req then
    ranges = anchor_offsets(req, lines)
    if #ranges == 0 then
      return nil, "stale_text", "the text of that request is gone; re-read the buffer"
    end
  end
  local hits = {}
  for _, r in ipairs(ranges) do
    for _, off in ipairs(ops.find_all(text, args.expect, r[1], r[2])) do
      hits[#hits + 1] = off
    end
  end
  if #hits == 0 then
    return nil, "stale_text", STALE_TEXT
  end
  if #hits > 1 then
    return nil,
      "ambiguous_text",
      "the expected text appears " .. #hits .. " times; quote more or pass --request"
  end
  local from = hits[1]
  local to = from + #args.expect
  -- open requests whose text this write replaces are answered by it
  local closes = {}
  for _, r in ipairs(S.requests) do
    if r.open and r.buffer.nr == buf then
      for _, a in ipairs(anchor_offsets(r, lines)) do
        if a[1] < to and a[2] > from then
          closes[#closes + 1] = r.id
        end
      end
    end
  end
  local sp, ep = ops.offset_to_pos(lines, from), ops.offset_to_pos(lines, to)
  S.applying = buf
  local ok, werr = pcall(api.nvim_buf_set_text, buf, sp[1], sp[2], ep[1], ep[2], { "" })
  S.applying = nil
  if not ok then
    return nil, "internal_error", tostring(werr)
  end
  S.ticks[buf] = api.nvim_buf_get_changedtick(buf)
  local left = api.nvim_buf_set_extmark(buf, S.anchor_ns, sp[1], sp[2], { right_gravity = false })
  local right = api.nvim_buf_set_extmark(buf, S.anchor_ns, sp[1], sp[2], {})
  S.caret = { buf = buf, lnum = sp[1] + 1, col = sp[2] }
  start_write({
    seq = seq,
    echo = echo,
    op = "push",
    buf = buf,
    text = args.text,
    expect = args.expect,
    left = left,
    right = right,
    closes = closes,
    fresh = true, -- the removal above opened this write's undo block
  })
  return true
end

-- type: keep typing word-sized pieces where the last write ended.
local function begin_type(seq, echo, args)
  if type(args.text) ~= "string" or args.text == "" then
    return nil, "bad_arg_text", "pass the words to type"
  end
  if #args.text > S.limits.type_bytes then
    return nil,
      "too_large",
      "at most " .. S.limits.type_bytes .. " bytes per type; use push for more"
  end
  local buf, err, detail = resolve_buffer(args.buf)
  if not buf then
    return nil, err, detail
  end
  if not (S.caret and S.caret.buf == buf) then
    return nil, "no_position", "nothing was written in this buffer yet: use push first"
  end
  local n = api.nvim_buf_line_count(buf)
  local lnum = math.max(1, math.min(S.caret.lnum, n))
  local col = math.max(0, math.min(S.caret.col, #line_text(buf, lnum)))
  local left = api.nvim_buf_set_extmark(buf, S.anchor_ns, lnum - 1, col, { right_gravity = false })
  local right = api.nvim_buf_set_extmark(buf, S.anchor_ns, lnum - 1, col, {})
  start_write({
    seq = seq,
    echo = echo,
    op = "type",
    buf = buf,
    text = args.text,
    expect = "",
    left = left,
    right = right,
    closes = {},
  })
  return true
end

local function apply_scratch(seq, echo, args)
  local text = args.text
  if type(text) ~= "string" then
    return nil, "bad_arg_text", "pass the panel text with --text (empty closes it)"
  end
  if #text > S.limits.scratch_bytes then
    return nil, "too_large", "at most " .. S.limits.scratch_bytes .. " bytes"
  end
  local style = args.style or "bottom"
  if style ~= "split" and style ~= "bottom" then
    return nil, "bad_arg_style", "style is bottom or split"
  end
  handle_scratch({ text = text, style = style })
  write_state()
  respond(
    seq,
    { ok = true, revision = S.revision, nonce = S.nonce, scratch = scratch_state() },
    echo
  )
  return true
end

-- -> true when the request was answered, else nil, error_code, detail
local function apply_request(seq, echo, op, args)
  if op == "push" then
    return begin_push(seq, echo, args)
  end
  if op == "type" then
    return begin_type(seq, echo, args)
  end
  if op == "scratch" then
    return apply_scratch(seq, echo, args)
  end
  return nil, "unknown_op", "ops are push, type and scratch"
end

local function describe(op, args)
  local buf = args.buf and ("[buffer " .. tostring(args.buf) .. "] ") or ""
  if op == "push" then
    return string.format(
      "%s%s  ->  %s",
      buf,
      ops.preview(args.expect, 80),
      ops.preview(args.text, 80)
    )
  end
  if op == "scratch" then
    return buf
      .. "scratch ("
      .. tostring(args.style or "bottom")
      .. "): "
      .. ops.preview(args.text, 80)
  end
  return buf .. ops.preview(args.text, 80)
end

local function finish_review(decision)
  local pending = S.pending
  S.pending = nil
  if not pending then
    return
  end
  local echo = pending.echo
  log_notification("review", { seq = pending.seq, op = pending.op, decision = decision })
  if decision == "stop" then
    log_event("reject", string.format("seq=%d op=%s err=session_stopped", pending.seq, pending.op))
    respond(pending.seq, { ok = false, error = "session_stopped", revision = S.revision }, echo)
    M.stop("user_stop")
    return
  end
  if decision == "accept_all" then
    S.mode = "auto"
    log_event("mode", "auto (accept_all)")
    write_state()
  end
  if decision == "accept" or decision == "accept_all" then
    local ok, applied, err, detail =
      pcall(apply_request, pending.seq, echo, pending.op, pending.args)
    if not ok or not applied then
      local code = ok and err or "internal_error"
      local why = ok and detail or tostring(applied):sub(1, 120)
      log_event("reject", string.format("seq=%d op=%s err=%s", pending.seq, pending.op, code))
      respond(pending.seq, { ok = false, error = code, detail = why, revision = S.revision }, echo)
    end
  else
    log_event("reject", string.format("seq=%d op=%s err=rejected_by_user", pending.seq, pending.op))
    respond(pending.seq, { ok = false, error = "rejected_by_user", revision = S.revision }, echo)
    write_state()
  end
end

local function process(seq, req)
  local echo = type(req) == "table" and req.echo or nil
  if type(req) ~= "table" or type(req.op) ~= "string" then
    respond(seq, { ok = false, error = "bad_request" }, echo)
    return true
  end
  local function reject(err, detail)
    log_event("reject", string.format("seq=%d op=%s err=%s", seq, req.op, err))
    respond(seq, { ok = false, error = err, detail = detail, revision = S.revision }, echo)
    write_state()
  end
  local args = type(req.args) == "table" and req.args or {}
  log_traffic(string.format("-> #%d %s  %s", seq, req.op, describe(req.op, args)))
  if req.nonce ~= S.nonce then
    reject("stale_nonce", "the buffer changed since this request was prepared; re-read state")
    return true
  end
  S.last_seq = seq
  if req.op ~= "push" and req.op ~= "type" and req.op ~= "scratch" then
    reject("unknown_op", "ops are push, type and scratch")
    return true
  end

  if S.mode == "review" then
    S.pending = { seq = seq, op = req.op, args = args, echo = echo }
    local shown = review.open({
      seq = seq,
      op = req.op,
      where = args.buf and ("buffer " .. tostring(args.buf)) or "buffer of the latest request",
      preview = describe(req.op, args),
    }, finish_review)
    if not shown then
      respond(seq, { ok = false, error = "review_unavailable", revision = S.revision }, echo)
      S.pending = nil
      return true
    end
    log_event("review_pending", "seq=" .. seq)
    return false
  end

  -- defensive: a plugin bug must surface as a failed tool call, never a hang
  local ok, applied, err, detail = pcall(apply_request, seq, echo, req.op, args)
  if not ok then
    if S.drip and S.drip.seq == seq then
      -- the write had started: drop it so the next request is not blocked
      stop_timer(S.drip)
      S.drip = nil
    end
    reject("internal_error", tostring(applied):sub(1, 120))
  elseif not applied then
    reject(err, detail)
  end
  return true
end

function M._poll()
  if not S.active or S.pending or S.drip then
    return
  end
  local names = util.list_dir(S.dir, "req-")
  if not names then
    return
  end
  for _, name in ipairs(names) do
    local seq = tonumber(name:match("^req%-(%d+)%.json$"))
    if seq then
      local path = S.dir .. "/" .. name
      local req = util.read_json(path)
      util.unlink(path)
      if seq <= S.last_seq then
        local echo = type(req) == "table" and req.echo or nil
        respond(seq, { ok = false, error = "stale_seq", revision = S.revision }, echo)
      elseif not req then
        respond(seq, { ok = false, error = "bad_request" })
      elseif not process(seq, req) then
        break
      end
    end
  end
  prune_responses()
end

-- Every change that is not the plugin's own is a human change (typing, paste,
-- undo, edits from elsewhere: on_lines fires for undo too, unlike TextChanged).
local function on_lines(buf, _, tick, firstline, lastline, new_lastline)
  if not S.active or not S.buffers[buf] then
    return
  end
  if S.applying == buf or S.ticks[buf] == tick then
    return
  end
  S.ticks[buf] = tick
  S.revision = S.revision + 1
  rotate_nonce()
  local d = S.drip
  if d and d.buf == buf and block_text(d) ~= d.typed then
    -- the human typed inside the text the agent is writing: stop and undo
    -- (the undo needs the edit to settle first, so it runs on the next tick)
    if not S.interrupted then
      S.interrupted = true
      log_event("interrupt", "rev=" .. S.revision)
    end
    d.stopping = true
    vim.schedule(function()
      stop_write(
        d,
        "interrupted_by_human",
        "you typed inside the text the agent was writing; the write was undone",
        true
      )
    end)
  end
  local last_touched = math.max(lastline, new_lastline) - 1
  mark_human_lines(buf, firstline, last_touched)
  write_snapshot(buf)
  write_state()
  redraw()
  log_event(
    "human_edit",
    string.format("buf=%d rev=%d lines %d-%d", buf, S.revision, firstline + 1, last_touched + 1)
  )
  log_traffic(
    string.format("you  edited buffer %d, lines %d-%d", buf, firstline + 1, last_touched + 1)
  )
  schedule_notify(buf, firstline, math.max(lastline, new_lastline))
end

local function share_buffer(buf)
  if S.buffers[buf] or not is_shareable(buf) then
    return
  end
  S.buffers[buf] = true
  S.human_marks[buf] = {}
  S.ticks[buf] = api.nvim_buf_get_changedtick(buf)
  api.nvim_buf_attach(buf, false, {
    on_lines = function(_, b, tick, firstline, lastline, new_lastline)
      on_lines(b, nil, tick, firstline, lastline, new_lastline)
    end,
  })
  write_snapshot(buf)
  write_state()
end

local function unshare_buffer(buf)
  if not S.buffers[buf] then
    return
  end
  S.buffers[buf] = nil
  S.human_marks[buf] = nil
  S.ticks[buf] = nil
  if api.nvim_buf_is_valid(buf) then
    for _, ns in ipairs({ S.ns, S.human_ns, S.anchor_ns, S.comment_ns }) do
      pcall(api.nvim_buf_clear_namespace, buf, ns, 0, -1)
    end
  end
  util.unlink(S.dir .. "/buffers/" .. buf .. ".txt")
  if S.caret and S.caret.buf == buf then
    S.caret = nil
  end
  if S.last_request_buf == buf then
    S.last_request_buf = nil
  end
  if S.drip and S.drip.buf == buf then
    stop_write(S.drip, "buffer_closed", "the buffer was closed", false)
  end
  write_state()
end

local function read_config()
  S.limits.push_bytes = vim.g.agent_type_max_push or S.limits.push_bytes
  S.limits.type_bytes = vim.g.agent_type_max_type or S.limits.type_bytes
  S.limits.scratch_bytes = vim.g.agent_type_max_scratch or S.limits.scratch_bytes
  S.poll_ms = vim.g.agent_type_poll_ms or S.poll_ms
  S.notify_debounce_ms = vim.g.agent_type_notify_debounce_ms or S.notify_debounce_ms
  S.keep_responses = vim.g.agent_type_keep_responses or S.keep_responses
  S.typing_ms = vim.g.agent_type_typing_ms or S.typing_ms
  S.typing_cap_ms = vim.g.agent_type_typing_cap_ms or S.typing_cap_ms
end

-- How the agent calls the CLI: `atm` when it is on PATH (lazy clones put
-- bin/ there via the shell profile), else the copy inside this plugin.
-- docker mode: nvim sees the repo in the container, the agent runs on the host.
local function tool_path()
  local host = os.getenv("ATM_HOST_REPO")
  if host and host ~= "" then
    return host .. "/bin/atm"
  end
  if vim.fn.executable("atm") == 1 then
    return "atm"
  end
  return util.plugin_root() .. "/bin/atm"
end

local function write_agent_brief()
  local tool = tool_path()
  local session_dir = os.getenv("ATM_HOST_STATE") or S.dir
  local mode_line = S.mode == "review" and "review (the human confirms every write)"
    or "auto (writes apply directly)"
  local lines = {
    "# agent-type-with-me — live session",
    "",
    "The human is editing in nvim RIGHT NOW. You can read every open buffer",
    "and type into them with the tool below. Files on disk are NOT written;",
    "only the live buffers change (saving stays the human's job).",
    "",
    "- mode:       " .. mode_line,
    "- session:    " .. session_dir,
    "- tool:       " .. tool,
    "",
    "The human talks to you by typing a line that starts with `agent:` in any",
    "buffer, or with :AgentTypeAsk. Either carries the text they marked, or the",
    "line their cursor was on when nothing is marked. Work autonomously: read",
    "the request, read the buffer, then change the buffer.",
    "",
    "  " .. tool .. " wait                                # block until they edit or ask",
    "  " .. tool .. " requests                            # what they asked (open first)",
    "  " .. tool .. " buffers                             # the shared buffers",
    "  " .. tool .. " cat [BUFFER]                        # live text, unsaved edits included",
    "  " .. tool .. ' push --expect "<current text>" --text "<new text>"',
    "  " .. tool .. ' type "more words "                  # keep typing where a push ended',
    "  " .. tool .. ' scratch --text "answer"            # answer panel; --text "" closes',
    "",
    "push replaces text: `--expect` must appear exactly once in the buffer, or",
    "once inside the request you pass with --request ID. The old text goes at",
    "once, the new text is typed live. With several buffers open, add",
    "--buffer <nr> (the number shown by `buffers`).",
    "",
    "Rules:",
    "- If a call fails, read its message: stale_text means the human edited",
    "  that text first; run cat and quote what is there now. interrupted_by_human",
    "  means they typed inside the text you were writing and it was undone.",
    "- Answer questions in a scratch panel instead of editing text.",
    '- Remove an `agent:` line once you handled it (push with --text "").',
    "- Never save or write files. Keep each write paragraph-sized.",
    "",
    "If you run the tool from another directory, pass --dir " .. session_dir,
  }
  util.write_file(S.dir .. "/AGENT.md", table.concat(lines, "\n") .. "\n")
  return tool, session_dir
end

local function define_highlights()
  api.nvim_set_hl(0, "AgentTypeCaret", { default = true, reverse = true })
  api.nvim_set_hl(
    0,
    "AgentTypeInterrupted",
    { default = true, fg = "#ff5f5f", bold = true, ctermfg = 9 }
  )
  api.nvim_set_hl(
    0,
    "AgentTypeCaretInterrupted",
    { default = true, reverse = true, fg = "#ff5f5f", ctermfg = 9 }
  )
  api.nvim_set_hl(0, "AgentTypeRegion", { default = true, bg = "#2e3b47", ctermbg = 8 })
  api.nvim_set_hl(0, "AgentTypePendingHuman", { default = true, bg = "#4a3b26", ctermbg = 3 })
  api.nvim_set_hl(0, "AgentTypeSignAgent", { default = true, fg = "#9ece6a", ctermfg = 2 })
  api.nvim_set_hl(0, "AgentTypeSignInterrupted", { default = true, fg = "#ff5f5f", ctermfg = 9 })
  api.nvim_set_hl(0, "AgentTypeSignBlock", { default = true, fg = "#7aa2f7", ctermfg = 4 })
  api.nvim_set_hl(0, "AgentTypeSignPending", { default = true, fg = "#e0af68", ctermfg = 3 })
end

function M.start(opts)
  opts = opts or {}
  if S.active then
    vim.notify("agent_type: session already active", vim.log.levels.WARN)
    return false
  end
  local mode = opts.mode or "review"
  if mode ~= "auto" and mode ~= "review" then
    vim.notify("agent_type: mode must be 'auto' or 'review'", vim.log.levels.ERROR)
    return false
  end
  local dir = opts.dir or vim.g.agent_type_dir or util.default_dir()
  -- the session dir (and the shared root above it) hold buffer text: private
  local private = dir
  if vim.fn.fnamemodify(dir, ":t") == "type-with-me" then
    private = vim.fn.fnamemodify(dir, ":h")
  end
  local ok, err = util.mkdir_private(dir, private)
  if not ok then
    vim.notify(err, vim.log.levels.ERROR)
    return false
  end
  -- the agent runs where nvim runs (docker mode: on the host, not checkable here)
  if not os.getenv("ATM_HOST_REPO") then
    local cli = util.plugin_root() .. "/bin/atm"
    if vim.fn.filereadable(cli) ~= 1 and vim.fn.executable("atm") ~= 1 then
      vim.notify("agent_type: agent CLI not found at " .. cli, vim.log.levels.ERROR)
      return false
    end
    if vim.fn.executable("python3") ~= 1 then
      vim.notify("agent_type: python3 is required by " .. cli, vim.log.levels.ERROR)
      return false
    end
  end

  for _, name in ipairs(util.list_dir(dir, "req-") or {}) do
    util.unlink(dir .. "/" .. name)
  end
  for _, name in ipairs(util.list_dir(dir, "resp-") or {}) do
    util.unlink(dir .. "/" .. name)
  end
  util.rmdir(dir .. "/buffers")
  vim.fn.mkdir(dir .. "/buffers", "p", 448)

  read_config()
  S.active = true
  S.dir = dir
  S.session = util.nonce()
  S.revision = 0
  S.last_seq = 0
  S.mode = mode
  S.caret = nil
  S.buffers = {}
  S.ticks = {}
  S.human_marks = {}
  S.requests = {}
  S.last_request_buf = nil
  S.pending = nil
  S.pending_notify = nil
  S.notify_deadline = nil
  S.notify_count = 0
  S.started_at = util.now()
  S.interrupted = false
  S.scratch = nil
  S.traffic = {}
  S.drip = nil
  rotate_nonce()
  util.write_file(dir .. "/notifications.jsonl", "")
  write_requests()

  S.ns = api.nvim_create_namespace("agent_type")
  S.human_ns = api.nvim_create_namespace("agent_type_human")
  S.anchor_ns = api.nvim_create_namespace("agent_type_anchor")
  S.comment_ns = api.nvim_create_namespace("agent_type_comment")
  define_highlights()

  S.augroup = api.nvim_create_augroup("AgentType", { clear = true })
  -- BufAdd/BufNew run before the buffer is fully set up: share it on the
  -- next tick, when its options (buflisted, buftype) are in place
  api.nvim_create_autocmd({ "BufAdd", "BufNew" }, {
    group = S.augroup,
    callback = function(ev)
      local buf = tonumber(ev.buf)
      vim.schedule(function()
        if S.active then
          share_buffer(buf)
        end
      end)
    end,
  })
  api.nvim_create_autocmd("BufFilePost", {
    group = S.augroup,
    callback = function(ev)
      local buf = tonumber(ev.buf)
      if S.buffers[buf] then
        write_snapshot(buf)
        write_state()
      end
    end,
  })
  api.nvim_create_autocmd("BufUnload", {
    group = S.augroup,
    callback = function(ev)
      unshare_buffer(tonumber(ev.buf))
    end,
  })
  api.nvim_create_autocmd("VimLeavePre", {
    group = S.augroup,
    callback = function()
      M.stop("nvim_exit")
    end,
  })
  for _, buf in ipairs(api.nvim_list_bufs()) do
    share_buffer(buf)
  end

  S.timer = uv.new_timer()
  S.timer:start(
    S.poll_ms,
    S.poll_ms,
    vim.schedule_wrap(function()
      M._poll()
    end)
  )

  write_state()
  local tool, session_dir = write_agent_brief()
  local shared = #shared_buffers()
  log_event("session_start", string.format("mode=%s buffers=%d", S.mode, shared))
  log_traffic(string.format("session started (%s), %d buffer(s) shared", S.mode, shared))
  log_notification("session_start", { mode = S.mode, buffers = shared })
  vim.notify(
    string.format(
      "agent_type: live on %d buffer(s) (%s)\nagent briefing: %s/AGENT.md\nagent tool: %s",
      shared,
      S.mode,
      session_dir,
      tool
    )
  )
  return true
end

function M.stop(reason, opts)
  if not S.active then
    return
  end
  opts = opts or {}
  -- a write still being typed fails cleanly; :AgentTypeStop puts it back
  if S.drip then
    stop_write(S.drip, "session_stopped", "the human stopped the session", opts.restore ~= false)
  end
  flush_notify()
  local detail = "the human stopped the session"
  if S.pending then
    respond(
      S.pending.seq,
      { ok = false, error = "session_stopped", detail = detail, revision = S.revision },
      S.pending.echo
    )
    S.pending = nil
  end
  -- drain requests that raced in just before the stop: they must get a
  -- failed tool call, never a silent timeout
  for _, name in ipairs(util.list_dir(S.dir, "req-") or {}) do
    local seq = tonumber(name:match("^req%-(%d+)%.json$"))
    local path = S.dir .. "/" .. name
    local req = util.read_json(path)
    if seq then
      local echo = type(req) == "table" and req.echo or nil
      respond(
        seq,
        { ok = false, error = "session_stopped", detail = detail, revision = S.revision },
        echo
      )
    end
    util.unlink(path)
  end
  review.close_all()
  if S.timer then
    S.timer:stop()
    S.timer:close()
    S.timer = nil
  end
  if S.notify_timer then
    S.notify_timer:stop()
    S.notify_timer:close()
    S.notify_timer = nil
  end
  if S.augroup then
    api.nvim_del_augroup_by_name("AgentType")
    S.augroup = nil
  end
  for _, buf in ipairs(shared_buffers()) do
    unshare_buffer(buf)
  end
  local scratch_buf = S.scratch and S.scratch.buf or nil
  local scratch_win_id = scratch_win()
  if scratch_win_id then
    pcall(api.nvim_win_close, scratch_win_id, true)
  end
  if scratch_buf and api.nvim_buf_is_valid(scratch_buf) then
    pcall(api.nvim_buf_delete, scratch_buf, { force = true })
  end
  S.scratch = nil
  local dir = S.dir
  S.active = false
  S.interrupted = false
  -- a stale briefing or buffer snapshot would mislead an agent
  util.unlink(dir .. "/AGENT.md")
  util.rmdir(dir .. "/buffers")
  log_notification("session_stop", { reason = reason or "ok" })
  log_event("session_stop", reason or "ok")
  log_traffic(string.format("session stopped (%s)", reason or "ok"))
  util.write_json(dir .. "/state.json", {
    active = false,
    session = S.session,
    reason = reason or "ok",
    revision = S.revision,
    stopped_at = util.now(),
  })
  vim.notify("agent_type: stopped (" .. (reason or "ok") .. ")")
end

function M.set_mode(mode)
  if mode ~= "auto" and mode ~= "review" then
    return false
  end
  S.mode = mode
  if S.active then
    write_state()
    write_agent_brief()
  end
  log_event("mode", mode)
  vim.notify("agent_type: mode = " .. mode)
  return true
end

-- :AgentTypeAsk [prompt] — send a request about the marked text (or, when
-- nothing is marked, the cursor line) without touching the buffer.
function M.ask(prompt)
  if not S.active then
    vim.notify("agent_type: no active session", vim.log.levels.WARN)
    return false
  end
  local buf = api.nvim_get_current_buf()
  if not S.buffers[buf] then
    vim.notify("agent_type: this buffer is not shared", vim.log.levels.WARN)
    return false
  end
  local req = new_request(buf, "command", prompt or "", nil)
  announce_request(req)
  vim.notify(
    string.format("agent_type: request sent (%s)", req.region and "marked text" or "cursor line")
  )
  return true
end

function M.answer(arg)
  local map = { y = "accept", n = "reject", a = "accept_all", q = "stop", s = "stop" }
  local decision = map[arg]
  if not decision then
    return false
  end
  if S.pending and review.is_open() then
    review.decide(decision)
    return true
  end
  if decision == "accept_all" then
    return M.set_mode("auto")
  end
  return false
end

function M.status()
  if not S.active then
    print("agent_type: no active session")
    return
  end
  local o = state_obj()
  print(
    string.format("mode:         %s\nrevision:     %d\nstate dir:    %s", o.mode, o.revision, S.dir)
  )
  print("buffers:")
  for _, b in ipairs(o.buffers) do
    local mark = (S.caret and S.caret.buf == b.nr) and "  <- agent" or ""
    local changed = b.modified and " (modified)" or ""
    print(
      string.format(
        "  [%d] %s%s%s",
        b.nr,
        b.bufname ~= "" and b.bufname or "(no name)",
        changed,
        mark
      )
    )
  end
  local scratch = o.scratch
  local scr = "(none)"
  if scratch then
    scr = string.format("%s, %d lines: %s", scratch.style, scratch.lines, scratch.preview)
  end
  print(
    string.format(
      "interrupted:  %s\nopen requests: %d\nscratch:      %s",
      S.interrupted and "yes (the human typed inside the agent's text)" or "no",
      o.requests_open,
      scr
    )
  )
end

function M.active()
  return S.active
end

function M.mode()
  return S.mode
end

return M
