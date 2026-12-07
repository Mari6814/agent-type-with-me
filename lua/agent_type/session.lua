-- agent_type.session: the human<->agent collaboration state machine.
--
-- Files under the session dir ($ATM_DIR or
-- ${TMPDIR:-/tmp}/type-with-me/<project key>, see util.default_dir):
--   state.json           live state (buffers, revision, nonce, ...)
--   buffers/<nr>.txt     exact snapshot of each shared buffer, unsaved edits too
--   req-%06d.json        agent request written by the CLI  {seq, nonce, op, args, echo}
--   resp-%06d.json       plugin response: ok, or an error the agent must handle
--   notifications.jsonl  feed of human events (debounced edits, requests, ...)
--   requests.json        what the human marked and asked, and whether it is open
--   changes.json         every human change, unhandled until the agent processes it
--   events.log           audit log of every applied/rejected write
--   AGENT.md             the briefing the human hands to the agent
--
-- Text is the address. The agent never sends a position:
--   push    {expect, text, buf?, request?, note?}  `expect` must be in the
--           buffer exactly once; it is removed at once and `text` is typed live
--   type    {text, buf?, note?}                   keep typing where a write ended
--   handled {id | all, note?}                     mark a human change processed
--
-- The human's comments have no fixed style: every debounced human edit is an
-- UNHANDLED CHANGE (tracked in changes.json, tinted in the gutter) until the
-- agent acts on it — a push that replaces the changed text handles it — or
-- marks it handled. Handled state is independent of what is saved on disk.
--
-- While a write is being typed its block is bounded by two extmarks. If the
-- human types inside that block, its text no longer equals what the agent
-- typed: the write stops and is undone, and the human's keystrokes stay.
--
-- A request must carry the CURRENT nonce (the CLI reads it for the agent),
-- so a request prepared before a human edit is refused with `stale_nonce`.

local util = require("agent_type.util")
local ops = require("agent_type.ops")

local api = vim.api
local uv = vim.uv or vim.loop

local M = {}

local MAXCOL = 2147483647

local S = {
  active = false,
  dir = nil,
  session = nil,
  revision = 0,
  nonce = nil,
  last_seq = 0,
  caret = nil, -- {buf, lnum, col}: where the agent types next
  buffers = {}, -- [bufnr] = true for every shared buffer
  ticks = {}, -- [bufnr] = changedtick right after the plugin's own change
  requests = {}, -- the human's :AgentType requests, oldest first
  changes = {}, -- the human's buffer changes, oldest first
  last_request_buf = nil,
  last_note = nil, -- {text, at}: the last note flashed to the human
  limits = { push_bytes = 4000, type_bytes = 200, note_bytes = 80, change_bytes = 4000 },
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
  human_ns = nil, -- the unhandled-change tints
  anchor_ns = nil, -- positions that must survive redraws
  mcp = nil, -- {root, harness}: the MCP this session wired; removed on stop
  typing_ms = 25,
  typing_cap_ms = 700,
  drip = nil, -- the write being typed right now
  applying = nil, -- buffer the plugin itself is changing right now
  interrupted = false,
}

local function log_event(kind, detail)
  util.append_line(
    S.dir .. "/events.log",
    string.format("%s\t%s\t%s", util.now(), kind, detail or "")
  )
end

-- ------------------------------------------------------------ agent notes

-- A short comment from the agent: what it is doing, or its whole answer.
-- Shown in the message area until something else is, and kept in
-- :messages so an answer can be read again.
local function flash_note(text)
  if not text or text == "" then
    return
  end
  S.last_note = { text = text, at = util.now() }
  api.nvim_echo({ { "agent: " .. text, "Comment" } }, true, {})
end

local function respond(seq, obj, echo)
  obj.seq = seq
  if echo then
    -- request id: lets the CLI match this response to ITS request and never
    -- confuse it with an older response file for the same seq
    obj.echo = echo
  end
  util.write_json(string.format("%s/resp-%06d.json", S.dir, seq), obj)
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

local function count_open_changes()
  local open = 0
  for _, ch in ipairs(S.changes) do
    if ch.open then
      open = open + 1
    end
  end
  return open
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
    revision = S.revision,
    nonce = S.nonce,
    last_seq = S.last_seq,
    buffers = buffers,
    caret = caret,
    interrupted = S.interrupted,
    note = S.last_note,
    limits = S.limits,
    typing_ms = S.typing_ms,
    typing_cap_ms = S.typing_cap_ms,
    notify_count = S.notify_count,
    requests_open = open,
    changes_open = count_open_changes(),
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
  return obj
end

local upsert_change -- forward declaration (needs the anchor helpers below)

-- One notification per typing burst, after the quiet window. The burst also
-- becomes (or merges into) an unhandled change the agent can read and close.
local function flush_notify()
  local p = S.pending_notify
  if not p then
    return
  end
  S.pending_notify = nil
  S.notify_deadline = nil
  local ch = upsert_change(p.buffer.nr, p.firstline, p.lastline, S.notify_count + 1)
  log_notification("human_edit", {
    buffer = p.buffer,
    firstline = p.firstline,
    lastline = p.lastline,
    change = ch and ch.id or nil,
  })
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

-- The text a :AgentType range marks. From visual mode ('<,'> matching the
-- range) it is the exact selection; any other range is whole lines. Never
-- read from old '< '> marks: a plain :AgentType must not pick those up.
local function range_selection(buf, range)
  if not range then
    return nil
  end
  local s = api.nvim_buf_get_mark(buf, "<")
  local e = api.nvim_buf_get_mark(buf, ">")
  if s[1] ~= range[1] or e[1] ~= range[2] then
    local n = api.nvim_buf_line_count(buf)
    local l1, l2 = math.max(1, math.min(range[1], n)), math.max(1, math.min(range[2], n))
    return { l1, 0, l2, #line_text(buf, l2), true }
  end
  return last_selection(buf)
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

-- A request is the human being EXPLICIT: :AgentType, with the marked text
-- (region) or, when nothing is marked, the line the cursor was on. Ordinary
-- typed comments need no marker: they surface as unhandled changes the agent
-- reads and judges.
local function new_request(buf, source, prompt, range)
  local sel = range_selection(buf, range)
  local cur = human_cursor(buf) or { 1, 0 }
  local req = {
    id = 0,
    source = source,
    prompt = prompt,
    buffer = buffer_obj(buf),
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
end

-- ------------------------------------------------------ unhandled changes

-- The human's fresh edits are UNHANDLED CHANGES: tinted in the gutter and
-- listed in changes.json until the agent processes them — a push that
-- replaces the changed text, or the explicit `handled` op. Handled state
-- is independent of what is saved on disk: :w never touches it.

-- Current 1-based [first, last] line range of a change's anchored region.
local function change_region(buf, ch)
  local lp, rp = mark_pos(buf, ch.left), mark_pos(buf, ch.right)
  if not lp or not rp then
    return nil
  end
  local n = api.nvim_buf_line_count(buf)
  local first = math.max(1, math.min(lp[1] + 1, n))
  local last = rp[2] == 0 and rp[1] or rp[1] + 1
  return first, math.max(first, math.min(last, n))
end

-- [from, to) byte offsets of a change's anchored region within `lines`.
local function change_offsets(buf, ch, lines)
  local lp, rp = mark_pos(buf, ch.left), mark_pos(buf, ch.right)
  if not lp or not rp then
    return nil
  end
  return ops.pos_to_offset(lines, lp[1], lp[2]), ops.pos_to_offset(lines, rp[1], rp[2])
end

local function unmark_change(ch)
  for _, id in ipairs(ch.marks or {}) do
    pcall(api.nvim_buf_del_extmark, ch.buf, S.human_ns, id)
  end
  ch.marks = {}
end

-- Tint every line of the change so the human SEES which of their edits the
-- agent has not processed yet (sign • per line + amber line highlight).
local function mark_change_lines(ch)
  unmark_change(ch)
  local first, last = change_region(ch.buf, ch)
  if not first then
    return
  end
  ch.marks = {}
  for row = first - 1, last - 1 do
    local id = api.nvim_buf_set_extmark(ch.buf, S.human_ns, row, 0, {
      end_row = row,
      end_col = 0,
      line_hl_group = "AgentTypePendingHuman",
      sign_text = "•",
      sign_hl_group = "AgentTypeSignPending",
      priority = 100,
    })
    if id then
      ch.marks[#ch.marks + 1] = id
    end
  end
end

local function close_change(ch)
  if not ch.open then
    return false
  end
  ch.open = false
  ch.handled_at = util.now()
  unmark_change(ch)
  return true
end

local function change_obj(ch)
  local first, last = change_region(ch.buf, ch)
  local o = {
    id = ch.id,
    buffer = ch.buffer,
    first = first or ch.first,
    last = last or ch.last,
    text = ch.text,
    open = ch.open,
    at = ch.at,
    revision = ch.revision,
  }
  if ch.handled_at then
    o.handled_at = ch.handled_at
  end
  return o
end

local function write_changes()
  local list = {}
  for _, ch in ipairs(S.changes) do
    list[#list + 1] = change_obj(ch)
  end
  -- an empty lua table would encode as {}; the agent expects a list
  local text = #list == 0 and "[]" or vim.json.encode(list)
  util.write_file(S.dir .. "/changes.json", text .. "\n")
end

-- One typing burst becomes one change. A burst that touches an unhandled
-- change of the same buffer merges into it (region extended, text re-read),
-- so typing in one place keeps a single open change instead of stacking.
upsert_change = function(buf, first, last, new_id)
  if not S.active or not S.buffers[buf] then
    return nil
  end
  first = math.max(1, first)
  last = math.max(first, last)
  local lines = lines_of(buf)
  local from = ops.pos_to_offset(lines, first - 1, 0)
  local to = ops.pos_to_offset(lines, last, 0)
  local target, drop = nil, {}
  local lo, hi = first, last
  for _, ch in ipairs(S.changes) do
    if ch.open and ch.buf == buf then
      local cf, cl = change_offsets(buf, ch, lines)
      if cf and cf < to and cl > from then
        if not target then
          target = ch
        else
          drop[#drop + 1] = ch
        end
        local f, l = change_region(buf, ch)
        if f then
          lo = math.min(lo, f)
          hi = math.max(hi, l)
        end
      end
    end
  end
  if target then
    for _, ch in ipairs(drop) do
      pcall(api.nvim_buf_del_extmark, buf, S.anchor_ns, ch.left)
      pcall(api.nvim_buf_del_extmark, buf, S.anchor_ns, ch.right)
      unmark_change(ch)
    end
    for i = #S.changes, 1, -1 do
      if vim.tbl_contains(drop, S.changes[i]) then
        table.remove(S.changes, i)
      end
    end
    pcall(api.nvim_buf_del_extmark, buf, S.anchor_ns, target.left)
    pcall(api.nvim_buf_del_extmark, buf, S.anchor_ns, target.right)
    unmark_change(target)
  else
    target = {
      id = new_id,
      buf = buf,
      buffer = buffer_obj(buf),
      open = true,
      marks = {},
      at = util.now(),
    }
    S.changes[#S.changes + 1] = target
    if #S.changes > 200 then
      table.remove(S.changes, 1)
    end
  end
  target.first = lo
  target.last = hi
  target.revision = S.revision
  local region = table.concat(api.nvim_buf_get_lines(buf, lo - 1, hi, false), "\n")
  if #region > S.limits.change_bytes then
    region = region:sub(1, S.limits.change_bytes) .. "...[truncated]"
  end
  target.text = region
  target.left = api.nvim_buf_set_extmark(buf, S.anchor_ns, lo - 1, 0, { right_gravity = false })
  target.right = api.nvim_buf_set_extmark(buf, S.anchor_ns, hi, 0, {})
  mark_change_lines(target)
  write_changes()
  write_state()
  return target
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

-- Apply an agent edit to `buf` without moving the human's view. nvim keeps
-- each window's cursor on its text, so lines the agent adds or removes
-- above it would push that text down or up the screen with every typed
-- piece. Scroll every window on `buf` by the same number of lines, so the
-- human's line stays on its screen row while the agent types elsewhere.
local function set_text_keeping_views(buf, sr, sc, er, ec, lines)
  local views = {}
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_get_buf(win) == buf then
      views[#views + 1] = {
        win = win,
        view = api.nvim_win_call(win, vim.fn.winsaveview),
      }
    end
  end
  local ok, err = pcall(api.nvim_buf_set_text, buf, sr, sc, er, ec, lines)
  if not ok then
    return false, err
  end
  local count = api.nvim_buf_line_count(buf)
  for _, v in ipairs(views) do
    if api.nvim_win_is_valid(v.win) then
      local lnum = api.nvim_win_get_cursor(v.win)[1]
      local shift = lnum - v.view.lnum
      if shift ~= 0 then
        local top = math.max(1, math.min(count, v.view.topline + shift))
        api.nvim_win_call(v.win, function()
          vim.fn.winrestview({ topline = top, topfill = v.view.topfill })
        end)
      end
    end
  end
  return true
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
  local ok, err = set_text_keeping_views(d.buf, p[1], p[2], p[1], p[2], lines)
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
  local ok =
    set_text_keeping_views(d.buf, lp[1], lp[2], rp[1], rp[2], ops.split_lines(d.expect .. keep))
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
  -- changes the agent demonstrably processed: their text was just replaced
  local handled_any = false
  for _, ch in ipairs(d.handles or {}) do
    if close_change(ch) then
      handled_any = true
    end
  end
  if handled_any then
    write_changes()
  end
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
  d.handles = d.handles or {}
  flash_note(d.note)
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

-- A write may carry a short note for the human; validate it once here.
local function check_note(args)
  if args.note == nil then
    return nil
  end
  if type(args.note) ~= "string" then
    return "bad_arg_note", "pass the note as text"
  end
  if #args.note > S.limits.note_bytes then
    return "too_large", "at most " .. S.limits.note_bytes .. " bytes per note"
  end
  return nil
end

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
  err, detail = check_note(args)
  if err then
    return nil, err, detail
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
  -- unhandled changes whose text this write replaces are handled by it
  local handles = {}
  for _, ch in ipairs(S.changes) do
    if ch.open and ch.buf == buf then
      local cf, cl = change_offsets(buf, ch, lines)
      if cf and cf < to and cl > from then
        handles[#handles + 1] = ch
      end
    end
  end
  local sp, ep = ops.offset_to_pos(lines, from), ops.offset_to_pos(lines, to)
  S.applying = buf
  local ok, werr = set_text_keeping_views(buf, sp[1], sp[2], ep[1], ep[2], { "" })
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
    handles = handles,
    note = args.note,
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
  local err, detail = check_note(args)
  if err then
    return nil, err, detail
  end
  local buf, err2, detail2 = resolve_buffer(args.buf)
  if not buf then
    return nil, err2, detail2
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
    handles = {},
    note = args.note,
  })
  return true
end

-- handled: the agent marks one change (or all) as processed. This is ledger
-- state, not a buffer write.
local function apply_handled(seq, echo, args)
  local err, detail = check_note(args)
  if err then
    return nil, err, detail
  end
  local marked = {}
  local closes = {}
  if args.all then
    for _, ch in ipairs(S.changes) do
      if ch.open then
        marked[#marked + 1] = ch
      end
    end
    for _, r in ipairs(S.requests) do
      if r.open then
        closes[#closes + 1] = r
      end
    end
  elseif type(args.request) == "number" then
    -- answering a request with only a note: close it, the buffer stays
    local r = find_request(args.request)
    if not r or not r.open then
      return nil, "no_such_request", "no open request with id " .. tostring(args.request)
    end
    closes[1] = r
  elseif type(args.id) == "number" then
    for _, ch in ipairs(S.changes) do
      if ch.id == args.id then
        if not ch.open then
          return nil, "no_such_change", "change " .. args.id .. " is already handled"
        end
        marked[#marked + 1] = ch
        break
      end
    end
    if #marked == 0 then
      return nil, "no_such_change", "no open change with id " .. tostring(args.id)
    end
  else
    return nil, "bad_arg_id", "pass a change id (see atm changes), a request id, or all"
  end
  for _, ch in ipairs(marked) do
    close_change(ch)
  end
  write_changes()
  for _, r in ipairs(closes) do
    r.open = false
    r.closed_at = util.now()
  end
  if #closes > 0 then
    write_requests()
  end
  local what = args.all and "everything open"
    or args.request and ("your request " .. args.request)
    or ("change " .. args.id)
  flash_note(args.note or ("handled " .. what))
  write_state()
  respond(
    seq,
    { ok = true, revision = S.revision, nonce = S.nonce, changes_open = count_open_changes() },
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
  if op == "handled" then
    return apply_handled(seq, echo, args)
  end
  return nil, "unknown_op", "ops are push, type and handled"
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
  if req.nonce ~= S.nonce then
    reject("stale_nonce", "the buffer changed since this request was prepared; re-read state")
    return true
  end
  S.last_seq = seq
  if req.op ~= "push" and req.op ~= "type" and req.op ~= "handled" then
    reject("unknown_op", "ops are push, type and handled")
    return true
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
  if not S.active or S.drip then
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
  write_snapshot(buf)
  write_state()
  redraw()
  log_event(
    "human_edit",
    string.format("buf=%d rev=%d lines %d-%d", buf, S.revision, firstline + 1, last_touched + 1)
  )
  schedule_notify(buf, firstline, math.max(lastline, new_lastline))
end

local function share_buffer(buf)
  if S.buffers[buf] or not is_shareable(buf) then
    return
  end
  S.buffers[buf] = true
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
  S.ticks[buf] = nil
  -- a closed buffer cannot be marked or acted on: its changes close silently
  local closed = false
  for _, ch in ipairs(S.changes) do
    if ch.buf == buf and ch.open then
      close_change(ch)
      closed = true
    end
  end
  if closed then
    write_changes()
  end
  if api.nvim_buf_is_valid(buf) then
    for _, ns in ipairs({ S.ns, S.human_ns, S.anchor_ns }) do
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
  S.limits.note_bytes = vim.g.agent_type_max_note or S.limits.note_bytes
  S.limits.change_bytes = vim.g.agent_type_max_change or S.limits.change_bytes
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
  local lines = {
    "# agent-type-with-me — live session",
    "",
    "The human is editing in nvim RIGHT NOW. You can read every open buffer",
    "and type into them with the tool below. Files on disk are NOT written;",
    "only the live buffers change (saving stays the human's job).",
    "",
    "- session:    " .. session_dir,
    "- tool:       " .. tool,
    "",
    "How to work here: LISTEN, judge, then act only when the human's change",
    "is clearly directed at you.",
    "",
    "  " .. tool .. " wait                                # block until they edit or ask",
    "  " .. tool .. " changes                             # what they changed, not yet handled",
    "  " .. tool .. " cat [BUFFER]                        # live text, unsaved edits included",
    "  " .. tool .. " buffers                             # the shared buffers",
    "  " .. tool .. " requests                            # what they marked and asked",
    "  " .. tool .. ' push --expect "<current text>" --text "<new text>" [--note "why"]',
    "  " .. tool .. ' type "more words "                  # keep typing where a push ended',
    "  " .. tool .. " handled --id N | --all             # mark a change processed",
    "",
    "- Comments have no fixed style: the human just types. Read each change",
    "  (atm changes, atm cat) and decide whether it asks something of you.",
    "  When it is clear, do exactly that and nothing more; when it is not,",
    "  keep listening instead of guessing. Reply by typing into the buffer,",
    "  like any other edit.",
    "- Every human change is unhandled until you act on it or mark it",
    "  (`atm handled`). A push that replaces the changed text handles it.",
    "- push replaces text: `--expect` must appear exactly once in the buffer,",
    "  or once inside the request you pass with --request ID. The old text",
    "  goes at once, the new text is typed live. With several buffers open,",
    "  add --buffer <nr> (the number shown by `buffers`). A short --note",
    "  (at most 80 chars) is flashed to the human while you write.",
    "- If a call fails, read its message: stale_text means the human edited",
    "  that text first; run cat and quote what is there now. interrupted_by_human",
    "  means they typed inside the text you were writing and it was undone.",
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

-- The MCP wiring this session owns, persisted in the session dir so a
-- session that crashed before its stop hands its cleanup to the next start.
local function save_mcp_record()
  local path = S.dir .. "/mcp.json"
  if S.mcp then
    util.write_json(path, S.mcp)
  else
    util.unlink(path)
  end
end

-- Remove the MCP entries this session wired. Never throws: a stop must
-- run to the end even when the CLI is gone or fails.
local function unwire_mcp(mcp)
  local cli = util.plugin_root() .. "/bin/atm"
  local ok, out =
    pcall(vim.fn.system, { cli, "uninstall-mcp", "--root", mcp.root, "--harness", mcp.harness })
  if not ok or vim.v.shell_error ~= 0 then
    vim.notify(
      "agent_type: uninstall-mcp failed in " .. mcp.root .. ": " .. vim.trim(tostring(out)),
      vim.log.levels.WARN
    )
  end
end

-- Is the agent-type server already wired for `harness` in `root`? Such
-- wiring was not made by this session, so the session must not remove it.
local function mcp_wired(root, harness)
  local function has_server(path, ...)
    if not uv.fs_stat(path) then
      return false
    end
    local node = util.read_json(path)
    for _, key in ipairs({ ... }) do
      if type(node) ~= "table" then
        return false
      end
      node = node[key]
    end
    return type(node) == "table" and node["agent-type"] ~= nil
  end
  if harness == "claude" then
    return has_server(root .. "/.mcp.json", "mcpServers")
  end
  return has_server(root .. "/.opencode/opencode.json", "mcp", "servers")
end

-- Register the MCP for `which` (claude, opencode or all) in `root`, until
-- the session stops. Wiring that was there before stays on stop.
local function register_mcp(root, which)
  -- the CLI of THIS plugin: it knows how to merge without clobbering
  local cli = util.plugin_root() .. "/bin/atm"
  -- wiring that was there before (a shell `atm install-mcp`, or one the
  -- user wrote) is not this session's to remove on stop; a crashed
  -- session's wiring was adopted at start (S.mcp) and stays owned
  local owned = {}
  for _, h in ipairs(which == "all" and { "claude", "opencode" } or { which }) do
    owned[h] = not mcp_wired(root, h)
  end
  if S.mcp and S.mcp.root == root then
    -- an earlier registration in this root stays owned
    for _, h in ipairs(S.mcp.harness == "all" and { "claude", "opencode" } or { S.mcp.harness }) do
      owned[h] = true
    end
  end
  local out = vim.fn.system({ cli, "install-mcp", "--root", root, "--harness", which })
  if vim.v.shell_error ~= 0 then
    vim.notify("agent_type: install-mcp failed: " .. vim.trim(out), vim.log.levels.ERROR)
    return false
  end
  if S.mcp and S.mcp.root ~= root then
    unwire_mcp(S.mcp)
  end
  local remove = (owned.claude and owned.opencode) and "all"
    or (owned.claude and "claude")
    or (owned.opencode and "opencode")
    or nil
  S.mcp = remove and { root = root, harness = remove } or nil
  save_mcp_record()
  vim.notify(
    "agent_type: mcp registered ("
      .. which
      .. ") in "
      .. root
      .. (remove and " until the session stops" or " (it was there before: kept on stop)")
  )
  return true
end

-- The MCP lives as long as the session. Already wired, or a .claude or
-- .opencode setup in the project: wire that without asking. Nothing found:
-- ask which setup to create. g:agent_type_mcp = claude|opencode|all picks
-- without asking; v:false never wires.
local function wire_mcp()
  local setting = vim.g.agent_type_mcp
  if setting == false or setting == 0 then
    return
  end
  local root = vim.g.agent_type_mcp_root or util.project_root(uv.cwd() or ".")
  -- absolute: the stop-time uninstall must hit the same dir after a :cd
  root = vim.fn.fnamemodify(root, ":p"):gsub("(.)/$", "%1")
  local which
  if setting == "claude" or setting == "opencode" or setting == "all" then
    which = setting
  else
    local claude = mcp_wired(root, "claude")
      or uv.fs_stat(root .. "/.claude")
      or uv.fs_stat(root .. "/.mcp.json")
    local opencode = mcp_wired(root, "opencode")
      or uv.fs_stat(root .. "/.opencode")
      or uv.fs_stat(root .. "/opencode.json")
      or uv.fs_stat(root .. "/opencode.jsonc")
    which = (claude and opencode) and "all" or (claude and "claude") or (opencode and "opencode")
  end
  if which then
    register_mcp(root, which)
    return
  end
  local labels = {
    claude = "claude code (.mcp.json)",
    opencode = "opencode (.opencode/opencode.json)",
    all = "both",
    none = "none: no MCP this session",
  }
  vim.ui.select({ "claude", "opencode", "all", "none" }, {
    prompt = "agent_type: no agent setup in " .. root .. ". Register the MCP for:",
    format_item = function(item)
      return labels[item]
    end,
  }, function(choice)
    if choice and choice ~= "none" and S.active then
      register_mcp(root, choice)
    end
  end)
end

function M.start(opts)
  opts = opts or {}
  if S.active then
    vim.notify("agent_type: session already active", vim.log.levels.WARN)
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
  S.caret = nil
  S.buffers = {}
  S.ticks = {}
  S.requests = {}
  S.changes = {}
  S.last_note = nil
  S.last_request_buf = nil
  S.pending_notify = nil
  S.notify_deadline = nil
  S.notify_count = 0
  S.started_at = util.now()
  S.interrupted = false
  S.drip = nil
  -- reentrant: wiring a crashed session left behind is ours to remove now
  local record = util.read_json(dir .. "/mcp.json")
  if
    type(record) == "table"
    and type(record.root) == "string"
    and (record.harness == "claude" or record.harness == "opencode" or record.harness == "all")
  then
    S.mcp = { root = record.root, harness = record.harness }
  else
    S.mcp = nil
    util.unlink(dir .. "/mcp.json")
  end
  rotate_nonce()
  util.write_file(dir .. "/notifications.jsonl", "")
  write_requests()
  write_changes()

  S.ns = api.nvim_create_namespace("agent_type")
  S.human_ns = api.nvim_create_namespace("agent_type_human")
  S.anchor_ns = api.nvim_create_namespace("agent_type_anchor")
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
  log_event("session_start", string.format("buffers=%d", shared))
  log_notification("session_start", { buffers = shared })
  vim.notify(
    string.format(
      "agent_type: live on %d buffer(s)\nagent briefing: %s/AGENT.md\nagent tool: %s",
      shared,
      session_dir,
      tool
    )
  )
  wire_mcp()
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
  -- the MCP lives as long as the session: unwire what the start wired
  if S.mcp then
    unwire_mcp(S.mcp)
    S.mcp = nil
    save_mcp_record()
  end
  local dir = S.dir
  S.active = false
  S.interrupted = false
  S.last_note = nil
  -- a stale briefing or buffer snapshot would mislead an agent
  util.unlink(dir .. "/AGENT.md")
  util.rmdir(dir .. "/buffers")
  log_notification("session_stop", { reason = reason or "ok" })
  log_event("session_stop", reason or "ok")
  util.write_json(dir .. "/state.json", {
    active = false,
    session = S.session,
    reason = reason or "ok",
    revision = S.revision,
    stopped_at = util.now(),
  })
  vim.notify("agent_type: stopped (" .. (reason or "ok") .. ")")
end

-- :'<,'>AgentType [prompt] — send the marked text (or, without a range, the
-- cursor line) to the agent. Starts the session when none is running.
function M.ask(prompt, range)
  if not S.active then
    if not M.start() then
      return false
    end
  end
  local buf = api.nvim_get_current_buf()
  if not S.buffers[buf] then
    vim.notify("agent_type: this buffer is not shared", vim.log.levels.WARN)
    return false
  end
  local req = new_request(buf, "command", prompt or "", range)
  announce_request(req)
  vim.notify(
    string.format("agent_type: request sent (%s)", req.region and "marked text" or "cursor line")
  )
  return true
end

function M.active()
  return S.active
end

-- Where the agent types next ({buf, lnum, col}), or nil. For the demo recorder.
function M.caret()
  return S.caret
end

return M
