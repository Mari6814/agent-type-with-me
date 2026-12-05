-- agent_type.session: the human<->agent collaboration state machine.
--
-- Files under the session dir ($ATM_DIR or
-- $XDG_STATE_HOME/agent-type-with-me/<sha12(cwd)>):
--   state.json           authoritative live state (revision, nonce, mode, ...)
--   buffer.txt           exact snapshot of the LIVE buffer (unsaved edits too)
--   req-%06d.json        edit request written by the agent (CLI or MCP)
--   resp-%06d.json       plugin response: ok + fresh nonce, or an error
--   notifications.jsonl  append-only feed of human events (debounced/buffered)
--   events.log           audit log of every applied/rejected op
--
-- State machine: a request must carry the CURRENT nonce, which only reading
-- state.json can provide. Every content change (agent op or human edit) bumps
-- `revision` and rotates the nonce, so a submission based on stale knowledge
-- fails with `stale_nonce` — the agent experiences that as a failed tool call.
-- Requests also carry a random `echo` id which is copied into the response, so
-- a response can only ever be matched to the request that caused it.
-- Human typing is buffered and announced on notifications.jsonl after a short
-- debounce, so a burst of keystrokes wakes the agent once, not per key.

local util = require("agent_type.util")
local ops = require("agent_type.ops")
local review = require("agent_type.review")

local api = vim.api
local uv = vim.uv or vim.loop

local M = {}

local S = {
  active = false,
  buf = nil,
  dir = nil,
  session = nil,
  revision = 0,
  nonce = nil,
  last_seq = 0,
  tick = 0,
  mode = "review",
  caret = { 1, 0 },
  limits = { insert_bytes = 200, diff_lines = 80, backspace_bytes = 64 },
  poll_ms = 50,
  notify_debounce_ms = 400,
  notify_hard_cap_ms = 2000,
  keep_responses = 40,
  started_at = nil,
  notify_count = 0,
  pending_notify = false,
  notify_deadline = nil,
  timer = nil,
  notify_timer = nil,
  cursor_timer = nil,
  augroup = nil,
  ns = nil,
  extmark = nil,
  region_mark = nil,
  region = nil,
  region_note = nil,
  region_snapshot = nil,
  scratch = nil,
  human_marks = {},
  traffic = {},
  debug = nil,
  typing_ms = 25,
  typing_cap_ms = 700,
  drip = nil,
  pending = nil,
  applying = false,
  interrupted = false,
  agent_seen = false,
}

local function log_event(kind, detail)
  util.append_line(
    S.dir .. "/events.log",
    string.format("%s\t%s\t%s", util.now(), kind, detail or "")
  )
end

local function human_cursor()
  for _, w in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_is_valid(w) and api.nvim_win_get_buf(w) == S.buf then
      local c = api.nvim_win_get_cursor(w)
      return { c[1], c[2] }
    end
  end
  return nil
end

-- The human's last visual selection: {sline, scol, eline, ecol} (1-based
-- lines, 0-based byte cols) or nil when nothing was ever marked.
-- Vim keeps the '< and '> marks after leaving visual mode, so "I marked
-- this text" survives until the next selection — exactly the lifetime the
-- agent needs to act on it.
local function last_selection()
  local s = api.nvim_buf_get_mark(S.buf, "<")
  local e = api.nvim_buf_get_mark(S.buf, ">")
  if type(s) ~= "table" or type(e) ~= "table" then
    return nil
  end
  if s[1] == nil or e[1] == nil or s[1] < 1 or e[1] < 1 then
    return nil
  end
  if s[1] == 1 and s[2] == 0 and e[1] == 1 and e[2] == 0 then
    return nil
  end
  local n = api.nvim_buf_line_count(S.buf)
  local s_line = math.min(s[1], n)
  local e_line = math.min(e[1], n)
  -- clamp columns into the marked lines (linewise selections report maxcol)
  local s_len = #(api.nvim_buf_get_lines(S.buf, s_line - 1, s_line, false)[1] or "")
  local e_len = #(api.nvim_buf_get_lines(S.buf, e_line - 1, e_line, false)[1] or "")
  return { s_line, math.min(s[2], s_len), e_line, math.min(e[2], e_len) }
end

local function buffer_text()
  local lines = api.nvim_buf_get_lines(S.buf, 0, -1, false)
  if #lines == 1 and lines[1] == "" then
    return ""
  end
  return table.concat(lines, "\n") .. "\n"
end

-- forward declaration: state_obj (below) reports the scratch state, but the
-- implementation lives with the other scratch helpers further down
local scratch_state

local function state_obj()
  return {
    active = true,
    session = S.session,
    buffer = api.nvim_buf_get_name(S.buf),
    bufname = vim.fn.fnamemodify(api.nvim_buf_get_name(S.buf), ":t"),
    revision = S.revision,
    nonce = S.nonce,
    last_seq = S.last_seq,
    mode = S.mode,
    caret = { S.caret[1], S.caret[2] },
    selection = last_selection(),
    interrupted = S.interrupted,
    region = S.region,
    region_note = S.region_note,
    restorable = S.region_snapshot ~= nil,
    scratch = scratch_state(),
    cursor = human_cursor(),
    lines = api.nvim_buf_line_count(S.buf),
    limits = S.limits,
    notify_count = S.notify_count,
    started_at = S.started_at,
    updated_at = util.now(),
  }
end

local function write_snapshot()
  util.write_file(S.dir .. "/buffer.txt", buffer_text())
end

local function write_state()
  util.write_json(S.dir .. "/state.json", state_obj())
end

local function rotate_nonce()
  S.nonce = util.nonce()
end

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

local function flush_notify()
  if not S.pending_notify then
    return
  end
  S.pending_notify = false
  S.notify_deadline = nil
  log_notification(
    "human_edit",
    { cursor = human_cursor(), lines = api.nvim_buf_line_count(S.buf) }
  )
end

local function schedule_notify()
  S.pending_notify = true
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

local function schedule_cursor_write()
  if S.cursor_timer then
    S.cursor_timer:stop()
  else
    S.cursor_timer = uv.new_timer()
  end
  S.cursor_timer:start(
    150,
    0,
    vim.schedule_wrap(function()
      if S.active then
        write_state()
      end
    end)
  )
end

local function draw_caret()
  if S.extmark then
    pcall(api.nvim_buf_del_extmark, S.buf, S.ns, S.extmark)
    S.extmark = nil
  end
  if not S.active then
    return
  end
  local n = api.nvim_buf_line_count(S.buf)
  local lnum = math.max(1, math.min(S.caret[1], n))
  local line = api.nvim_buf_get_lines(S.buf, lnum - 1, lnum, false)[1] or ""
  local col = math.max(0, math.min(S.caret[2], #line))
  -- red while the agent's knowledge is stale (the human edited since its
  -- last successful op); back to normal once it re-reads and applies again
  local cell_group = "AgentTypeCaret"
  local label_group = "Comment"
  local label = "  @agent"
  if S.interrupted then
    cell_group = "AgentTypeCaretInterrupted"
    label_group = "AgentTypeInterrupted"
    label = "  @agent (interrupted)"
  end
  S.extmark = api.nvim_buf_set_extmark(S.buf, S.ns, lnum - 1, col, {
    hl_group = cell_group,
    end_col = math.min(col + 1, #line),
    sign_text = "A",
    sign_hl_group = S.interrupted and "AgentTypeSignInterrupted" or "AgentTypeSignAgent",
    virt_text = { { label, label_group } },
    virt_text_pos = "right_align",
    priority = 200,
  })
end

local function draw_region()
  if S.region_mark then
    pcall(api.nvim_buf_del_extmark, S.buf, S.ns, S.region_mark)
    S.region_mark = nil
  end
  if not S.active or not S.region then
    return
  end
  local n = api.nvim_buf_line_count(S.buf)
  local from = math.max(1, math.min(S.region[1], n))
  local to = math.max(from, math.min(S.region[2], n))
  local last = api.nvim_buf_get_lines(S.buf, to - 1, to, false)[1] or ""
  local label = string.format("  @agent section %d-%d", from, to)
  if S.region_note and S.region_note ~= "" then
    label = label .. ": " .. S.region_note
  end
  local label_group = S.interrupted and "AgentTypeInterrupted" or "Comment"
  S.region_mark = api.nvim_buf_set_extmark(S.buf, S.ns, from - 1, 0, {
    end_row = to - 1,
    end_col = #last,
    line_hl_group = "AgentTypeRegion",
    sign_text = "»",
    sign_hl_group = "AgentTypeSignRegion",
    virt_text = { { label, label_group } },
    virt_text_pos = "right_align",
    priority = 150,
  })
end

-- Mark the human's fresh changes (0-based line range) so they can SEE which
-- of their edits the agent has not processed yet; the marks carry a gutter
-- sign and a background tint and are cleared when the agent's next
-- successful op proves it re-read the buffer.
local function mark_human_lines(a, b)
  local n = api.nvim_buf_line_count(S.buf)
  a = math.max(0, math.min(a, n - 1))
  b = math.max(a, math.min(b, n - 1))
  local keep = {}
  for _, id in ipairs(S.human_marks) do
    local ok, row = pcall(api.nvim_buf_get_extmark_by_id, S.buf, S.ns, id, {})
    if not ok or type(row) ~= "number" or row < a or row > b then
      keep[#keep + 1] = id
    else
      pcall(api.nvim_buf_del_extmark, S.buf, S.ns, id)
    end
  end
  S.human_marks = keep
  for row = a, b do
    local id = api.nvim_buf_set_extmark(S.buf, S.ns, row, 0, {
      end_row = row,
      end_col = 0,
      line_hl_group = "AgentTypePendingHuman",
      sign_text = "•",
      sign_hl_group = "AgentTypeSignPending",
      priority = 100,
    })
    if id then
      S.human_marks[#S.human_marks + 1] = id
    end
  end
end

-- Region snapshots power the abort semantics: when the agent declares a NEW
-- working section we remember its pristine lines; stopping the session then
-- puts them back and the agent's next call fails with session_stopped.
local function clear_snapshot()
  if not S.region_snapshot then
    return
  end
  if S.region_snapshot.anchor then
    pcall(api.nvim_buf_del_extmark, S.buf, S.ns, S.region_snapshot.anchor)
  end
  S.region_snapshot = nil
end

local function snapshot_region(from, to)
  clear_snapshot()
  S.region_snapshot = {
    lines = api.nvim_buf_get_lines(S.buf, from - 1, to, false),
    start_line = from,
    anchor = api.nvim_buf_set_extmark(S.buf, S.ns, from - 1, 0, {
      right_gravity = false,
    }),
  }
end

local function restore_region()
  local snap = S.region_snapshot
  if not snap then
    return false
  end
  local start_row = snap.start_line - 1
  local ok, row = pcall(api.nvim_buf_get_extmark_by_id, S.buf, S.ns, snap.anchor, {})
  if ok and type(row) == "number" then
    start_row = row
  end
  local n = api.nvim_buf_line_count(S.buf)
  start_row = math.max(0, math.min(start_row, n - 1))
  local count = #snap.lines
  if S.region then
    count = math.max(1, S.region[2] - S.region[1] + 1)
  end
  local end_row = math.min(n, start_row + count)
  S.applying = true
  api.nvim_buf_set_lines(S.buf, start_row, end_row, false, snap.lines)
  S.applying = false
  S.tick = api.nvim_buf_get_changedtick(S.buf)
  S.revision = S.revision + 1
  rotate_nonce()
  write_snapshot()
  log_event("restore", string.format("lines %d-%d", start_row + 1, start_row + #snap.lines))
  clear_snapshot()
  return true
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
  local lines = vim.split(d.text, "\n", { plain = true })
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

scratch_state = function()
  if not S.scratch or not S.scratch.buf or not api.nvim_buf_is_valid(S.scratch.buf) then
    return nil
  end
  local lines = api.nvim_buf_line_count(S.scratch.buf)
  local preview = lines > 0 and (api.nvim_buf_get_lines(S.scratch.buf, 0, 1, false)[1] or "") or ""
  if #preview > 60 then
    preview = preview:sub(1, 57) .. "..."
  end
  return {
    style = S.scratch.style,
    buf = S.scratch.buf,
    win = scratch_win(),
    lines = lines,
    preview = preview,
  }
end

-- Optional debug side panel: only opened when the human asks for it. It shows
-- the protocol traffic — every op the agent sends and every answer nvim
-- returns — in a read-only right-hand split. Nothing is written to disk.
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

local function describe_op(op, args)
  local where
  if type(args.line) == "number" then
    where = string.format("line %d, col %d", args.line, args.col or 0)
  elseif op == "insert" then
    where = string.format("agent caret line %d, col %d", S.caret[1], S.caret[2])
  else
    where = "agent caret"
  end
  local preview = args.text
  if type(preview) ~= "string" then
    preview = vim.inspect(args)
  end
  if #preview > 60 then
    preview = preview:sub(1, 57) .. "..."
  end
  return where, preview
end

local apply_now -- forward declaration: the typing animation hands it the last chunk

-- Typing animation, part 1: apply one chunk without final bookkeeping (no
-- revision bump, no nonce rotation, no response). The data stays in sync:
-- buffer.txt/state.json are refreshed per chunk.
local function apply_chunk(op, args)
  S.applying = true
  local result, err = ops.apply(S.buf, { S.caret[1], S.caret[2] }, op, args, S.limits)
  S.applying = false
  if not result then
    return err
  end
  S.caret = result.caret
  S.tick = api.nvim_buf_get_changedtick(S.buf)
  write_snapshot()
  write_state()
  draw_caret()
  draw_region()
  return nil
end

local function cancel_drip(error_code, detail)
  local d = S.drip
  if not d then
    return
  end
  S.drip = nil
  if d.timer then
    d.timer:stop()
    d.timer:close()
  end
  if error_code then
    log_event("reject", string.format("seq=%d op=%s err=%s", d.seq, d.op, error_code))
    respond(
      d.seq,
      { ok = false, error = error_code, detail = detail, revision = S.revision },
      d.echo
    )
    log_traffic(string.format("<- #%d error: %s (write stopped)", d.seq, error_code))
    write_state()
  end
end

local function drip_tick()
  local d = S.drip
  if not d then
    return
  end
  local piece = d.text:sub(d.pos, d.pos + d.chunk - 1)
  d.pos = d.pos + d.chunk
  local op = d.started and "insert" or d.op
  local args = d.started and { text = piece } or vim.tbl_extend("force", d.args, { text = piece })
  if d.pos > #d.text then
    -- last piece: the normal path performs the final bookkeeping + response
    S.drip = nil
    if d.timer then
      d.timer:stop()
      d.timer:close()
    end
    apply_now(d.seq, op, args, d.echo, true)
    return
  end
  local err = apply_chunk(op, args)
  d.started = true
  if err then
    cancel_drip("internal_error", err)
    return
  end
  d.timer:start(d.interval, 0, vim.schedule_wrap(drip_tick))
end

apply_now = function(seq, op, args, echo, instant)
  args = args or {}
  -- buffer writes are revealed in paced chunks (g:agent_type_typing_ms per
  -- character, capped) so the human sees the agent type. Scratch panels,
  -- the debug panel and state.json are never delayed by this.
  local text = args.text
  if
    not instant
    and S.typing_ms
    and S.typing_ms > 0
    and (op == "insert" or op == "insert_at" or op == "replace_line")
    and type(text) == "string"
    and #text > 1
    -- the full op must pass the size limit before we animate it in chunks
    and #text <= (S.limits.insert_bytes or math.huge)
  then
    local speed = S.typing_ms
    local steps = math.min(#text, math.max(1, math.floor(S.typing_cap_ms / math.max(speed, 1))))
    local chunk = math.ceil(#text / steps)
    S.drip = {
      seq = seq,
      op = op,
      args = args,
      echo = echo,
      text = text,
      pos = 1,
      chunk = chunk,
      interval = speed * chunk,
      started = false,
      timer = uv.new_timer(),
    }
    drip_tick()
    return
  end
  -- on_lines fires synchronously inside nvim_buf_set_text, so the applying
  -- flag must be up for the whole ops.apply call, not just around caret moves
  S.applying = true
  local result, err = ops.apply(S.buf, { S.caret[1], S.caret[2] }, op, args, S.limits)
  S.applying = false
  if not result then
    log_event("reject", string.format("seq=%d op=%s err=%s", seq, op, err))
    respond(seq, { ok = false, error = err, revision = S.revision }, echo)
    write_state()
    return
  end
  S.caret = result.caret
  S.tick = api.nvim_buf_get_changedtick(S.buf)
  S.agent_seen = true
  if S.interrupted then
    S.interrupted = false
    log_event("resume", string.format("seq=%d rev=%d", seq, S.revision))
  end
  if result.region then
    if #result.region > 0 then
      local from, to = result.region[1], result.region[2]
      local overlaps = S.region ~= nil and from <= S.region[2] and to >= S.region[1]
      if not overlaps then
        -- a fresh work item: remember the section as it is right now, so
        -- stopping the session can restore it
        snapshot_region(from, to)
      end
      S.region = result.region
      S.region_note = result.region_note
    else
      S.region = nil
      S.region_note = nil
      clear_snapshot()
    end
  end
  if result.scratch then
    handle_scratch(result.scratch)
  end
  if #S.human_marks > 0 then
    -- the agent's op proves it re-read the buffer: your changes are informed
    for _, id in ipairs(S.human_marks) do
      pcall(api.nvim_buf_del_extmark, S.buf, S.ns, id)
    end
    S.human_marks = {}
    log_event("agent_informed", "rev=" .. S.revision)
  end
  if result.content then
    S.revision = S.revision + 1
    rotate_nonce()
    write_snapshot()
  end
  write_state()
  draw_caret()
  draw_region()
  log_event(op, string.format("seq=%d rev=%d", seq, S.revision))
  respond(seq, {
    ok = true,
    revision = S.revision,
    nonce = S.nonce,
    caret = { S.caret[1], S.caret[2] },
    region = S.region,
    region_note = S.region_note,
    mode = S.mode,
  }, echo)
end

local function finish_review(decision)
  local pending = S.pending
  S.pending = nil
  if not pending then
    return
  end
  local echo = pending.echo
  if decision == "stop" then
    respond(pending.seq, { ok = false, error = "session_stopped", revision = S.revision }, echo)
    log_event("reject", string.format("seq=%d op=%s err=session_stopped", pending.seq, pending.op))
    M.stop("user_stop")
    return
  end
  if decision == "accept_all" then
    S.mode = "auto"
    log_event("mode", "auto (accept_all)")
    write_state()
  end
  if decision == "accept" or decision == "accept_all" then
    apply_now(pending.seq, pending.op, pending.args, echo)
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
  local where, preview = describe_op(req.op, req.args or {})
  log_traffic(string.format("-> #%d %s  %s  %s", seq, req.op, where, preview))
  if req.nonce ~= S.nonce then
    log_event("reject", string.format("seq=%d op=%s err=stale_nonce", seq, req.op))
    respond(seq, {
      ok = false,
      error = "stale_nonce",
      detail = "the buffer changed since this nonce was read; re-read state.json",
      revision = S.revision,
    }, echo)
    S.last_seq = seq
    write_state()
    return true
  end
  S.last_seq = seq

  if S.mode == "review" then
    S.pending = { seq = seq, op = req.op, args = req.args or {}, echo = echo }
    local shown = review.open({
      seq = seq,
      op = req.op,
      where = where,
      preview = preview,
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
  local ok, err = pcall(apply_now, seq, req.op, req.args or {}, echo)
  if not ok then
    local detail = tostring(err):sub(1, 120)
    log_event("reject", string.format("seq=%d op=%s err=internal_error", seq, req.op))
    respond(
      seq,
      { ok = false, error = "internal_error", detail = detail, revision = S.revision },
      echo
    )
    write_state()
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
      if seq <= S.last_seq then
        local req = util.read_json(path)
        util.unlink(path)
        respond(
          seq,
          { ok = false, error = "stale_seq", revision = S.revision },
          type(req) == "table" and req.echo or nil
        )
      else
        local req = util.read_json(path)
        util.unlink(path)
        if not req then
          respond(seq, { ok = false, error = "bad_request" })
        elseif not process(seq, req) then
          break
        end
      end
    end
  end
  prune_responses()
end

local function on_lines(_, _, tick, firstline, lastline, new_lastline)
  if not S.active then
    return
  end
  if S.applying or tick == S.tick then
    S.tick = tick
    return
  end
  S.tick = tick
  S.revision = S.revision + 1
  -- Typing anywhere in the section the agent CLAIMED as its working region
  -- (or on its active line when no region is claimed) is an interruption:
  -- the in-flight write is refused and control is yielded back to the human.
  -- Edits outside the claimed region only notify the agent and never block.
  local caret_row = S.caret[1] - 1
  local last_touched = math.max(lastline, new_lastline) - 1
  local in_region = S.region ~= nil
    and firstline <= S.region[2] - 1
    and last_touched >= S.region[1] - 1
  local touches_caret = caret_row >= firstline and caret_row <= last_touched
  local touched = in_region or touches_caret
  if touched then
    -- typing in the agent's section stops an in-progress write immediately
    if S.drip then
      cancel_drip("interrupted_by_human", "you typed in the agent's section; its write was stopped")
    end
    if S.agent_seen and not S.interrupted then
      S.interrupted = true
      log_event("interrupt", "rev=" .. S.revision)
    end
    rotate_nonce()
  end
  mark_human_lines(firstline, last_touched)
  write_snapshot()
  write_state()
  draw_caret()
  draw_region()
  log_event(
    "human_edit",
    string.format("rev=%d%s", S.revision, touched and (in_region and " region" or " caret") or "")
  )
  log_traffic(
    string.format(
      "you  edited lines %d-%d%s",
      firstline + 1,
      last_touched + 1,
      touched and "  (interrupted the agent)" or ""
    )
  )
  schedule_notify()
end

local function read_config()
  S.limits.insert_bytes = vim.g.agent_type_max_insert or S.limits.insert_bytes
  S.limits.diff_lines = vim.g.agent_type_max_diff_lines or S.limits.diff_lines
  S.limits.backspace_bytes = vim.g.agent_type_max_backspace or S.limits.backspace_bytes
  S.poll_ms = vim.g.agent_type_poll_ms or S.poll_ms
  S.notify_debounce_ms = vim.g.agent_type_notify_debounce_ms or S.notify_debounce_ms
  S.keep_responses = vim.g.agent_type_keep_responses or S.keep_responses
  -- typing animation: ms per character for writes into the real buffer
  S.typing_ms = vim.g.agent_type_typing_ms or S.typing_ms
  S.typing_cap_ms = vim.g.agent_type_typing_cap_ms or S.typing_cap_ms
  S.limits.typing_ms = S.typing_ms
end

-- Default session dir: ephemeral by design, matching python/atm_core.py:
--   $ATM_DIR (explicit override; docker mode sets /state)
--   $XDG_RUNTIME_DIR/agent-type-with-me/<sha12(nvim-cwd)>   (per login)
--   $TMPDIR/agent-type-with-me/<sha12(nvim-cwd)>            (macOS)
--   /tmp/agent-type-with-me/<sha12(nvim-cwd)>               (fallback)
-- The agent CLI computes the identical path, so both sides meet without any
-- configuration as long as they share the working directory (or use ATM_DIR).
local function env_nonempty(name)
  local value = os.getenv(name)
  if value and value ~= "" then
    return value
  end
  return nil
end

local function default_dir()
  local env_dir = env_nonempty("ATM_DIR")
  if env_dir then
    return env_dir
  end
  local root = env_nonempty("XDG_RUNTIME_DIR") or env_nonempty("TMPDIR") or "/tmp"
  local key = vim.fn.sha256(uv.cwd() or "."):sub(1, 12)
  return root .. "/agent-type-with-me/" .. key
end

local function write_agent_brief()
  local repo = os.getenv("ATM_HOST_REPO") or os.getenv("ATM_REPO")
  -- in docker mode nvim sees /state while the agent reads the host path
  local session_dir = os.getenv("ATM_HOST_STATE") or S.dir
  local installed = vim.fn.executable("atm") == 1
  local tool
  if installed then
    tool = "atm"
  elseif repo and repo ~= "" then
    tool = repo .. "/bin/atm"
  else
    tool = "bin/atm"
  end
  local mcp
  if repo and repo ~= "" then
    mcp = repo .. "/bin/atm-mcp"
  elseif installed then
    mcp = "atm-mcp"
  else
    mcp = "bin/atm-mcp"
  end
  local bufname = api.nvim_buf_get_name(S.buf)
  local mode_line = S.mode == "review" and "review (the human confirms every edit)"
    or "auto (edits apply directly)"
  local lines = {
    "# agent-type-with-me — live session",
    "",
    "The human is editing this buffer in nvim RIGHT NOW. You can read it and",
    "type into it through the tool below. The file on disk is NOT written;",
    "only the live buffer changes (saving stays the human's job).",
    "",
    "- buffer:     " .. bufname,
    "- mode:       " .. mode_line,
    "- session:    " .. session_dir,
    "- tool:       " .. tool,
    "- mcp server: " .. mcp,
    "",
    "Start with:",
    "",
    "    " .. tool .. " status        # revision, nonce, marked text, section",
    "    " .. tool .. " cat           # the live buffer (unsaved edits included)",
    "    " .. tool .. " watch         # block until the human types or asks",
    "",
    "If you run the tool from another directory, pass --dir " .. session_dir,
    "",
    "How it works (short): every submit must carry the nonce from `status`.",
    "Type word-sized ops: " .. tool .. ' type "next words "',
    "Declare the section you work on: "
      .. tool
      .. ' submit region --line L --count N --text "what you are doing"',
    "If the human asks a QUESTION instead of requesting an edit (an inline",
    'comment like "# agent: where else is this referenced?" or :AgentTypeAsk),',
    "answer it in a scratch split instead of typing into the buffer:",
    "    " .. tool .. ' submit scratch --style bottom --text "your answer"',
    "Otherwise just type the change. Do not post plans or status updates.",
    "If the human types anywhere in the section you declared (or on the",
    "line you are typing), your submit fails with stale_nonce: they take",
    "control back — re-read and continue. Edits outside your section do",
    "not block you. An interruption never reverts the section. Only",
    ":AgentTypeStop (from the human) reverts it; never write or save the",
    "file yourself.",
    "If the human stops the session, your next call fails with",
    "session_stopped and the working section is reverted: re-read before",
    "acting.",
    "",
    "The human can request changes with :AgentTypeAsk (mark text + prompt) or",
    "inline `# agent: ...` comments; `" .. tool .. " requests` lists them.",
    "",
    "MCP harness config:",
    "",
    '    {"mcpServers": {"agent-type": {"command": "' .. mcp .. '",',
    '     "env": {"ATM_DIR": "' .. session_dir .. '"}}}}',
  }
  util.write_file(S.dir .. "/AGENT.md", table.concat(lines, "\n") .. "\n")
  return tool, session_dir
end

function M.start(opts)
  opts = opts or {}
  if S.active then
    vim.notify("agent_type: session already active", vim.log.levels.WARN)
    return false
  end
  local dir = opts.dir or vim.g.agent_type_dir or default_dir()
  local err = util.mkdir(dir)
  if err then
    vim.notify(err, vim.log.levels.ERROR)
    return false
  end
  -- session data is private to the user (buffer content, nonces): 0700
  pcall(uv.fs_chmod, vim.fn.fnamemodify(dir, ":h"), 448)
  pcall(uv.fs_chmod, dir, 448)
  -- notifications are session-scoped (n restarts at 0): never let an old
  -- session's feed leak a stale human_request into this one
  util.write_file(dir .. "/notifications.jsonl", "")
  if opts.mode ~= "auto" and opts.mode ~= "review" then
    vim.notify("agent_type: mode must be 'auto' or 'review'", vim.log.levels.ERROR)
    return false
  end

  for _, name in ipairs(util.list_dir(dir, "req-") or {}) do
    util.unlink(dir .. "/" .. name)
  end
  for _, name in ipairs(util.list_dir(dir, "resp-") or {}) do
    util.unlink(dir .. "/" .. name)
  end

  read_config()
  S.limits.scratch_bytes = vim.g.agent_type_max_scratch or 4000
  S.active = true
  S.buf = api.nvim_get_current_buf()
  S.dir = dir
  S.session = util.nonce()
  S.revision = 0
  S.last_seq = 0
  S.tick = api.nvim_buf_get_changedtick(S.buf)
  S.mode = opts.mode
  S.caret = { 1, 0 }
  S.pending = nil
  S.pending_notify = false
  S.notify_deadline = nil
  S.notify_count = 0
  S.started_at = util.now()
  S.interrupted = false
  S.agent_seen = false
  S.region = nil
  S.region_note = nil
  S.region_mark = nil
  S.region_snapshot = nil
  S.scratch = nil
  S.human_marks = {}
  S.traffic = {}
  S.drip = nil
  rotate_nonce()

  S.ns = api.nvim_create_namespace("agent_type")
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
  api.nvim_set_hl(0, "AgentTypeSignRegion", { default = true, fg = "#7aa2f7", ctermfg = 4 })
  api.nvim_set_hl(0, "AgentTypeSignPending", { default = true, fg = "#e0af68", ctermfg = 3 })

  S.augroup = api.nvim_create_augroup("AgentType", { clear = true })
  api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = S.augroup,
    buffer = S.buf,
    callback = function()
      if S.active then
        schedule_cursor_write()
      end
    end,
  })
  -- mode changes publish the human's fresh '< '> marks immediately, so the
  -- agent sees a marked selection the moment the human leaves visual mode
  api.nvim_create_autocmd("ModeChanged", {
    group = S.augroup,
    callback = function()
      if S.active and api.nvim_get_current_buf() == S.buf then
        write_state()
      end
    end,
  })
  api.nvim_create_autocmd("VimLeavePre", {
    group = S.augroup,
    callback = function()
      M.stop("nvim_exit")
    end,
  })
  -- every buffer change that is not ours is a human change (typing, paste,
  -- undo, api edits from elsewhere): fires for undo too, unlike TextChanged
  api.nvim_buf_attach(S.buf, false, {
    on_lines = function(_, _, tick, ...)
      on_lines(_, _, tick, ...)
    end,
    on_detach = function()
      M.stop("buffer_closed")
    end,
  })

  S.timer = uv.new_timer()
  S.timer:start(
    S.poll_ms,
    S.poll_ms,
    vim.schedule_wrap(function()
      M._poll()
    end)
  )

  write_snapshot()
  write_state()
  draw_caret()
  draw_region()
  local tool, session_dir = write_agent_brief()
  log_event("session_start", string.format("mode=%s buf=%s", S.mode, api.nvim_buf_get_name(S.buf)))
  log_traffic(string.format("session started (%s) on %s", S.mode, api.nvim_buf_get_name(S.buf)))
  log_notification("session_start", { mode = S.mode, buffer = api.nvim_buf_get_name(S.buf) })
  vim.notify(
    string.format(
      "agent_type: live on %s (%s)\nagent briefing: %s/AGENT.md\nfirst call: %s watch",
      api.nvim_buf_get_name(S.buf),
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
  -- an in-progress typed write must fail cleanly, not hang its caller
  cancel_drip("session_stopped", "the human stopped the session")
  -- abort semantics: stopping while the agent has a declared section puts
  -- that section back exactly as it was before the agent touched it
  local restored = false
  if opts.restore and S.region_snapshot then
    restored = restore_region()
  end
  clear_snapshot()
  if reason == nil then
    reason = restored and "user_abort_restored" or "user_stop"
  end
  flush_notify()
  local stop_detail = "the human stopped the session"
    .. (restored and " and reverted the working section" or "")
  if S.pending then
    respond(S.pending.seq, {
      ok = false,
      error = "session_stopped",
      detail = stop_detail,
      revision = S.revision,
    }, S.pending.echo)
    S.pending = nil
  end
  -- drain requests that raced in just before the stop: they must get a
  -- failed tool call, never a silent timeout
  for _, name in ipairs(util.list_dir(S.dir, "req-") or {}) do
    local seq = tonumber(name:match("^req%-(%d+)%.json$"))
    local path = S.dir .. "/" .. name
    local req = util.read_json(path)
    if seq then
      respond(seq, {
        ok = false,
        error = "session_stopped",
        detail = stop_detail,
        revision = S.revision,
      }, type(req) == "table" and req.echo or nil)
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
  if S.cursor_timer then
    S.cursor_timer:stop()
    S.cursor_timer:close()
    S.cursor_timer = nil
  end
  if S.augroup then
    api.nvim_del_augroup_by_name("AgentType")
    S.augroup = nil
  end
  if S.extmark or S.region_mark then
    pcall(api.nvim_buf_clear_namespace, S.buf, S.ns, 0, -1)
    S.extmark = nil
    S.region_mark = nil
    S.region = nil
    S.region_note = nil
  end
  S.human_marks = {}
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
  S.agent_seen = false
  -- a stale briefing would mislead an agent looking for a live session
  util.unlink(dir .. "/AGENT.md")
  log_notification("session_stop", { reason = reason or "ok" })
  log_event("session_stop", reason or "ok")
  log_traffic(string.format("session stopped (%s)", reason or "ok"))
  util.write_json(dir .. "/state.json", {
    active = false,
    session = S.session,
    reason = reason or "ok",
    revision = S.revision,
    restored_region = restored,
    stopped_at = util.now(),
  })
  vim.notify(
    "agent_type: stopped ("
      .. (reason or "ok")
      .. ")"
      .. (restored and " — working section restored" or "")
  )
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

-- :AgentTypeAsk <prompt> — send a request about the marked text without
-- touching the buffer: the last visual selection plus the prompt (and the
-- marked content) go straight into the agent's notification feed.
function M.ask(prompt)
  if not S.active then
    vim.notify("agent_type: no active session", vim.log.levels.WARN)
    return false
  end
  if not prompt or prompt == "" then
    vim.notify(
      "agent_type: usage is :AgentTypeAsk <what to do with the marked text>",
      vim.log.levels.WARN
    )
    return false
  end
  local sel = last_selection()
  if not sel then
    vim.notify("agent_type: mark the text first (v/V ...), then :AgentTypeAsk", vim.log.levels.WARN)
    return false
  end
  local lines = api.nvim_buf_get_lines(S.buf, sel[1] - 1, sel[3], false)
  log_notification("human_request", {
    prompt = prompt,
    selection = { sel[1], sel[2], sel[3], sel[4] },
    content = table.concat(lines, "\n"),
  })
  mark_human_lines(sel[1] - 1, sel[3] - 1)
  log_event("human_request", string.format("lines %d-%d: %s", sel[1], sel[3], prompt))
  log_traffic(string.format("you  asked (lines %d-%d): %s", sel[1], sel[3], prompt))
  vim.notify(string.format("agent_type: request sent (lines %d-%d)", sel[1], sel[3]))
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
  local region = o.region and (o.region[1] .. "-" .. o.region[2]) or "(none declared)"
  if o.region_note and o.region_note ~= "" then
    region = region .. ": " .. o.region_note
  end
  local scratch = o.scratch
  local scr = "(none)"
  if scratch then
    scr = string.format("%s, %d lines: %s", scratch.style, scratch.lines, scratch.preview)
  end
  print(
    string.format(
      "buffer:       %s\nmode:         %s\nrevision:     %d\nlast_seq:     %d",
      o.buffer,
      o.mode,
      o.revision,
      o.last_seq
    )
  )
  print(
    string.format(
      "agent caret:  %d,%d\ninterrupted:  %s\nnotifications: %d\nstate dir:    %s",
      o.caret[1],
      o.caret[2],
      S.interrupted and "yes (human edited in the agent's line)" or "no",
      o.notify_count,
      S.dir
    )
  )
  print(string.format("region:       %s", region))
  print(string.format("scratch:      %s", scr))
end

function M.active()
  return S.active
end

function M.mode()
  return S.mode
end

return M
