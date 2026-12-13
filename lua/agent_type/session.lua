-- agent_type.session: the human<->agent collaboration state machine.
--
-- Files under the session dir ($ATM_DIR or
-- ${TMPDIR:-/tmp}/type-with-me/<project key>, see util.default_dir):
--   state.json           live state (buffers, revision, writing, ...)
--   buffers/<nr>.txt     exact snapshot of each shared buffer, unsaved edits too
--   req-<id>.json        what the agent asks for  {op, args}; answered in arrival order
--   resp-<id>.json       nvim's answer: ok, or an error the agent must handle
--   notifications.jsonl  feed of human events (debounced edits, asks, session)
--   changes.json         the human's changes, and whether the agent read them yet
--   events.log           audit log of every applied/rejected write
--
-- Text is the address. The agent never sends a position:
--   claim   {expect, buf?, change?, insert_after?}  anchor a region the agent
--           may write into (the interruption border); an `A` gutter shows it
--   push    {claim, expect, text, note?}  write inside ONE claimed region:
--           `expect` must occur exactly once inside the claim (empty expect
--           inserts at an insertion claim)
--   release {claim}                       give a claim back, unwritten
--   consume {id}                          take an ask in: delete that change
--           (the :AgentType prompt) WITHOUT editing its text
--   note    {note}                        a comment for the human, nothing typed
--   read    {changes: [{id, version}]}    the agent read these changes
--
-- The human's comments have no fixed style: every debounced human edit is a
-- CHANGE (changes.json), and a :'<,'>AgentType ask is a change carrying a
-- prompt. Its lines carry a dot in the gutter until the agent has read it —
-- the dots only say "not read yet", nothing has to be closed. The agent
-- judges for itself which changes are meant for it, consumes an ask it acts
-- on, and claims a region before writing into it.
--
-- While a write is being typed the claimed region's text must equal
-- prefix+typed+suffix. If the human types anywhere inside the claimed
-- region, the write stops and is undone, and the human's keystrokes stay; a
-- human edit inside a merely-claimed region loses the claim the same way.
-- Completed writes keep their `A` gutter sticky until the buffer is saved
-- or the human edits that region; in `approve` mode they wait as pending
-- until the human approves/undoes them with the cursor in the region.
--
-- The quoted text is the only check a write needs: if the human changed it
-- since the agent read it, the quote no longer matches (`stale_text`).

local util = require("agent_type.util")
local ops = require("agent_type.ops")

local api = vim.api
local uv = vim.uv or vim.loop

local M = {}

local S = {
  active = false,
  dir = nil,
  session = nil,
  revision = 0,
  mode = "auto", -- auto: writes apply | approve: writes wait to be settled
  buffers = {}, -- [bufnr] = true for every shared buffer
  ticks = {}, -- [bufnr] = changedtick right after the plugin's own change
  changes = {}, -- the human's buffer changes, oldest first
  regions = {}, -- claimed regions and completed writes (the `A` gutters)
  region_seq = 0,
  last_change_buf = nil, -- where the human last changed something
  last_note = nil, -- {text, at}: the last note flashed to the human
  limits = { push_bytes = 4000, note_bytes = 80, change_bytes = 4000 },
  claim_ttl_ms = 600000, -- an unwritten claim expires after 10 minutes
  turn_ttl_ms = 600000, -- an unused consume turn expires after 10 minutes
  require_turn = true, -- g:agent_type_require_turn=0 relaxes it (legacy scripts)
  poll_ms = 50,
  notify_debounce_ms = 400,
  notify_hard_cap_ms = 2000,
  keep_responses = 40,
  started_at = nil,
  notify_count = 0,
  pending = {}, -- [bufnr] = {buffer, firstline, lastline, deadline, timer}
  timer = nil,
  augroup = nil,
  ns = nil, -- transient drawing: the approve-mode hint only
  human_ns = nil, -- the dots on changes the agent has not read
  agent_ns = nil, -- the `A` region gutters (tracked per region)
  anchor_ns = nil, -- positions that must survive redraws
  mcp = nil, -- {root, harness}: the MCP this session wired; removed on stop
  typing_ms = 25,
  typing_cap_ms = 700,
  drip = nil, -- the write being typed right now
  applying = nil, -- buffer the plugin itself is changing right now
  interrupted = false,
}

local function log_event(kind, detail)
  if not S.dir then
    return
  end
  -- one event per line, three tab-separated fields: flatten controls in
  -- details that embed user text (prompts, buffer names)
  local clean = tostring(detail or ""):gsub("[%z\1-\31\127]", " ")
  util.append_line(S.dir .. "/events.log", string.format("%s\t%s\t%s", util.now(), kind, clean))
end

-- ------------------------------------------------------------ agent notes

-- Plugin messages never go through vim.notify: a short one is echoed on
-- the command line as a single non-wrapping line (a wrapped echo raises a
-- Press-ENTER prompt, which is modal and freezes polling mid-write), and a
-- long one opens a reusable scratchpad split at the bottom of the screen
-- without stealing focus. The full text is always journalled to events.log,
-- so truncation never loses it.
local pad = { buf = nil, win = nil, ns = nil }

local function pad_close()
  -- close every split showing the pad: :split can leave more than one
  if pad.buf and api.nvim_buf_is_valid(pad.buf) then
    for _, win in ipairs(api.nvim_list_wins()) do
      if
        api.nvim_win_is_valid(win)
        and api.nvim_win_get_buf(win) == pad.buf
        and api.nvim_win_get_config(win).relative == ""
      then
        pcall(api.nvim_win_close, win, true)
      end
    end
  end
  pad.win = nil
end

-- Longest prefix of `text` that fits in `budget` display cells.
local function display_truncate(text, budget)
  local out, used = {}, 0
  for _, ch in ipairs(util.utf8_chars(text)) do
    local w = vim.fn.strwidth(ch)
    if used + w > budget then
      break
    end
    out[#out + 1] = ch
    used = used + w
  end
  return table.concat(out)
end

local echo_pending, echo_scheduled = nil, false

local function echo_now(msg, hl)
  -- leave room for the prompt marker: a message wider than the screen
  -- wraps and asks for ENTER, freezing the session until dismissed
  local budget = math.max(8, vim.o.columns - 13)
  local text = msg:gsub("[%z\1-\31\127]", " ")
  if vim.fn.strdisplaywidth(text) > budget then
    text = display_truncate(text, budget - 1) .. "…"
  end
  pcall(api.nvim_echo, { { text, hl } }, false, {})
end

-- Coalesce same-tick messages: two nvim_echo calls before a redraw stack in
-- the message area and raise Press-ENTER (the one modal prompt the plugin
-- must never cause). Only the newest is shown; events.log keeps them all.
local function echo_line(msg, hl)
  echo_pending = { msg, hl }
  if echo_scheduled then
    return
  end
  echo_scheduled = true
  vim.schedule(function()
    echo_scheduled = false
    local e = echo_pending
    echo_pending = nil
    if e then
      echo_now(e[1], e[2])
    end
  end)
end

local function pad_show(msg, hl)
  -- keep newlines (one line per row) but flatten every other control char
  msg = msg:gsub("[%z\1-\9\11-\31\127]", " ")
  local lines = vim.split(msg, "\n", { plain = true })
  if not pad.buf or not api.nvim_buf_is_valid(pad.buf) then
    pad.buf = api.nvim_create_buf(false, true)
    pcall(api.nvim_buf_set_name, pad.buf, "agent_type://messages")
  end
  pad.ns = pad.ns or api.nvim_create_namespace("agent_type_messages")
  pcall(api.nvim_set_option_value, "modifiable", true, { buf = pad.buf })
  pcall(api.nvim_buf_set_lines, pad.buf, 0, -1, false, lines)
  pcall(api.nvim_buf_clear_namespace, pad.buf, pad.ns, 0, -1)
  for row = 0, #lines - 1 do
    pcall(api.nvim_buf_set_extmark, pad.buf, pad.ns, row, 0, {
      end_row = row,
      end_col = #lines[row + 1],
      hl_group = hl,
      priority = 300,
    })
  end
  pcall(api.nvim_set_option_value, "modifiable", false, { buf = pad.buf })
  -- height in SCREEN rows: a long logical line wraps over several
  local cols = math.max(1, vim.o.columns - 1)
  local wrapped = 0
  for _, line in ipairs(lines) do
    wrapped = wrapped + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / cols))
  end
  vim.keymap.set("n", "q", pad_close, { buffer = pad.buf, desc = "close agent messages" })
  vim.keymap.set("n", "<Esc>", pad_close, { buffer = pad.buf, desc = "close agent messages" })
  if vim.o.lines < 10 then
    echo_line(msg, hl) -- a split would leave no usable editing window
    return
  end
  local height = math.max(1, math.min(wrapped, 8, vim.o.lines - 4))
  -- adopt any split already showing the pad (:split duplicates it)
  local win = nil
  if pad.win and api.nvim_win_is_valid(pad.win) and api.nvim_win_get_buf(pad.win) == pad.buf then
    win = pad.win
  else
    for _, w in ipairs(api.nvim_list_wins()) do
      if api.nvim_win_get_buf(w) == pad.buf and api.nvim_win_get_config(w).relative == "" then
        win = w
        break
      end
    end
    pad.win = win
  end
  if win then
    pcall(api.nvim_win_set_height, win, height)
    return
  end
  local ok, new_win =
    pcall(api.nvim_open_win, pad.buf, false, { split = "below", win = 0, height = height })
  if not ok then
    echo_line(msg, hl)
    return
  end
  pad.win = new_win
  pcall(api.nvim_set_option_value, "number", false, { win = new_win })
  pcall(api.nvim_set_option_value, "relativenumber", false, { win = new_win })
  pcall(api.nvim_set_option_value, "foldcolumn", "0", { win = new_win })
end

local function notify(msg, level)
  local hl = "Comment"
  if level == vim.log.levels.WARN then
    hl = "WarningMsg"
  elseif level == vim.log.levels.ERROR then
    hl = "ErrorMsg"
  end
  msg = tostring(msg)
  log_event("message", msg)
  if vim.fn.strdisplaywidth((msg:gsub("[\n\r]", " "))) < 80 then
    echo_line(msg, hl)
  else
    pad_show(msg, hl)
  end
end

local function flash_note(text)
  if not text or text == "" then
    return
  end
  S.last_note = { text = text, at = util.now() }
  notify("agent: " .. text, vim.log.levels.INFO)
end

local function respond(id, obj)
  util.write_json(string.format("%s/resp-%s.json", S.dir, id), obj)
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
  if not api.nvim_buf_is_valid(buf) or not api.nvim_buf_is_loaded(buf) then
    return false
  end
  if api.nvim_get_option_value("buftype", { buf = buf }) ~= "" then
    return false
  end
  return api.nvim_get_option_value("buflisted", { buf = buf })
end

local function buffer_obj(buf)
  if not api.nvim_buf_is_valid(buf) then
    -- a wiped buffer whose unshare is deferred: never throw out of a
    -- state publish over a handle that no longer exists
    return { nr = buf, name = "", bufname = "", modified = false, lines = 0 }
  end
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

-- A lock/state pid is only believable as a positive integer (a float
-- like 1.5 would truncate to pid 1 in uv.kill; garbage reads as nil).
local function lock_pid_of(rec)
  local p = type(rec) == "table" and tonumber(rec.pid)
  if p and p % 1 == 0 and p > 0 and p < 2147483648 then
    return p
  end
  return nil
end

-- True when another session owns the dir now: this session was superseded
-- and must stop publishing into the shared dir. The lock pid decides when
-- readable; when it is missing/garbage, state.json's session token does
-- (a successor that took over and then stopped cleanly leaves
-- active=false state under ITS token — resurrecting ours would serve
-- requests in a dir someone deliberately ended).
local function owner_foreign()
  if not S.owner_path then
    return false
  end
  local pid = lock_pid_of(util.read_json(S.owner_path))
  if pid then
    return pid ~= vim.fn.getpid()
  end
  if S.dir and S.session then
    local st = util.read_json(S.dir .. "/state.json")
    if type(st) == "table" and type(st.session) == "string" and st.session ~= S.session then
      return true
    end
  end
  return false
end

local function pid_alive(p)
  if not p then
    return false
  end
  local kok, kres, kerr = pcall(uv.kill, p, 0)
  return kok and (kres == true or kres == 0 or kerr == "EPERM")
end

-- Stand down once: stop this (superseded) session on the next main-loop
-- turn, epoch-guarded so a stop+restart in between is never killed by a
-- stale closure.
local function schedule_stand_down(why)
  if S.superseded then
    return
  end
  S.superseded = true
  log_event("superseded", why)
  local epoch = S.session
  vim.schedule(function()
    if S.active and S.session == epoch then
      M.stop("superseded")
    end
  end)
end

local function write_snapshot(buf)
  if not S.dir or not api.nvim_buf_is_valid(buf) or owner_foreign() then
    return
  end
  -- recreate on every write: a co-owner's stop (or external rm) may have
  -- removed the dir under a surviving session — snapshots must self-heal
  pcall(uv.fs_mkdir, S.dir .. "/buffers", 448)
  local data = table.concat(lines_of(buf), "\n")
  if owner_foreign() then
    return -- re-checked after building: never rename over a successor's snapshot
  end
  util.write_file(S.dir .. "/buffers/" .. buf .. ".txt", data)
end

local function count_unread_changes()
  local unread = 0
  for _, ch in ipairs(S.changes) do
    if ch.unread then
      unread = unread + 1
    end
  end
  return unread
end

-- ------------------------------------------------------------------ turns
-- A turn is the permit to claim/note, opened by consuming an input: either
-- explicitly (atm consume) or automatically when the human sends
-- :AgentType <prompt> (the prompt counts as consumed even though it is not
-- buffer text). One turn is open at a time; claims/notes are only accepted
-- inside it, and a new consume requires the open turn to be satisfied
-- (at least one claim or one note). `atm wait` closes the turn (end of step).

local function turn_fulfilled(t)
  return t ~= nil and (t.claims > 0 or t.noted)
end

local function turn_obj(t)
  if not t then
    return nil
  end
  return {
    id = t.id,
    source = t.source,
    change = t.change,
    buffer = t.buffer,
    prompt = t.prompt,
    first = t.first,
    last = t.last,
    at = t.at,
    claims = t.claims,
    noted = t.noted,
    fulfilled = turn_fulfilled(t),
  }
end

local function clear_turn_marks()
  local t = S.turn
  if not t then
    return
  end
  -- delete by buffer identity: a wiped buffer's number may be reused, and
  -- old extmark ids could name unrelated marks in the new buffer
  if t.marks and t.buf and api.nvim_buf_is_valid(t.buf) then
    for _, mid in ipairs(t.marks) do
      pcall(api.nvim_buf_del_extmark, t.buf, S.human_ns, mid)
    end
  end
  t.marks = {}
end

-- The "agent got it, is deciding" mark: a distinct sign on the turn's lines
-- until its first claim or note.
local function mark_turn()
  local t = S.turn
  if not t or turn_fulfilled(t) then
    return
  end
  local buf = t.buf
  if not buf or not api.nvim_buf_is_valid(buf) then
    return
  end
  t.marks = t.marks or {}
  for row = (t.first or 1) - 1, (t.last or t.first or 1) - 1 do
    local ok, mid = pcall(api.nvim_buf_set_extmark, buf, S.human_ns, row, 0, {
      end_row = row,
      end_col = 0,
      sign_text = "…",
      sign_hl_group = "AgentTypeSignProcessing",
      priority = 105,
    })
    if ok then
      t.marks[#t.marks + 1] = mid
    end
  end
end

local function open_turn(source, ch, prompt)
  S.turn_seq = (S.turn_seq or 0) + 1
  S.turn = {
    id = S.turn_seq,
    source = source,
    change = ch and ch.id or nil,
    buf = ch and ch.buf or api.nvim_get_current_buf(),
    buffer = ch and ch.buffer or buffer_obj(api.nvim_get_current_buf()),
    prompt = prompt,
    first = ch and ch.first or nil,
    last = ch and ch.last or nil,
    at = util.now(),
    opened_ms = uv.now(),
    claims = 0,
    noted = false,
    marks = {},
  }
  mark_turn()
  return S.turn
end

local function close_turn()
  clear_turn_marks()
  S.turn = nil
end

-- Claims and notes live inside a turn: without one there is nothing the
-- agent was asked to act on.
local function demand_turn()
  if not S.turn then
    if S.require_turn == false then
      -- relaxed mode (legacy scripts/tests): an unrecorded permit
      return { claims = 0, noted = false, marks = {} }
    end
    return nil,
      "consume_required",
      "consume the human's input first (atm consume --id N; "
        .. "a :AgentType prompt opens a turn by itself)"
  end
  return S.turn
end

local region_obj -- forward declaration (region helpers live below, with drawing)
local decide_pending -- forward declaration (defined with approve/undo, used by on_lines)

local function state_obj()
  local buffers = {}
  for _, buf in ipairs(shared_buffers()) do
    buffers[#buffers + 1] = buffer_obj(buf)
  end
  local regions = {}
  local claimed, pending = 0, 0
  for _, region in ipairs(S.regions) do
    regions[#regions + 1] = region_obj(region)
    if region.status == "claimed" then
      claimed = claimed + 1
    elseif region.status == "pending" then
      pending = pending + 1
    end
  end
  return {
    active = true,
    protocol = 3,
    session = S.session,
    pid = vim.fn.getpid(),
    mode = S.mode,
    revision = S.revision,
    writing = S.drip ~= nil, -- the agent is typing: reads wait for it
    buffers = buffers,
    regions = regions,
    claims_open = claimed,
    edits_pending = pending,
    interrupted = S.interrupted,
    note = S.last_note,
    turn = turn_obj(S.turn),
    limits = S.limits,
    typing_ms = S.typing_ms,
    typing_cap_ms = S.typing_cap_ms,
    notify_count = S.notify_count,
    changes_unread = count_unread_changes(),
    started_at = S.started_at,
    updated_at = util.now(),
  }
end

local function write_state()
  if not S.dir then
    return
  end
  -- never publish over a successor (see owner_foreign); re-checked after
  -- building the payload, immediately before the rename lands
  if owner_foreign() then
    return
  end
  local obj = state_obj()
  if owner_foreign() then
    return
  end
  util.write_json(S.dir .. "/state.json", obj)
end

-- ------------------------------------------------------- human notifications

local function log_notification(kind, obj)
  S.notify_count = S.notify_count + 1
  obj = obj or {}
  obj.n = S.notify_count
  obj.kind = kind
  obj.at = util.now()
  obj.revision = S.revision
  if not S.dir or owner_foreign() then
    return obj -- superseded: the survivor owns the shared feed now
  end
  local line = vim.json.encode(obj)
  if owner_foreign() then
    return obj -- re-checked immediately before appending
  end
  util.append_line(S.dir .. "/notifications.jsonl", line)
  return obj
end

local upsert_change -- forward declaration (needs the anchor helpers below)

-- Anchor marks for a typing burst: they follow the text through agent edits,
-- so the change announced at flush time names the lines the human really
-- touched (raw line numbers go stale while the agent writes).
local function pending_marks_drop(p)
  if p.left then
    pcall(api.nvim_buf_del_extmark, p.buffer.nr, S.anchor_ns, p.left)
    p.left = nil
  end
  if p.right then
    pcall(api.nvim_buf_del_extmark, p.buffer.nr, S.anchor_ns, p.right)
    p.right = nil
  end
end

-- One notification per typing burst, after the quiet window, per buffer:
-- a burst in one buffer never swallows a concurrent burst in another.
-- The burst also becomes (or merges into) a change the agent has not read.
local function flush_notify(buf)
  local p = S.pending[buf]
  if not p then
    return
  end
  if S.drip and S.drip.buf == buf and S.drip.stopping then
    -- the write's verdict is still pending (decide_stop may be deferring
    -- for insert mode): flushing now would freeze partial agent text
    -- into the change; re-arm briefly and flush the settled text instead
    if not p.timer then
      p.timer = uv.new_timer()
    end
    p.timer:stop()
    p.timer:start(
      100,
      0,
      vim.schedule_wrap(function()
        flush_notify(buf)
      end)
    )
    return
  end
  S.pending[buf] = nil
  if p.timer then
    p.timer:stop()
    p.timer:close()
    p.timer = nil
  end
  if not api.nvim_buf_is_valid(buf) or not api.nvim_buf_is_loaded(buf) then
    return -- burst belonged to a buffer that is gone/unloaded: no change to announce
  end
  -- the burst's lines may have moved under agent writes since the last
  -- keystroke: the anchored range is the truth, the raw numbers a fallback
  local firstline, lastline = p.firstline, p.lastline
  if p.left and p.right then
    local lok, lp = pcall(api.nvim_buf_get_extmark_by_id, buf, S.anchor_ns, p.left, {})
    local rok, rp = pcall(api.nvim_buf_get_extmark_by_id, buf, S.anchor_ns, p.right, {})
    if lok and rok and type(lp) == "table" and type(rp) == "table" and lp[1] and rp[1] then
      firstline = lp[1] + 1
      lastline = rp[1] + 1
    end
  end
  pending_marks_drop(p)
  local ok, ch = pcall(upsert_change, p.buffer.nr, firstline, lastline)
  if not ok then
    -- never modal-block the human over bookkeeping: log and move on
    log_event("flush_error", tostring(ch))
    return
  end
  log_notification("human_edit", {
    buffer = p.buffer,
    firstline = firstline,
    lastline = lastline,
    change = ch and ch.id or nil,
  })
end

local function flush_all_pending()
  for buf in pairs(S.pending) do
    flush_notify(buf)
  end
end

-- Discard a buffer's unannounced typing burst without flushing it: after a
-- reload/close the burst's line numbers refer to text that no longer
-- exists, and flushing would invent a phantom change from the new content.
local function drop_pending(buf)
  local p = S.pending[buf]
  if not p then
    return
  end
  S.pending[buf] = nil
  if p.timer then
    p.timer:stop()
    p.timer:close()
    p.timer = nil
  end
  pending_marks_drop(p)
end

-- Typing bursts are announced once, after a short quiet window.
local function schedule_notify(buf, firstline, lastline)
  local p = S.pending[buf]
  if p then
    p.firstline = math.min(p.firstline, firstline + 1)
    p.lastline = math.max(p.lastline, lastline)
  else
    p = {
      buffer = buffer_obj(buf),
      firstline = firstline + 1,
      lastline = lastline,
      deadline = uv.now() + S.notify_hard_cap_ms,
    }
    S.pending[buf] = p
  end
  -- re-anchor on every update: the merge above used current coordinates
  pending_marks_drop(p)
  do
    local endline = api.nvim_buf_get_lines(buf, p.lastline - 1, p.lastline, false)[1] or ""
    local lok, left = pcall(
      api.nvim_buf_set_extmark,
      buf,
      S.anchor_ns,
      p.firstline - 1,
      0,
      { right_gravity = false }
    )
    local rok, right = pcall(
      api.nvim_buf_set_extmark,
      buf,
      S.anchor_ns,
      p.lastline - 1,
      #endline,
      { right_gravity = false }
    )
    if lok and rok then
      p.left, p.right = left, right
    end
  end
  if uv.now() >= p.deadline - S.notify_debounce_ms then
    flush_notify(buf)
    return
  end
  if p.timer then
    p.timer:stop()
  else
    p.timer = uv.new_timer()
  end
  p.timer:start(
    S.notify_debounce_ms,
    0,
    vim.schedule_wrap(function()
      flush_notify(buf)
    end)
  )
end

-- ------------------------------------------------------------ anchors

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

-- ------------------------------------------------------ the human's changes

-- The human's fresh edits are CHANGES, listed in changes.json. Until the
-- agent has read one, its lines carry a dot in the gutter: the human sees
-- what the agent has not seen yet. Saving (:w) never touches this.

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

-- Dot every line of the change so the human SEES which of their edits the
-- agent has not read yet (sign • per line + amber line highlight).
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

local function mark_read(ch)
  if not ch.unread then
    return false
  end
  ch.unread = false
  ch.read_at = util.now()
  unmark_change(ch)
  return true
end

-- The change text still on offer: parts the agent already consumed are
-- taken out (the buffer keeps them; only the ledger forgets them).
local function visible_change_text(ch)
  local text = ch.text or ""
  for _, part in ipairs(ch.consumed or {}) do
    local i = text:find(part, 1, true)
    if i then
      text = text:sub(1, i - 1) .. text:sub(i + #part)
    end
  end
  return text
end

local function change_obj(ch)
  local first, last = change_region(ch.buf, ch)
  local o = {
    id = ch.id,
    buffer = ch.buffer,
    first = first or ch.first,
    last = last or ch.last,
    text = visible_change_text(ch),
    prompt = ch.prompt,
    unread = ch.unread,
    version = ch.version,
    at = ch.at,
  }
  if ch.read_at then
    o.read_at = ch.read_at
  end
  if ch.consumed or ch.consumed_all then
    o.consumed = true
  end
  return o
end

local function write_changes()
  if not S.dir or owner_foreign() then
    return
  end
  local list = {}
  for _, ch in ipairs(S.changes) do
    list[#list + 1] = change_obj(ch)
  end
  -- an empty lua table would encode as {}; the agent expects a list
  local text = #list == 0 and "[]" or vim.json.encode(list)
  if owner_foreign() then
    return
  end
  util.write_file(S.dir .. "/changes.json", text .. "\n")
end

-- One typing burst becomes one change. A burst that touches an unread
-- change of the same buffer merges into it (region extended, text re-read,
-- version bumped), so typing in one place keeps a single change.
upsert_change = function(buf, first, last)
  if not S.active or not S.buffers[buf] then
    return nil
  end
  first = math.max(1, first)
  last = math.max(first, last)
  local lines = lines_of(buf)
  -- the burst was recorded against an earlier buffer shape: clamp to now
  first = math.min(first, math.max(1, #lines))
  last = math.min(last, math.max(first, #lines))
  local from = ops.pos_to_offset(lines, first - 1, 0)
  local to = ops.pos_to_offset(lines, last, 0)
  local target, drop = nil, {}
  local lo, hi = first, last
  for _, ch in ipairs(S.changes) do
    if ch.unread and ch.buf == buf then
      local cf, cl = change_offsets(buf, ch, lines)
      -- a change whose lines were deleted collapses to a point: it still
      -- overlaps a burst covering that point, or it would live forever
      local overlaps = cf and ((cf < to and cl > from) or (cf == cl and cf >= from and cf < to))
      if overlaps then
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
      -- a merged-away change keeps its :AgentType prompt on the target
      if ch.prompt then
        target.prompt = target.prompt and (target.prompt .. "\n" .. ch.prompt) or ch.prompt
      end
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
    S.change_seq = (S.change_seq or 0) + 1
    target = {
      id = S.change_seq,
      buf = buf,
      buffer = buffer_obj(buf),
      unread = true,
      version = 0,
      marks = {},
      at = util.now(),
    }
    S.changes[#S.changes + 1] = target
    while #S.changes > 200 do
      -- evict the oldest read change first, then the oldest unread without
      -- a prompt, and only then a prompted one; an unread eviction is never
      -- silent (the agent may be waiting on exactly that change)
      local idx = nil
      for pass = 1, 3 do
        for i, ch in ipairs(S.changes) do
          local ok = (pass == 1 and not ch.unread)
            or (pass == 2 and ch.unread and not ch.prompt)
            or (pass == 3)
          if ok then
            idx = i
            break
          end
        end
        if idx then
          break
        end
      end
      local old = table.remove(S.changes, idx or 1)
      if old.unread then
        log_notification(
          "change_dropped",
          { change = old.id, buffer = old.buffer, reason = "evicted" }
        )
      end
      unmark_change(old)
      pcall(api.nvim_buf_del_extmark, old.buf, S.anchor_ns, old.left)
      pcall(api.nvim_buf_del_extmark, old.buf, S.anchor_ns, old.right)
    end
  end
  target.first = lo
  target.last = hi
  target.version = target.version + 1
  target.at = util.now()
  S.last_change_buf = buf
  local region = table.concat(api.nvim_buf_get_lines(buf, lo - 1, hi, false), "\n")
  if #region > S.limits.change_bytes then
    region = util.truncate_bytes(region, S.limits.change_bytes) .. "...[truncated]"
  end
  target.text = region
  -- gravity swapped (left true, right false): typing at either border of
  -- the region is outside it, so successive-line edits stay separate changes
  target.left = api.nvim_buf_set_extmark(buf, S.anchor_ns, lo - 1, 0, { right_gravity = true })
  target.right = api.nvim_buf_set_extmark(buf, S.anchor_ns, hi, 0, { right_gravity = false })
  mark_change_lines(target)
  write_changes()
  write_state()
  return target
end

-- ------------------------------------------------------------ claimed regions

-- A region is one anchored stretch of a buffer the agent claimed (or has
-- written into). It is drawn with an `A` sign on every line of its anchored
-- span, in S.agent_ns, with mark ids tracked on the region itself — nothing
-- is derived from snapshot coordinates, so the gutter follows edits and
-- stays put (sticky) until save or a human edit inside the region.

local set_text_keeping_views -- forward declaration (defined with the writes)

local function find_region(id)
  for _, region in ipairs(S.regions) do
    if region.id == id then
      return region
    end
  end
  return nil
end

-- Current 1-based [first, last] line range of a region's anchored span.
local function region_range(region)
  local lp, rp = mark_pos(region.buf, region.left), mark_pos(region.buf, region.right)
  if not lp or not rp then
    return nil
  end
  local n = api.nvim_buf_line_count(region.buf)
  local first = math.max(1, math.min(lp[1] + 1, n))
  local last = rp[2] == 0 and math.max(first, rp[1]) or math.min(rp[1] + 1, n)
  return first, math.max(first, last)
end

-- [from, to) byte offsets of a region's anchored span within `lines`.
local function region_offsets(region, lines)
  local lp, rp = mark_pos(region.buf, region.left), mark_pos(region.buf, region.right)
  if not lp or not rp then
    return nil
  end
  return ops.pos_to_offset(lines, lp[1], lp[2]), ops.pos_to_offset(lines, rp[1], rp[2])
end

-- Current text between a region's claim anchors, or nil when an anchor died.
local function region_text(region)
  local lp, rp = mark_pos(region.buf, region.left), mark_pos(region.buf, region.right)
  if not lp or not rp then
    return nil
  end
  return ops.range_text(lines_of(region.buf), lp, rp)
end

local function unmark_region(region)
  for _, id in ipairs(region.marks or {}) do
    pcall(api.nvim_buf_del_extmark, region.buf, S.agent_ns, id)
  end
  region.marks = {}
end

local REGION_STYLE = {
  claimed = { sign = "AgentTypeSignAgent" },
  editing = { sign = "AgentTypeSignBlock", line = "AgentTypeRegion" },
  pending = { sign = "AgentTypeSignApprove", line = "AgentTypeRegionApprove" },
  -- settled text is ordinary buffer text: no gutter mark (the region stays
  -- tracked invisibly so :AgentTypeUndo can still reach it by cursor)
  sticky = {},
  interrupted = { sign = "AgentTypeSignInterrupted", line = "AgentTypeInterruptedRegion" },
}

local function mark_region(region)
  unmark_region(region)
  if not S.active or not api.nvim_buf_is_valid(region.buf) then
    return
  end
  local first, last = region_range(region)
  if not first then
    return
  end
  local style = REGION_STYLE[region.status] or REGION_STYLE.claimed
  region.marks = {}
  -- priority 90 sits below the unread dot (100) so unseen edits win the
  -- sign slot; an interrupted or awaiting-approval region outranks it
  local priority = (region.status == "interrupted" or region.status == "pending") and 110 or 90
  if not style.sign and not style.line then
    return -- nothing to draw (settled text)
  end
  for row = first - 1, last - 1 do
    local opts = {
      end_row = row,
      end_col = 0,
      priority = priority,
    }
    if style.sign then
      opts.sign_text = "A"
      opts.sign_hl_group = style.sign
    end
    if style.line then
      opts.line_hl_group = style.line
    end
    local id = api.nvim_buf_set_extmark(region.buf, S.agent_ns, row, 0, opts)
    if id then
      region.marks[#region.marks + 1] = id
    end
  end
end

local function remove_region(region)
  unmark_region(region)
  for _, id in ipairs({ region.left, region.right, region.drip_left, region.drip_right }) do
    if id then
      pcall(api.nvim_buf_del_extmark, region.buf, S.anchor_ns, id)
    end
  end
  for i = #S.regions, 1, -1 do
    if S.regions[i] == region then
      table.remove(S.regions, i)
      break
    end
  end
  -- the global interrupted flag lives only while an interrupted region (or
  -- a stopping drip) remains to explain it
  local any_interrupted = S.drip ~= nil and S.drip.stopping == true
  for _, r in ipairs(S.regions) do
    if r.status == "interrupted" then
      any_interrupted = true
      break
    end
  end
  S.interrupted = any_interrupted
end

region_obj = function(region)
  local first, last = region_range(region)
  local text = region_text(region)
  if text and #text > S.limits.change_bytes then
    text = util.truncate_bytes(text, S.limits.change_bytes) .. "...[truncated]"
  end
  return {
    id = region.id,
    buffer = region.buffer,
    kind = region.kind,
    status = region.status,
    first = first,
    last = last,
    text = text,
    at = region.created_at,
  }
end

-- Undo one completed write (pending/sticky): restore the text it replaced,
-- keeping whatever the human net-typed inside it meanwhile.
local function undo_region_edit(region)
  if not region or not api.nvim_buf_is_valid(region.buf) then
    return false
  end
  local lp = mark_pos(region.buf, region.drip_left or region.left)
  local rp = mark_pos(region.buf, region.drip_right or region.right)
  if not lp or not rp then
    return false
  end
  local current = ops.range_text(lines_of(region.buf), lp, rp)
  local keep = util.human_insertions(region.typed or "", current)
  S.applying = region.buf
  local ok = set_text_keeping_views(
    region.buf,
    lp[1],
    lp[2],
    rp[1],
    rp[2],
    ops.split_lines((region.expect or "") .. keep)
  )
  S.applying = nil
  if not ok then
    return false
  end
  S.ticks[region.buf] = api.nvim_buf_get_changedtick(region.buf)
  return true
end

-- The region under the human cursor in `buf`, restricted to `wanted`
-- statuses: the SMALLEST one that contains the cursor wins (an insert
-- region can cover the same line as a pending edit), so the command and
-- the hint always agree on which area "the cursor is inside right now".
-- A zero-width region (a deletion) counts the whole line as its territory.
local function region_at_cursor(buf, wanted)
  if api.nvim_get_current_buf() ~= buf then
    return nil
  end
  local cur = api.nvim_win_get_cursor(0)
  local row, col = cur[1] - 1, cur[2]
  local best, best_span
  for _, region in ipairs(S.regions) do
    if region.buf == buf and (not wanted or wanted[region.status]) then
      local lp, rp = mark_pos(buf, region.left), mark_pos(buf, region.right)
      if lp and rp then
        local inside
        if lp[1] == rp[1] and lp[2] == rp[2] then
          inside = row == lp[1]
        else
          inside = (row > lp[1] or (row == lp[1] and col >= lp[2]))
            and (row < rp[1] or (row == rp[1] and col <= rp[2]))
        end
        if inside then
          local span = (rp[1] - lp[1]) * 1000000 + (rp[2] - lp[2])
          if not best or span < best_span then
            best, best_span = region, span
          end
        end
      end
    end
  end
  return best
end

-- While the cursor sits in a pending (approve-mode) region, say so in place.
local function update_hint()
  if not S.active then
    return
  end
  local buf = api.nvim_get_current_buf()
  if not S.buffers[buf] then
    return
  end
  pcall(api.nvim_buf_clear_namespace, buf, S.ns, 0, -1)
  local region = region_at_cursor(buf, { pending = true })
  if region then
    local lp = mark_pos(buf, region.left)
    local rp = mark_pos(buf, region.right)
    if lp and rp then
      -- Placement by available space (display widths, not bytes): the full
      -- right-aligned hint only when the region's first line leaves room
      -- for it at the window's right edge; otherwise a short end-of-line
      -- hint at the region end (a too-wide right-aligned hint is dropped
      -- entirely by nvim, and one over a far-right region would cover the
      -- text being approved).
      local width = api.nvim_win_get_width(0)
      local first_line = api.nvim_buf_get_lines(buf, lp[1], lp[1] + 1, false)[1] or ""
      local full_text = " agent edit pending: :AgentTypeApprove / :AgentTypeUndo "
      local full = vim.fn.strdisplaywidth(first_line) + vim.fn.strdisplaywidth(full_text) + 6
        <= width
      if full then
        pcall(api.nvim_buf_set_extmark, buf, S.ns, lp[1], lp[2], {
          virt_text = { { full_text, "Comment" } },
          virt_text_pos = "right_align",
          priority = 300,
        })
      else
        -- own line below the region's last line: never covers pending text;
        -- at narrow widths drop the UndoEdit half so the primary command
        -- stays whole instead of truncating mid-word
        local row = rp[2] == 0 and rp[1] > lp[1] and (rp[1] - 1) or rp[1]
        local short_text = width >= 52 and " @pending: :AgentTypeApprove / :AgentTypeUndo"
          or " @pending: :AgentTypeApprove"
        pcall(api.nvim_buf_set_extmark, buf, S.ns, row, 0, {
          -- virt_lines is a list of LINES, each a list of {text, hl} chunks
          virt_lines = { { { short_text, "Comment" } } },
          priority = 300,
        })
      end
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
  for _, region in ipairs(S.regions) do
    mark_region(region)
  end
  update_hint()
end

-- ------------------------------------------------------------ agent writes

-- Which buffer a write goes to: the one named by the agent, else the only
-- shared buffer, else the one the human changed last.
local function resolve_buffer(arg)
  if arg ~= nil then
    if type(arg) ~= "number" or not S.buffers[arg] then
      return nil, "no_such_buffer", "pass the number shown by atm buffers"
    end
    return arg
  end
  local shared = shared_buffers()
  if #shared == 1 then
    return shared[1]
  end
  if S.last_change_buf and S.buffers[S.last_change_buf] then
    return S.last_change_buf
  end
  return nil, "buffer_required", "several buffers are shared: pass --buffer <nr> (see atm buffers)"
end

-- Apply an agent edit to `buf` without moving the human's view. nvim keeps
-- each window's cursor on its text, so lines the agent adds or removes
-- above it would push that text down or up the screen with every typed
-- piece. Scroll every window on `buf` by the same number of lines, so the
-- human's line stays on its screen row while the agent types elsewhere.
set_text_keeping_views = function(buf, sr, sc, er, ec, lines)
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
  if d.stop_timer then
    d.stop_timer:stop()
    d.stop_timer:close()
    d.stop_timer = nil
  end
end

-- Every piece of one write joins the undo block the previous piece
-- started, so nvim's own `u` takes back the whole write — but only when no
-- human edit landed since that piece (changedtick unchanged), or undojoin
-- would glue agent pieces onto the human's own undo block.
local function join_undo(d)
  if d.tick == nil or api.nvim_buf_get_changedtick(d.buf) == d.tick then
    pcall(api.nvim_buf_call, d.buf, function()
      vim.cmd("undojoin")
    end)
  end
end

-- Insert `piece` at the end of the agent's block (just before its right
-- anchor, inside the claimed region).
local function insert_piece(d, piece)
  local p = mark_pos(d.buf, d.right)
  if not p then
    return "block_lost"
  end
  local lines = ops.split_lines(piece)
  if d.fresh then
    join_undo(d)
  end
  S.applying = d.buf
  local ok, err = set_text_keeping_views(d.buf, p[1], p[2], p[1], p[2], lines)
  S.applying = nil
  if not ok then
    return tostring(err)
  end
  d.fresh = true
  d.tick = api.nvim_buf_get_changedtick(d.buf)
  S.ticks[d.buf] = d.tick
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
-- the human typed inside it meanwhile. The replacement span is the CLAIM
-- span (one anchor pair for check and replace alike — drip anchors can
-- lag or diverge at insertion points), and the human's insertions are
-- computed against the whole expected claim content (prefix+typed+suffix).
-- Window cursors are preserved (clamped) across the replacement so a
-- still-typing human does not land at a stale column.
local function undo_write(d)
  local region = d.region
  local buf = region and region.buf or d.buf
  local lp, rp
  if region then
    lp, rp = mark_pos(buf, region.left), mark_pos(buf, region.right)
  end
  if not lp or not rp then
    lp, rp = mark_pos(buf, d.left), mark_pos(buf, d.right)
  end
  if not lp or not rp then
    return false
  end
  local lines = lines_of(buf)
  local now_text = ops.range_text(lines, lp, rp)
  local expected, restored
  if region and region.kind == "insert" then
    -- zero-width claim: the span is exactly what was typed at the point
    expected = d.typed
    restored = ""
  elseif region then
    expected = (d.region_prefix or "")
      .. (d.old_remaining or "")
      .. d.typed
      .. (d.region_suffix or "")
    restored = (d.region_prefix or "") .. d.expect .. (d.region_suffix or "")
  else
    expected = d.typed
    restored = d.expect
  end
  local keep = util.human_insertions(expected, now_text)
  local cursors = {}
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_get_buf(win) == buf then
      local c = api.nvim_win_get_cursor(win)
      cursors[#cursors + 1] = { win = win, row = c[1], col = c[2] }
    end
  end
  S.applying = buf
  local ok =
    set_text_keeping_views(buf, lp[1], lp[2], rp[1], rp[2], ops.split_lines(restored .. keep))
  S.applying = nil
  if not ok then
    return false
  end
  for _, c in ipairs(cursors) do
    if api.nvim_win_is_valid(c.win) then
      local row = math.min(c.row, api.nvim_buf_line_count(buf))
      local linelen = #(api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or "")
      pcall(api.nvim_win_set_cursor, c.win, { row, math.min(c.col, linelen) })
    end
  end
  S.ticks[buf] = api.nvim_buf_get_changedtick(buf)
  return true
end

local function finish_write(d)
  S.drip = nil
  stop_timer(d)
  S.revision = S.revision + 1
  if S.interrupted then
    S.interrupted = false
    log_event("resume", "rev=" .. S.revision)
  end
  -- The claimed region becomes the record of this write: sticky in auto
  -- mode, awaiting the human's approve/undo in approve mode.
  local region = d.region
  local pending_approval = false
  -- captured at push start (in begin_push): a wait from here catches
  -- during-drip human edits, the edit_pending event, and the outcome
  local notifications_after = d.notifications_after or S.notify_count
  if region then
    region.typed = d.text
    region.drip_left, region.drip_right = d.left, d.right
    region.final_text = region_text(region)
    if S.mode == "approve" then
      region.status = "pending"
      pending_approval = true
      log_notification("edit_pending", { region = region.id, buffer = region.buffer })
      log_event("edit_pending", string.format("region=%d buf=%d", region.id, d.buf))
    else
      region.status = "sticky"
    end
  end
  write_snapshot(d.buf)
  write_state()
  redraw()
  log_event(d.op, string.format("id=%s rev=%d buf=%d", d.id, S.revision, d.buf))
  respond(d.id, {
    ok = true,
    revision = S.revision,
    buffer = buffer_obj(d.buf),
    region = region and region_obj(region) or nil,
    pending_approval = pending_approval,
    notifications_after = notifications_after,
    saved_mid_drip = d.saved_mid_drip or false,
  })
  -- after the answer is safely on its way: a hit-enter prompt here must
  -- never delay the agent's response
  if d.saved_mid_drip then
    notify("agent_type: write finished; earlier save holds partial text", vim.log.levels.INFO)
  end
  if pending_approval then
    local n_pending = 0
    for _, r in ipairs(S.regions) do
      if r.status == "pending" then
        n_pending = n_pending + 1
      end
    end
    if d.note then
      notify(
        string.format("agent: %s (%d pending approval)", d.note, n_pending),
        vim.log.levels.INFO
      )
    else
      notify(
        string.format("agent_type: %d edit(s) pending approval", n_pending),
        vim.log.levels.INFO
      )
    end
  end
end

-- Stop an in-flight write with a failed call; `undo` puts the buffer back.
local function stop_write(d, code, detail, undo)
  if S.drip ~= d then
    return
  end
  S.drip = nil
  stop_timer(d)
  -- A failed undo must never cost the caller its answer: pcall it, respond
  -- regardless, and still settle the region and the published state.
  local reverted = false
  if undo then
    local ok, r = pcall(undo_write, d)
    reverted = ok and r or false
  end
  local suffix = reverted and " (undone)" or ""
  log_event("reject", string.format("id=%s op=%s err=%s%s", d.id, d.op, code, suffix))
  respond(
    d.id,
    { ok = false, error = code, detail = detail, reverted = reverted, revision = S.revision }
  )
  if d.region then
    local restored = region_text(d.region)
      == ((d.region_prefix or "") .. (d.region.expect or "") .. (d.region_suffix or ""))
    if code == "interrupted_by_human" and not undo and restored then
      -- the human undid the write themselves: nothing agent-owned remains
      remove_region(d.region)
    elseif code == "interrupted_by_human" then
      -- the claim border held: restored text (+ the human's insertions)
      -- stays marked red until save or the human edits the region again
      d.region.status = "interrupted"
      d.region.typed = d.typed
      d.region.drip_left, d.region.drip_right = d.left, d.right
      d.region.final_text = region_text(d.region)
      notify("agent_type: write interrupted, undone", vim.log.levels.WARN)
    elseif reverted then
      -- fully put back: nothing agent-owned remains to mark
      remove_region(d.region)
    else
      d.region.status = "interrupted"
      d.region.typed = d.typed
      d.region.drip_left, d.region.drip_right = d.left, d.right
      d.region.final_text = region_text(d.region)
    end
  end
  if S.buffers[d.buf] then
    write_snapshot(d.buf)
  end
  write_state()
  redraw()
end

local drip_tick -- forward declaration: the timer reschedules it

-- One paced piece of the write lands; the last piece finishes it. Pieces
-- are cut on character boundaries: a byte-split piece would put invalid
-- UTF-8 into the snapshot/state mid-write and poison every reader.
-- One removal step after the new text is fully typed: delete the first line
-- (or the rest, for a mid-line quote) of the old text, from the front, so
-- the old block shrinks line by line instead of vanishing at once.
local function remove_old_step(d)
  if d.old_remaining == "" then
    finish_write(d)
    return
  end
  local lp = mark_pos(d.buf, d.old_left)
  if not lp then
    stop_write(d, "internal_error", "old-text anchor lost", true)
    return
  end
  local lines = lines_of(d.buf)
  local start_off = ops.pos_to_offset(lines, lp[1], lp[2])
  -- several lines per step when the cap demands it, one normally
  local want = math.max(1, d.remove_per_step or 1)
  local seen, from = 0, 1
  while seen < want do
    local nl = d.old_remaining:find("\n", from, true)
    if not nl then
      break
    end
    seen = seen + 1
    from = nl + 1
  end
  local cut = seen > 0 and (from - 1) or #d.old_remaining
  local chunk = d.old_remaining:sub(1, cut)
  local ep = ops.offset_to_pos(lines, start_off + #chunk)
  if d.fresh then
    join_undo(d)
  end
  S.applying = d.buf
  local ok, werr = set_text_keeping_views(d.buf, lp[1], lp[2], ep[1], ep[2], {})
  S.applying = nil
  if not ok then
    stop_write(d, "internal_error", tostring(werr), true)
    return
  end
  d.old_remaining = d.old_remaining:sub(cut + 1)
  d.tick = api.nvim_buf_get_changedtick(d.buf)
  S.ticks[d.buf] = d.tick
  write_snapshot(d.buf)
  write_state()
  redraw()
  if d.old_remaining == "" then
    finish_write(d)
  else
    d.timer:start(d.interval, 0, vim.schedule_wrap(drip_tick))
  end
end

local function drip_step(d)
  if d.pos > #d.chars then
    remove_old_step(d)
    return
  end
  local take = math.min(d.chunk, #d.chars - d.pos + 1)
  local piece = table.concat(d.chars, "", d.pos, d.pos + take - 1)
  local err = insert_piece(d, piece)
  if err then
    stop_write(d, "internal_error", err, true)
    return
  end
  d.typed = d.typed .. piece
  d.pos = d.pos + take
  write_snapshot(d.buf)
  write_state()
  redraw()
  if d.pos > #d.chars and d.old_remaining == "" then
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

-- Type `d.text` after the old text, then remove the old text line by line.
-- Everything is paced so the human sees the agent work:
-- g:agent_type_typing_ms per character, one write never longer than
-- g:agent_type_typing_cap_ms (removal steps ride the same timer interval).
local function start_write(d)
  flash_note(d.note)
  d.typed = ""
  d.pos = 1
  d.chars = util.utf8_chars(d.text)
  if S.typing_ms <= 0 then
    -- unpaced (tests/scripts): apply everything now
    S.drip = d -- stop_write must be able to find (and answer for) this write
    if #d.text > 0 then
      local err = insert_piece(d, d.text)
      if err then
        stop_write(d, "internal_error", err, true)
        return
      end
      d.typed = d.text
    end
    if d.old_remaining ~= "" then
      local lp = mark_pos(d.buf, d.old_left)
      if lp then
        local lines = lines_of(d.buf)
        local so = ops.pos_to_offset(lines, lp[1], lp[2])
        local ep = ops.offset_to_pos(lines, so + #d.old_remaining)
        S.applying = d.buf
        set_text_keeping_views(d.buf, lp[1], lp[2], ep[1], ep[2], {})
        S.applying = nil
        d.old_remaining = ""
      end
    end
    S.drip = nil
    finish_write(d)
    return
  end
  -- the cap covers the WHOLE write: typing the new text AND removing the old
  -- one, or a large replacement could outlive the client's timeout
  local old_lines = 0
  if d.old_remaining ~= "" then
    old_lines = 1
    for _ in d.old_remaining:gmatch("\n") do
      old_lines = old_lines + 1
    end
  end
  local total = #d.chars + old_lines
  local duration = math.min(total * S.typing_ms, S.typing_cap_ms)
  local steps =
    math.max(1, math.min(math.max(1, total), math.max(1, math.floor(duration / S.typing_ms))))
  d.chunk = math.max(1, math.ceil(#d.chars / steps))
  d.interval = duration / steps
  -- old lines removed per tick so removal also fits inside the cap
  d.remove_per_step = math.max(1, math.ceil(old_lines / steps))
  d.timer = uv.new_timer()
  S.drip = d
  write_state() -- writing = true: reads wait until this write is done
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
  if args.note:find("[\n\r]") then
    return "bad_arg_note", "one line only: keep the note to a single line (no newlines)"
  end
  return nil
end

-- push: write inside ONE claimed region. For a replacement claim the
-- expected text must occur exactly once inside the claim; it is removed at
-- once, then the new text is typed in its place. For an insertion claim
-- (zero-width, anchored after quoted text) --expect must be empty and the
-- text is typed at the claim point. The claim anchors are the interruption
-- border for the whole write.
local function begin_push(id, args)
  if type(args.claim) ~= "number" then
    return nil,
      "bad_arg_claim",
      "push needs a claimed region: run atm claim first, then pass --claim <id>"
  end
  local region = find_region(args.claim)
  if not region or region.status ~= "claimed" then
    return nil,
      "no_such_claim",
      "claim "
        .. tostring(args.claim)
        .. " is not open (released, spent, expired, or lost to a human edit/reload); claim again"
  end
  local buf = region.buf
  if args.buf ~= nil and args.buf ~= buf then
    return nil, "claim_buffer_mismatch", "that claim is in another buffer"
  end
  if not api.nvim_get_option_value("modifiable", { buf = buf }) then
    return nil, "buffer_not_modifiable", "buffer is not modifiable"
  end
  if api.nvim_get_option_value("readonly", { buf = buf }) then
    return nil, "buffer_readonly", "buffer is readonly"
  end
  if args.expect == nil or args.expect == vim.NIL then
    -- no re-quoting: the claim already recorded what it covers
    args.expect = region.claimed_text or ""
  end
  if type(args.expect) ~= "string" then
    return nil,
      "bad_arg_expect",
      'quote the text to replace with --expect ("" inserts at an insertion claim)'
  end
  if type(args.text) ~= "string" then
    return nil, "bad_arg_text", "pass the new text with --text (may be empty to delete)"
  end
  local err, detail = check_note(args)
  if err then
    return nil, err, detail
  end
  if #args.expect > S.limits.push_bytes or #args.text > S.limits.push_bytes then
    return nil, "too_large", "at most " .. S.limits.push_bytes .. " bytes per push"
  end
  local lines = lines_of(buf)
  local text = table.concat(lines, "\n")
  local claim_from, claim_to = region_offsets(region, lines)
  if not claim_from then
    return nil, "claim_lost", "the claimed region is gone; claim again"
  end
  -- synchronous revalidation: a human edit inside the claim that landed
  -- after the claim (even if its loss has not been processed yet) voids it
  if region_text(region) ~= region.claimed_text then
    remove_region(region)
    log_notification("claim_lost", { region = region.id, buffer = region.buffer })
    log_event("claim_lost", string.format("region=%d buf=%d", region.id, buf))
    write_state()
    return nil, "claim_lost", "the claimed region changed since the claim; claim again"
  end
  local from, to
  if region.kind == "insert" then
    if args.expect ~= "" then
      return nil,
        "bad_arg_expect",
        'insertion claim: pass --expect "" (the claim point is after the quoted text)'
    end
    from, to = claim_from, claim_from
  else
    if args.expect == "" then
      return nil, "bad_arg_expect", "quote the claimed text to replace with --expect"
    end
    local hits = ops.find_all(text, args.expect, claim_from, claim_to)
    if #hits == 0 then
      return nil, "stale_text", STALE_TEXT .. " inside the claimed region"
    end
    if #hits > 1 then
      return nil,
        "ambiguous_text",
        "the expected text appears " .. #hits .. " times inside the claimed region; quote more"
    end
    from = hits[1]
    to = from + #args.expect
  end
  -- the border's expected shape while typing:
  -- prefix + old (shrinking) + typed (growing) + suffix
  local claim_text = text:sub(claim_from + 1, claim_to)
  local prefix = claim_text:sub(1, from - claim_from)
  local suffix = claim_text:sub(to - claim_from + 1)
  local sp, ep = ops.offset_to_pos(lines, from), ops.offset_to_pos(lines, to)
  -- The old text is NOT deleted up front: it stays readable while the new
  -- text is typed right after it, then the old lines are removed one by
  -- one. `left` brackets the old text (and later the typed text), `right`
  -- follows the text typed so far.
  local left = api.nvim_buf_set_extmark(buf, S.anchor_ns, sp[1], sp[2], { right_gravity = false })
  local right = api.nvim_buf_set_extmark(buf, S.anchor_ns, ep[1], ep[2], {})
  region.status = "editing"
  region.expect = region.kind == "insert" and "" or args.expect
  region.drip_left, region.drip_right = left, right
  mark_region(region)
  start_write({
    id = id,
    op = "push",
    buf = buf,
    text = args.text,
    expect = region.expect,
    left = left,
    right = right,
    old_left = left,
    old_remaining = region.kind == "insert" and "" or args.expect,
    region = region,
    region_prefix = prefix,
    region_suffix = suffix,
    notifications_after = S.notify_count,
    note = args.note,
    tick = api.nvim_buf_get_changedtick(buf),
    fresh = false,
  })
  return true
end

-- claim: anchor the region the agent may write into. The quoted text must
-- occur exactly once (optionally scoped to one change's lines with
-- --change ID). By default the claim covers the quoted text (a replacement
-- region); with insert_after it is a zero-width point just after the quoted
-- text, for typing an answer below a line. Claiming changes no buffer text.
local function begin_claim(id, args)
  local turn, terr, tdetail = demand_turn()
  if not turn then
    return nil, terr, tdetail
  end
  if type(args.expect) ~= "string" then
    return nil, "bad_arg_expect", "quote the text to claim with --expect"
  end
  local buf, err, detail = resolve_buffer(args.buf)
  if not buf then
    return nil, err, detail
  end
  local lines = lines_of(buf)
  local hits
  if args.expect == "" then
    -- the one quotable nothing: an empty buffer has a single insert point.
    -- It then flows through the same supersede/cap/pending guards below.
    if args.insert_after ~= true or #lines ~= 1 or lines[1] ~= "" then
      return nil,
        "bad_arg_expect",
        "empty --expect only claims an empty buffer: pass --insert-after"
    end
    hits = { 0 }
  else
    if #args.expect > S.limits.push_bytes then
      return nil, "too_large", "at most " .. S.limits.push_bytes .. " bytes per claim"
    end
    local text = table.concat(lines, "\n")
    local ranges = { { 0, #text } }
    if args.change ~= nil then
      local ch = nil
      for _, c in ipairs(S.changes) do
        if c.id == args.change then
          ch = c
          break
        end
      end
      if not ch or ch.buf ~= buf then
        return nil, "no_such_change", "not a change in this buffer"
      end
      local cf, ct = change_offsets(buf, ch, lines)
      if not cf then
        return nil, "stale_text", "the text of that change is gone; re-read the buffer"
      end
      ranges = { { cf, ct } }
    end
    hits = {}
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
        "the expected text appears "
          .. #hits
          .. " times; quote more or pass --change to scope a claim"
    end
  end
  local insert = args.insert_after == true
  local from = hits[1]
  local new_from = insert and (from + #args.expect) or from
  local new_to = from + #args.expect
  local function overlaps(cf, ct)
    if new_from == new_to then -- insertion point
      return (cf <= new_from and new_from < ct) or (cf == ct and cf == new_from)
    end
    return (cf < new_to and from < ct) or (cf == ct and cf >= from and cf < new_to)
  end
  -- a claim over a pending (unsettled) edit is refused: the human settles
  -- that edit first, or the claim would silently bury its record
  for _, region in ipairs(S.regions) do
    if region.buf == buf and region.status == "pending" then
      local cf, ct = region_offsets(region, lines)
      if cf and overlaps(cf, ct) then
        return nil,
          "edit_pending_approval",
          "an agent edit in that region is still pending approval; it must be settled first"
      end
    end
  end
  -- a fresh claim supersedes overlapping claimed/settled regions: writing
  -- there again replaces the old record instead of leaving a stale one
  local superseded = {}
  for _, region in ipairs(S.regions) do
    if
      region.buf == buf
      and (
        region.status == "claimed"
        or region.status == "sticky"
        or region.status == "interrupted"
      )
    then
      local cf, ct = region_offsets(region, lines)
      if cf and overlaps(cf, ct) then
        superseded[#superseded + 1] = region
      end
    end
  end
  for _, region in ipairs(superseded) do
    remove_region(region)
  end
  -- caps: evict the oldest settled regions first, then count live claims
  while #S.regions >= 100 do
    local idx = nil
    for i, region in ipairs(S.regions) do
      if region.status == "sticky" or region.status == "interrupted" then
        idx = i
        break
      end
    end
    if not idx then
      break
    end
    remove_region(S.regions[idx])
  end
  local claimed_count = 0
  for _, region in ipairs(S.regions) do
    if region.status == "claimed" then
      claimed_count = claimed_count + 1
    end
  end
  if claimed_count >= 100 then
    return nil, "too_many_claims", "too many open claims; release or finish some first"
  end
  -- anchor pair: replacement covers [from, from+#expect); insertion is the
  -- zero-width point at from+#expect. Gravity is the classic pair (left
  -- pinned, right follows inserted text): after a push deletes the whole
  -- claim the anchors collapse to a point, and only this gravity lets the
  -- typed text expand the span again. Border insertions count as inside —
  -- the safe direction (claim lost, never a wrong write landing).
  local sp = ops.offset_to_pos(lines, new_from)
  local ep = ops.offset_to_pos(lines, new_to)
  S.region_seq = S.region_seq + 1
  local left_gravity = false
  local region = {
    id = S.region_seq,
    buf = buf,
    buffer = buffer_obj(buf),
    kind = insert and "insert" or "replace",
    status = "claimed",
    expect = insert and "" or args.expect,
    claimed_text = insert and "" or args.expect,
    left = api.nvim_buf_set_extmark(
      buf,
      S.anchor_ns,
      sp[1],
      sp[2],
      { right_gravity = left_gravity }
    ),
    right = api.nvim_buf_set_extmark(
      buf,
      S.anchor_ns,
      ep[1],
      ep[2],
      { right_gravity = not left_gravity }
    ),
    marks = {},
    created_at = util.now(),
    created_ms = uv.now(),
  }
  S.regions[#S.regions + 1] = region
  mark_region(region)
  write_state()
  log_event("claim", string.format("region=%d buf=%d kind=%s", region.id, buf, region.kind))
  turn.claims = turn.claims + 1
  clear_turn_marks()
  write_state()
  respond(id, {
    ok = true,
    revision = S.revision,
    claim_id = region.id,
    region = region_obj(region),
  })
  return true
end

-- release: give a claim back without writing into it.
local function apply_release(id, args)
  local region = type(args.claim) == "number" and find_region(args.claim) or nil
  if not region or region.status ~= "claimed" then
    return nil, "no_such_claim", "no open claim with id " .. tostring(args.claim)
  end
  local rid = region.id
  remove_region(region)
  write_state()
  log_event("release", string.format("region=%d", rid))
  respond(id, {
    ok = true,
    revision = S.revision,
    claim_id = rid,
    claims_open = state_obj().claims_open,
  })
  return true
end

-- consume: take an input in. The whole change (or only the part quoted with
-- --expect) counts as consumed: its prompt moves into the new turn, the
-- consumed part is never offered again, and the turn is the permit to claim
-- N areas or send one note. One turn at a time.
local function apply_consume(id, args)
  if type(args.id) ~= "number" then
    return nil, "bad_arg_id", "pass the change id (see atm changes)"
  end
  if S.turn and not turn_fulfilled(S.turn) then
    if S.turn.change == args.id then
      return nil,
        "turn_open",
        "this input already opened turn #"
          .. S.turn.id
          .. ": claim at least one area or send a note (atm status shows it)"
    end
    return nil,
      "turn_open",
      "the open turn is not satisfied yet: claim at least one area or send a note first"
  end
  local ch = nil
  for _, c in ipairs(S.changes) do
    if c.id == args.id then
      ch = c
      break
    end
  end
  if not ch then
    return nil, "no_such_change", "change " .. tostring(args.id) .. " is not open (see atm changes)"
  end
  if ch.consumed_all then
    return nil, "already_consumed", "change " .. tostring(args.id) .. " was already consumed"
  end
  if args.expect ~= nil then
    if type(args.expect) ~= "string" or args.expect == "" then
      return nil, "bad_arg_expect", "quote the part to consume with --expect"
    end
    local visible = visible_change_text(ch)
    local _, count = visible:gsub(vim.pesc(args.expect), "")
    if count == 0 then
      return nil, "stale_text", "that part is not (or no longer) in the change; run atm changes"
    end
    if count > 1 then
      return nil, "ambiguous_text", "that part appears " .. count .. " times; quote more"
    end
    ch.consumed = ch.consumed or {}
    ch.consumed[#ch.consumed + 1] = args.expect
    if visible_change_text(ch) == "" then
      ch.consumed_all = true
      mark_read(ch)
    end
  else
    ch.consumed_all = true
    mark_read(ch)
  end
  local prompt = ch.prompt
  ch.prompt = nil
  if S.turn then
    close_turn() -- the satisfied previous turn gives way to this input
  end
  open_turn("consume", ch, prompt)
  write_changes()
  log_notification("request_consumed", { id = ch.id })
  log_event("consume", string.format("change=%d", ch.id))
  flash_note("input taken in")
  write_state()
  respond(id, { ok = true, revision = S.revision, change = ch.id, turn = turn_obj(S.turn) })
  return true
end

-- turn: end the step. Closes the open turn; refused while it is not
-- satisfied, so a consumed input cannot be dropped unhandled.
local function apply_turn(id)
  if S.turn and not turn_fulfilled(S.turn) then
    return nil,
      "turn_unfulfilled",
      "the consumed input is not handled yet: claim at least one area or send a note"
  end
  local closed = S.turn and S.turn.id or nil
  close_turn()
  write_state()
  respond(id, { ok = true, revision = S.revision, closed = closed })
  return true
end

-- note: a comment for the human and nothing else — an answer that needs no
-- change to the text.
local function apply_note(id, args)
  local turn, terr, tdetail = demand_turn()
  if not turn then
    return nil, terr, tdetail
  end
  if turn.noted then
    return nil, "turn_note_sent", "one note per turn: end the step with atm wait"
  end
  if type(args.note) ~= "string" or args.note == "" then
    return nil, "bad_arg_note", "pass the comment with --note"
  end
  local err, detail = check_note(args)
  if err then
    return nil, err, detail
  end
  flash_note(args.note)
  turn.noted = true
  clear_turn_marks()
  write_state()
  respond(id, { ok = true, revision = S.revision })
  return true
end

-- read: the agent has read these changes, so their dots go. A change the
-- human typed into after the agent read it has a newer version and stays.
local function apply_read(id, args)
  local read = 0
  for _, r in ipairs(type(args.changes) == "table" and args.changes or {}) do
    for _, ch in ipairs(S.changes) do
      if ch.id == r.id and ch.version == r.version and mark_read(ch) then
        read = read + 1
      end
    end
  end
  if read > 0 then
    write_changes()
    write_state()
  end
  respond(id, { ok = true, read = read, changes_unread = count_unread_changes() })
  return true
end

-- -> true when the op was applied, else nil, error_code, detail
local function apply_request(id, op, args)
  if op == "push" then
    return begin_push(id, args)
  end
  if op == "claim" then
    return begin_claim(id, args)
  end
  if op == "release" then
    return apply_release(id, args)
  end
  if op == "consume" then
    return apply_consume(id, args)
  end
  if op == "note" then
    return apply_note(id, args)
  end
  if op == "read" then
    return apply_read(id, args)
  end
  if op == "turn" then
    return apply_turn(id)
  end
  return nil, "unknown_op", "ops are claim, push, release, consume, note, read and turn"
end

local function process(id, req)
  if type(req) ~= "table" or type(req.op) ~= "string" then
    respond(id, { ok = false, error = "bad_request" })
    return
  end
  local function reject(err, detail)
    log_event("reject", string.format("id=%s op=%s err=%s", id, req.op, err))
    respond(id, { ok = false, error = err, detail = detail, revision = S.revision })
    write_state()
  end
  local args = type(req.args) == "table" and req.args or {}
  -- session fencing: a stale agent from a previous session in this dir must
  -- not land writes on the new session's recycled ids. Fail closed: a
  -- request without this session's token is not from this session's agent.
  if req.session ~= S.session then
    reject("session_mismatch", "this request belongs to a previous session; re-read state")
    return
  end
  -- defensive: a plugin bug must surface as a failed tool call, never a hang
  local ok, applied, err, detail = pcall(apply_request, id, req.op, args)
  if not ok then
    if S.drip and S.drip.id == id then
      -- the write had started: drop it so the next request is not blocked,
      -- and settle its region instead of leaving it editing forever
      stop_timer(S.drip)
      if S.drip.region then
        S.drip.region.status = "interrupted"
        S.drip.region.typed = S.drip.typed
        S.drip.region.drip_left, S.drip.region.drip_right = S.drip.left, S.drip.right
        S.drip.region.final_text = region_text(S.drip.region)
      end
      S.drip = nil
    end
    reject("internal_error", tostring(applied):sub(1, 120))
  elseif not applied then
    reject(err, detail)
  end
end

-- Answer the agent's requests one at a time, in the order they arrived (the
-- CLI names them by time). While a write is being typed the rest waits.
function M._poll()
  if not S.active then
    return
  end
  -- ownership check every poll (not just the 1s beat): a live foreign
  -- lock pid means stand down NOW, before processing any requests
  if S.owner_path then
    local pid = lock_pid_of(util.read_json(S.owner_path))
    if pid and pid ~= vim.fn.getpid() and pid_alive(pid) then
      schedule_stand_down("owner lock now held by pid " .. tostring(pid))
      return
    end
    if pid == vim.fn.getpid() then
      S.lock_ok_at = uv.now()
    end
  end
  -- heartbeat: republish state about once a second so readers can tell a
  -- live-but-idle session from a crashed one (stale updated_at)
  local beat = uv.now()
  if not S.last_beat or beat - S.last_beat >= 1000 then
    S.last_beat = beat
    if S.owner_path then
      -- Ownership revalidation: a frozen owner (SIGSTOP, blocked modal)
      -- can lose the lock to a takeover; on waking it must stand down
      -- instead of flap-publishing state over the survivor.
      local pid = lock_pid_of(util.read_json(S.owner_path))
      if pid then
        S.lock_repair_since = nil
      end
      local function wx_lock()
        local fd = uv.fs_open(S.owner_path, "wx", 448)
        if not fd then
          return false
        end
        -- fs_write returns a byte count, not a boolean
        local payload = vim.json.encode({ pid = vim.fn.getpid() })
        local wok = uv.fs_write(fd, payload, 0)
        uv.fs_close(fd)
        if wok ~= #payload then
          util.unlink(S.owner_path) -- never leave an empty/short lock behind
          return false
        end
        return true
      end
      if pid and pid ~= vim.fn.getpid() and pid_alive(pid) then
        schedule_stand_down("owner lock now held by pid " .. tostring(pid))
        return
      elseif pid and pid ~= vim.fn.getpid() then
        -- a dead foreign pid sits in our lock (successor crashed before
        -- our beat): take the lock back if it is still that same lock
        if lock_pid_of(util.read_json(S.owner_path)) == pid then
          util.unlink(S.owner_path)
        end
        wx_lock()
      elseif not pid then
        if owner_foreign() then
          -- lock gone/garbage AND state.json carries another session's
          -- token (successor took over and stopped cleanly): stand down
          -- instead of resurrecting a deliberately ended session
          schedule_stand_down("owner lock gone; state.json belongs to another session")
          return
        end
        -- No ownership witness at all (state.json deleted/garbled too).
        -- Continuity distinguishes the rightful owner: one that held the
        -- lock within the last 2s (S.lock_ok_at, refreshed every poll)
        -- repairs + republishes NOW. A frozen-then-woken stale owner
        -- (lock_ok_at long stale) waits 2s first, giving a live
        -- successor's next beat time to republish its token — which the
        -- owner_foreign() check above then stands it down on. (If both
        -- files were garbled while no successor lives, repair proceeds
        -- after the grace: indistinguishable from self-heal, documented.)
        local st_rec = util.read_json(S.dir .. "/state.json")
        local own_state = type(st_rec) == "table" and st_rec.session == S.session
        if not own_state then
          local continuous = S.lock_ok_at and (uv.now() - S.lock_ok_at < 2000)
          if not continuous then
            if not S.lock_repair_since then
              S.lock_repair_since = uv.now()
            end
            if uv.now() - S.lock_repair_since < 2000 then
              return -- defer repair AND publishing while witness-less
            end
          end
        end
        S.lock_repair_since = nil
        -- lock deleted/corrupt under us while state is still ours:
        -- repair it (wx-create, never rename over a successor's lock).
        -- An EMPTY lock gets an age grace first: it may be a successor a
        -- microsecond into its wx+write; garbage content is repaired now.
        -- The unlink is signature-rechecked (same inode/size/mtime we
        -- judged), never a blind path unlink.
        local st = uv.fs_stat(S.owner_path)
        local function ssig(s)
          return s
            and (tostring(s.ino) .. ":" .. s.size .. ":" .. s.mtime.sec .. ":" .. s.mtime.nsec)
        end
        local sig = ssig(st)
        local fresh_empty = st
          and st.size == 0
          and (os.time() - (st.mtime.sec + st.mtime.nsec / 1e9) < 1)
        if st and not fresh_empty and ssig(uv.fs_stat(S.owner_path)) == sig then
          util.unlink(S.owner_path)
        end
        if not wx_lock() then
          pcall(uv.fs_utime, S.owner_path, os.time(), os.time())
        end
      else
        -- keep the lock's mtime fresh so its freshness check stays meaningful
        pcall(uv.fs_utime, S.owner_path, os.time(), os.time())
      end
    end
    write_state()
  end
  -- unwritten claims expire: a dead agent must not strand its regions
  local now = uv.now()
  local expired_any = false
  if S.turn and now - (S.turn.opened_ms or now) > S.turn_ttl_ms then
    log_event("turn_expired", string.format("id=%d claims=%d", S.turn.id, S.turn.claims))
    close_turn()
    expired_any = true
  end
  for i = #S.regions, 1, -1 do
    local region = S.regions[i]
    if
      region.status == "claimed"
      and region.created_ms
      and now - region.created_ms > S.claim_ttl_ms
    then
      remove_region(region)
      expired_any = true
      log_notification("claim_expired", { region = region.id, buffer = region.buffer })
      log_event("claim_expired", string.format("region=%d buf=%d", region.id, region.buf))
    end
  end
  if expired_any then
    write_state()
  end
  if S.drip then
    return
  end
  for _, name in ipairs(util.list_dir(S.dir, "req-") or {}) do
    local id = name:match("^req%-(.+)%.json$")
    if id then
      local path = S.dir .. "/" .. name
      local req = util.read_json(path)
      util.unlink(path)
      process(id, req)
      if S.drip then
        break
      end
    end
  end
  prune_responses()
end

-- Decide an interrupted drip once the human's edit has settled: if the
-- region is back to its pre-write text the human undid the write themselves
-- (nothing to restore); otherwise undo the write, keeping their insertions.
local function decide_stop(d)
  if S.drip ~= d then
    return
  end
  -- never undo under an actively typing cursor: defer (re-arm 100ms)
  -- while the human is inserting in this buffer — but bounded: after the
  -- 2s hard cap from the first mismatch, or immediately when the cursor
  -- is outside the claim span, settle anyway (undo preserves cursors)
  local mode = api.nvim_get_mode().mode
  local typing = (mode:sub(1, 1) == "i" or mode:sub(1, 1) == "R")
    and api.nvim_get_current_buf() == d.buf
  if typing and d.region then
    local cur = api.nvim_win_get_cursor(0)
    local lp, rp = mark_pos(d.buf, d.region.left), mark_pos(d.buf, d.region.right)
    local inside = lp
      and rp
      and (
        (cur[1] - 1 > lp[1] or (cur[1] - 1 == lp[1] and cur[2] >= lp[2]))
        and (cur[1] - 1 < rp[1] or (cur[1] - 1 == rp[1] and cur[2] <= rp[2]))
      )
    local capped = d.stop_first and uv.now() - d.stop_first > 2000
    if inside and not capped then
      if not d.stop_timer then
        d.stop_timer = uv.new_timer()
      end
      d.stop_timer:stop()
      d.stop_timer:start(
        100,
        0,
        vim.schedule_wrap(function()
          decide_stop(d)
        end)
      )
      return
    end
  end
  -- retracted interruption: the human typed inside the claim and removed
  -- it all again — the border is intact, so resume the drip instead of
  -- killing a write whose text is exactly as expected (the drip timer was
  -- stopped (and nilled) at freeze time: recreate it before starting)
  if d.region then
    local expected_typed = (d.region_prefix or "")
      .. (d.old_remaining or "")
      .. d.typed
      .. (d.region_suffix or "")
    if region_text(d.region) == expected_typed then
      d.stopping = false
      d.stop_first = nil
      S.interrupted = false
      log_event("resume_retracted", string.format("id=%s", d.id))
      if not d.timer then
        d.timer = uv.new_timer()
      end
      d.timer:start(d.interval, 0, vim.schedule_wrap(drip_tick))
      return
    end
  end
  local undone = false
  if d.region then
    local expected_restored = (d.region_prefix or "")
      .. (d.region.expect or "")
      .. (d.region_suffix or "")
    undone = region_text(d.region) == expected_restored
  end
  stop_write(
    d,
    "interrupted_by_human",
    undone and "you undid the write with u; nothing to restore"
      or "you typed inside the region the agent claimed; the write was undone",
    not undone
  )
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
  local d = S.drip
  if d and d.buf == buf then
    -- the claim is the border: the claimed region's text must still be
    -- exactly prefix + typed-so-far + suffix. Any human edit inside the
    -- claimed region breaks that equality (edits elsewhere merely shift
    -- the anchors and leave the text equal).
    local border_ok
    if d.region then
      local rtext = region_text(d.region)
      local prefix, suffix = d.region_prefix or "", d.region_suffix or ""
      if d.region.kind == "insert" then
        border_ok = block_text(d) == d.typed
      else
        border_ok = rtext == (prefix .. (d.old_remaining or "") .. d.typed .. suffix)
      end
    else
      border_ok = block_text(d) == d.typed
    end
    if not border_ok then
      -- The human typed inside the claimed region: freeze the drip right
      -- now (no more pieces can interleave with their typing), then stop
      -- only once typing in this buffer goes quiet for a debounce window
      -- (hard cap 2s) — an undo landing between keystrokes would replace
      -- text under the insert cursor and splice later typing wrongly.
      -- The undone-vs-interrupted verdict is recomputed in decide_stop
      -- with settled anchors.
      if not S.interrupted then
        S.interrupted = true
        log_event("interrupt", "rev=" .. S.revision)
      end
      d.stopping = true
      stop_timer(d)
      if not d.stop_first then
        d.stop_first = uv.now()
      end
      if not d.stop_timer then
        d.stop_timer = uv.new_timer()
      end
      d.stop_timer:stop()
      local delay = math.min(S.notify_debounce_ms, math.max(0, 2000 - (uv.now() - d.stop_first)))
      d.stop_timer:start(
        delay,
        0,
        vim.schedule_wrap(function()
          decide_stop(d)
        end)
      )
    end
  end
  -- Region lifecycles on a human edit: a claim whose text changed is lost,
  -- a pending edit the human touched is taken over (it becomes sticky), and
  -- a sticky/interrupted gutter clears. Comparing current region text with
  -- the expected text detects exactly the edits inside the region.
  do
    local ok, err = pcall(function()
      local doomed = {}
      for _, region in ipairs(S.regions) do
        if region.buf == buf and region.status ~= "editing" then
          local txt = region_text(region)
          if region.status == "pending" and txt ~= region.final_text then
            -- Defer the verdict to the scheduled recheck: during a native
            -- undo the anchors still point at the new text's span for this
            -- event, so deciding now misreads undo as takeover. The
            -- recheck compares settled text and decides undo vs takeover.
            doomed[#doomed + 1] =
              { region = region, status = region.status, kind = "pending_recheck" }
          else
            local expected = region.status == "claimed" and region.claimed_text or region.final_text
            if expected ~= nil and txt ~= expected then
              doomed[#doomed + 1] = { region = region, status = region.status }
            end
          end
        end
      end
      if #doomed > 0 then
        vim.schedule(function()
          for _, entry in ipairs(doomed) do
            local region = entry.region
            -- recheck identity+status: a poll that ran first may already
            -- have adopted this region (editing/sticky) — never yank it
            if entry.kind == "pending_recheck" then
              if find_region(region.id) == region and region.status == "pending" then
                decide_pending(region)
              end
            elseif find_region(region.id) == region and region.status == entry.status then
              -- settled-text recheck: an edit fully undone inside this
              -- batch lands back on the expected text — not a loss
              local expected = region.status == "claimed" and region.claimed_text
                or region.final_text
              if expected == nil or region_text(region) ~= expected then
                local was_claimed = region.status == "claimed"
                remove_region(region)
                if was_claimed then
                  log_notification("claim_lost", { region = region.id, buffer = region.buffer })
                  log_event("claim_lost", string.format("region=%d buf=%d", region.id, buf))
                  notify("agent_type: claim lost", vim.log.levels.WARN)
                end
              end
            end
          end
          write_state()
          redraw()
        end)
      end
    end)
    if not ok then
      log_event("region_error", tostring(err))
    end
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

-- The buffer's content was replaced wholesale (reload): anchors and regions
-- referred to the old text. Settle explicitly — drop its regions, count its
-- changes read, re-attach (reload can detach on_lines), republish.
local settle_reload
local unshare_buffer
local function attach_buffer(buf)
  pcall(api.nvim_buf_attach, buf, false, {
    on_lines = function(_, b, tick, firstline, lastline, new_lastline)
      on_lines(b, nil, tick, firstline, lastline, new_lastline)
    end,
    on_reload = function(...)
      for _, v in ipairs({ ... }) do
        if type(v) == "number" and S.buffers[v] then
          vim.schedule(function()
            settle_reload(v)
          end)
          break
        end
      end
    end,
  })
end

settle_reload = function(buf)
  if not S.active or not S.buffers[buf] then
    return
  end
  -- The on_reload path is not token-guarded (BufReadPost's is): a :bd!
  -- after a checktime reload leaves an unload deferral pending and the
  -- buffer unloaded — settling then would cancel the deferral and
  -- publish a phantom empty buffer. A newer unload always wins.
  if S.unload_pending and S.unload_pending[buf] and not api.nvim_buf_is_loaded(buf) then
    unshare_buffer(buf)
    return
  end
  if not api.nvim_buf_is_loaded(buf) then
    return
  end
  if S.unload_pending then
    S.unload_pending[buf] = nil
  end
  if S.unload_timers and S.unload_timers[buf] then
    S.unload_timers[buf]:stop()
    S.unload_timers[buf]:close()
    S.unload_timers[buf] = nil
  end
  S.reload_tick = S.reload_tick or {}
  local tick = api.nvim_buf_get_changedtick(buf)
  if S.reload_tick[buf] == tick then
    return -- BufReadPost and on_reload can both fire for one reload
  end
  S.reload_tick[buf] = tick
  drop_pending(buf)
  if S.drip and S.drip.buf == buf then
    -- a reload replaces the text under an in-flight write: answer the
    -- agent honestly instead of letting settle drop the region silently
    -- (or a drip piece land in the reloaded text)
    pcall(stop_write, S.drip, "buffer_reloaded", "the buffer was reloaded from disk", false)
  end
  for i = #S.regions, 1, -1 do
    local region = S.regions[i]
    if region.buf == buf then
      if region.status == "claimed" then
        log_notification("claim_lost", { region = region.id, buffer = region.buffer })
      elseif region.status ~= "editing" then
        log_notification(
          "edit_dropped",
          { region = region.id, buffer = region.buffer, reason = "reload" }
        )
      end
      remove_region(region)
    end
  end
  local any = false
  for _, ch in ipairs(S.changes) do
    if ch.buf == buf and mark_read(ch) then
      any = true
    end
  end
  if any then
    write_changes()
  end
  attach_buffer(buf)
  S.ticks[buf] = api.nvim_buf_get_changedtick(buf)
  write_snapshot(buf)
  write_state()
  redraw()
  log_event("reload", string.format("buf=%d", buf))
end

local function share_buffer(buf)
  if S.buffers[buf] or not is_shareable(buf) then
    return
  end
  S.buffers[buf] = true
  S.ticks[buf] = api.nvim_buf_get_changedtick(buf)
  attach_buffer(buf)
  write_snapshot(buf)
  write_state()
end

-- publish=false (superseded owner's stop): clean local tables only —
-- no notifications, no changes.json/snapshot/state writes into the
-- survivor's session dir.
unshare_buffer = function(buf, notify_regions, publish)
  if notify_regions == nil then
    notify_regions = true
  end
  if publish == nil then
    publish = true
  end
  if not S.buffers[buf] then
    return
  end
  S.buffers[buf] = nil
  S.ticks[buf] = nil
  drop_pending(buf)
  if S.turn and S.turn.buf == buf then
    close_turn() -- the turn's area is gone with its buffer
  end
  -- a closed buffer cannot be read any more: its changes count as read,
  -- and unread ones are reported dropped instead of vanishing silently
  local closed = false
  for _, ch in ipairs(S.changes) do
    if ch.buf == buf and ch.unread and publish then
      log_notification(
        "change_dropped",
        { change = ch.id, buffer = ch.buffer, reason = "buffer_closed" }
      )
    end
    if ch.buf == buf and mark_read(ch) then
      closed = true
    end
  end
  if closed and publish then
    write_changes()
  end
  for i = #S.regions, 1, -1 do
    local region = S.regions[i]
    if region.buf == buf then
      if notify_regions then
        if region.status == "claimed" then
          log_notification("claim_lost", { region = region.id, buffer = region.buffer })
        elseif region.status ~= "editing" then
          log_notification(
            "edit_dropped",
            { region = region.id, buffer = region.buffer, reason = "buffer_closed" }
          )
        end
      end
      table.remove(S.regions, i)
    end
  end
  if api.nvim_buf_is_valid(buf) then
    for _, ns in ipairs({ S.ns, S.human_ns, S.agent_ns, S.anchor_ns }) do
      pcall(api.nvim_buf_clear_namespace, buf, ns, 0, -1)
    end
  end
  -- gated on current ownership, not just `publish`: a superseded session
  -- in its pre-stand-down grace window must not delete the survivor's
  -- snapshot (the unlink itself is a shared-dir write)
  if publish and not owner_foreign() then
    util.unlink(S.dir .. "/buffers/" .. buf .. ".txt")
  end
  if S.last_change_buf == buf then
    S.last_change_buf = nil
  end
  if S.drip and S.drip.buf == buf then
    local exiting = vim.v.exiting
    local code = (type(exiting) == "number" and exiting ~= 0) and "session_stopped"
      or "buffer_closed"
    stop_write(S.drip, code, "the buffer was closed", false)
  end
  write_state()
end

local function read_config()
  S.limits.push_bytes = vim.g.agent_type_max_push or S.limits.push_bytes
  S.limits.note_bytes = vim.g.agent_type_max_note or S.limits.note_bytes
  S.limits.change_bytes = vim.g.agent_type_max_change or S.limits.change_bytes
  local ttl = vim.g.agent_type_claim_ttl_ms
  if type(ttl) == "number" and ttl > 0 then
    S.claim_ttl_ms = ttl
  end
  local turn_ttl = vim.g.agent_type_turn_ttl_ms
  if type(turn_ttl) == "number" and turn_ttl > 0 then
    S.turn_ttl_ms = turn_ttl
  end
  if vim.g.agent_type_require_turn ~= nil then
    S.require_turn = vim.g.agent_type_require_turn ~= 0 and vim.g.agent_type_require_turn ~= false
  end
  S.poll_ms = vim.g.agent_type_poll_ms or S.poll_ms
  S.notify_debounce_ms = vim.g.agent_type_notify_debounce_ms or S.notify_debounce_ms
  S.keep_responses = vim.g.agent_type_keep_responses or S.keep_responses
  S.typing_ms = vim.g.agent_type_typing_ms or S.typing_ms
  S.typing_cap_ms = vim.g.agent_type_typing_cap_ms or S.typing_cap_ms
end

local function define_highlights()
  api.nvim_set_hl(0, "AgentTypeRegion", { default = true, bg = "#2e3b47", ctermbg = 8 })
  api.nvim_set_hl(0, "AgentTypeRegionApprove", { default = true, bg = "#4a3b26", ctermbg = 3 })
  api.nvim_set_hl(0, "AgentTypeInterruptedRegion", { default = true, bg = "#4a2626", ctermbg = 8 })
  api.nvim_set_hl(0, "AgentTypePendingHuman", { default = true, bg = "#4a3b26", ctermbg = 3 })
  api.nvim_set_hl(0, "AgentTypeSignAgent", { default = true, fg = "#9ece6a", ctermfg = 2 })
  api.nvim_set_hl(0, "AgentTypeSignInterrupted", { default = true, fg = "#ff5f5f", ctermfg = 9 })
  api.nvim_set_hl(0, "AgentTypeSignBlock", { default = true, fg = "#7aa2f7", ctermfg = 4 })
  api.nvim_set_hl(0, "AgentTypeSignApprove", { default = true, fg = "#e0af68", ctermfg = 3 })
  api.nvim_set_hl(0, "AgentTypeSignPending", { default = true, fg = "#e0af68", ctermfg = 3 })
  api.nvim_set_hl(
    0,
    "AgentTypeSignProcessing",
    { default = true, fg = "#c0caf5", ctermfg = 12, italic = true }
  )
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
    notify(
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
    notify("agent_type: install-mcp failed: " .. vim.trim(out), vim.log.levels.ERROR)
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
  notify(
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
    if register_mcp(root, which) then
      S.mcp_decided = true
    end
    return
  end
  local labels = {
    claude = "claude code (.mcp.json)",
    opencode = "opencode (.opencode/opencode.json)",
    all = "both",
    none = "none: no MCP this session",
  }
  vim.ui.select({ "claude", "opencode", "all", "none" }, {
    prompt = "agent_type: register the MCP for:",
    format_item = function(item)
      return labels[item]
    end,
  }, function(choice)
    if choice and choice ~= "none" and S.active then
      if register_mcp(root, choice) then
        S.mcp_decided = true
      end
    else
      -- not decided: re-running :AgentType while active re-offers the choice
      notify(
        "agent_type: no MCP this session — run :AgentType again to choose",
        vim.log.levels.WARN
      )
    end
  end)
end

function M.start(opts)
  opts = opts or {}
  if S.active then
    notify("agent_type: session already active", vim.log.levels.WARN)
    return false
  end
  local mode = opts.mode or vim.g.agent_type_mode or (S.mode ~= "auto" and S.mode or nil) or "auto"
  if mode ~= "auto" and mode ~= "approve" then
    notify("agent_type: mode must be 'auto' or 'approve'", vim.log.levels.ERROR)
    return false
  end
  local dir = vim.fn.fnamemodify(opts.dir or vim.g.agent_type_dir or util.default_dir(), ":p")
  -- the session dir (and the shared root above it) hold buffer text: private
  local private = dir
  if vim.fn.fnamemodify(dir, ":t") == "type-with-me" then
    private = vim.fn.fnamemodify(dir, ":h")
  end
  local ok, err = util.mkdir_private(dir, private)
  if not ok then
    notify(err, vim.log.levels.ERROR)
    return false
  end
  -- two nvims in one session dir would silently clobber each other: refuse
  -- while the previous owner's heartbeat is fresh and its pid is alive
  -- (a crashed session's state is taken over cleanly, as before). The
  -- atomic owner lock claimed below is the authoritative race-free guard;
  -- this is the friendly early refusal. Freshness is wall-clock age.
  local existing = util.read_json(dir .. "/state.json")
  if type(existing) == "table" and existing.active and type(existing.pid) == "number" then
    local stat = uv.fs_stat(dir .. "/state.json")
    local fresh = stat and (os.time() - (stat.mtime.sec + stat.mtime.nsec / 1e9) < 3)
    local kok, kres, kerr = pcall(uv.kill, existing.pid, 0)
    local alive = existing.pid ~= vim.fn.getpid()
      and kok
      and (kres == true or kres == 0 or kerr == "EPERM")
    if fresh and alive then
      notify("agent_type: session dir in use (pid " .. existing.pid .. ")", vim.log.levels.ERROR)
      return false
    end
  end
  -- the agent runs where nvim runs (docker mode: on the host, not checkable here)
  if not os.getenv("ATM_HOST_REPO") then
    local cli = util.plugin_root() .. "/bin/atm"
    if vim.fn.filereadable(cli) ~= 1 and vim.fn.executable("atm") ~= 1 then
      notify("agent_type: agent CLI not found at " .. cli, vim.log.levels.ERROR)
      return false
    end
    if vim.fn.executable("python3") ~= 1 then
      notify("agent_type: python3 is required by " .. cli, vim.log.levels.ERROR)
      return false
    end
  end

  -- Claim the owner lock atomically before touching any session files: a
  -- racing second start loses here even if both passed the check above.
  -- A stale lock (dead owner pid or old mtime) is taken over.
  local owner_path = dir .. "/owner.json"
  local function try_lock()
    local fd = uv.fs_open(owner_path, "wx", 448)
    if not fd then
      return false
    end
    local payload = vim.json.encode({ pid = vim.fn.getpid() })
    local wok = uv.fs_write(fd, payload, 0)
    uv.fs_close(fd)
    if wok ~= #payload then
      util.unlink(owner_path) -- never leave an empty/short lock behind
      return false
    end
    return true
  end
  if not try_lock() then
    -- Contention: the winner may be between wx-create and pid-write, so an
    -- unreadable lock is not yet a stale one — poll it briefly for a pid.
    -- A lock that stays unreadable/corrupt while fresh fails CLOSED: some
    -- owner is (or just was) writing it; it ages out within seconds once
    -- its owner is gone because nothing refreshes a dead owner's mtime.
    local function lock_pid()
      local st = uv.fs_stat(owner_path)
      if not st or st.size > 65536 then
        return nil -- missing, or garbage too big to be a lock: don't read it whole
      end
      return lock_pid_of(util.read_json(owner_path))
    end
    local function lock_sig()
      local st = uv.fs_stat(owner_path)
      return st
        and (tostring(st.ino) .. ":" .. st.size .. ":" .. st.mtime.sec .. ":" .. st.mtime.nsec)
    end
    local function lock_fresh()
      local st = uv.fs_stat(owner_path)
      return st and (os.time() - (st.mtime.sec + st.mtime.nsec / 1e9) < 3)
    end
    local pid = lock_pid()
    for _ = 1, 40 do
      if pid then
        break
      end
      vim.wait(50)
      pid = lock_pid()
    end
    -- capture the lock's signature BEFORE judging it: a heartbeat utime
    -- landing between judgement and capture would otherwise be captured
    -- as current and we'd unlink a live owner's lock below
    local sig = lock_sig()
    if pid == nil and pid ~= vim.fn.getpid() and lock_fresh() then
      notify(
        "agent_type: session dir in use (owner lock unreadable — "
          .. "if no session is running, wait a few seconds and retry)",
        vim.log.levels.ERROR
      )
      return false
    end
    local alive = false
    if pid and pid ~= vim.fn.getpid() then
      local kok, kres, kerr = pcall(uv.kill, pid, 0)
      alive = kok and (kres == true or kres == 0 or kerr == "EPERM")
    end
    if lock_fresh() and alive then
      notify("agent_type: session dir in use (pid " .. tostring(pid) .. ")", vim.log.levels.ERROR)
      return false
    end
    -- takeover only the exact lock we just judged: if it changed under us
    -- (a new owner arrived or beat), back off instead of unlinking theirs;
    -- re-read the pid too (a swap in the judgement window applies the old
    -- pid's verdict to the new owner's lock otherwise)
    if sig ~= lock_sig() or lock_pid() ~= pid then
      notify("agent_type: session dir in use (concurrent start)", vim.log.levels.ERROR)
      return false
    end
    util.unlink(owner_path) -- stale or dead owner: take over
    if not try_lock() then
      notify("agent_type: session dir in use (concurrent start)", vim.log.levels.ERROR)
      return false
    end
  end
  -- verify the lock on disk is still ours before any destructive start
  -- step (a heartbeat repair could have stolen/recreated it mid-acquire)
  if lock_pid_of(util.read_json(owner_path)) ~= vim.fn.getpid() then
    notify("agent_type: session dir in use (concurrent start)", vim.log.levels.ERROR)
    return false
  end
  S.owner_path = owner_path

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
  S.mode = mode
  S.buffers = {}
  S.ticks = {}
  S.changes = {}
  S.regions = {}
  S.region_seq = 0
  S.turn = nil
  S.turn_seq = 0
  S.last_note = nil
  S.last_change_buf = nil
  S.change_seq = 0
  S.pending = {}
  S.notify_count = 0
  S.started_at = util.now()
  S.interrupted = false
  S.superseded = false
  S.lock_repair_since = nil
  S.lock_ok_at = nil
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
  util.write_file(dir .. "/notifications.jsonl", "")
  write_changes()

  S.ns = api.nvim_create_namespace("agent_type")
  S.human_ns = api.nvim_create_namespace("agent_type_human")
  S.agent_ns = api.nvim_create_namespace("agent_type_agent")
  S.anchor_ns = api.nvim_create_namespace("agent_type_anchor")
  define_highlights()
  for _, buf in ipairs(api.nvim_list_bufs()) do
    pcall(api.nvim_buf_clear_namespace, buf, S.ns, 0, -1)
    pcall(api.nvim_buf_clear_namespace, buf, S.human_ns, 0, -1)
    pcall(api.nvim_buf_clear_namespace, buf, S.agent_ns, 0, -1)
    pcall(api.nvim_buf_clear_namespace, buf, S.anchor_ns, 0, -1)
  end
  -- (signcolumn=no is appended to the "live on" message below: a separate
  -- early notify would be instantly replaced by it in the shared float)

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
      if not S.buffers[buf] then
        return
      end
      -- :saveas renamed this buffer: refresh the frozen identities agents
      -- see, and drop any empty same-named placeholder buffer :saveas left
      -- behind (sharing it would make `atm cat <name>` return empty)
      local fresh = buffer_obj(buf)
      for _, region in ipairs(S.regions) do
        if region.buf == buf then
          region.buffer = fresh
        end
      end
      local any_change = false
      for _, ch in ipairs(S.changes) do
        if ch.buf == buf then
          ch.buffer = fresh
          any_change = true
        end
      end
      if any_change then
        write_changes()
      end
      for _, p in pairs(S.pending) do
        if p.buffer.nr == buf then
          p.buffer = fresh
        end
      end
      local ghosts = {}
      for other in pairs(S.buffers) do
        if
          other ~= buf
          and api.nvim_buf_is_valid(other)
          and api.nvim_buf_get_name(other) == fresh.name
          and api.nvim_buf_line_count(other) == 1
          and (api.nvim_buf_get_lines(other, 0, 1, false)[1] or "") == ""
          and not api.nvim_get_option_value("modified", { buf = other })
        then
          ghosts[#ghosts + 1] = other
        end
      end
      write_snapshot(buf)
      write_state()
      for _, other in ipairs(ghosts) do
        unshare_buffer(other, false)
      end
    end,
  })
  api.nvim_create_autocmd("BufReadPost", {
    group = S.augroup,
    callback = function(ev)
      local buf = tonumber(ev.buf)
      if S.unload_pending then
        S.unload_pending[buf] = nil
      end
      if S.unload_timers and S.unload_timers[buf] then
        S.unload_timers[buf]:stop()
        S.unload_timers[buf]:close()
        S.unload_timers[buf] = nil
      end
      -- token-guard the scheduled settle: a BufUnload landing after this
      -- BufReadPost (e.g. :e! then :bd! in one tick) invalidates it, and
      -- the settle must not cancel that newer unload's deferral
      S.reload_tokens = S.reload_tokens or {}
      local token = {}
      S.reload_tokens[buf] = token
      vim.schedule(function()
        if not S.active or S.reload_tokens[buf] ~= token then
          return
        end
        S.reload_tokens[buf] = nil
        if S.buffers[buf] then
          settle_reload(buf)
        elseif is_shareable(buf) then
          share_buffer(buf)
        end
      end)
    end,
  })
  api.nvim_create_autocmd("BufUnload", {
    group = S.augroup,
    callback = function(ev)
      -- Defer the unshare by 100ms: a reload (:e!/autoread) fires
      -- BufReadPost right after, and settle_reload (with reload-labelled
      -- notifications) should win over the buffer-closed path. A real
      -- close never re-reads, so the deferred unshare runs as before.
      local buf = tonumber(ev.buf)
      S.unload_pending = S.unload_pending or {}
      S.unload_timers = S.unload_timers or {}
      if S.reload_tokens then
        S.reload_tokens[buf] = nil -- invalidate any queued reload settle
      end
      S.unload_pending[buf] = true
      if S.unload_timers[buf] then
        S.unload_timers[buf]:stop()
        S.unload_timers[buf]:close()
      end
      local timer = uv.new_timer()
      S.unload_timers[buf] = timer
      timer:start(
        100,
        0,
        vim.schedule_wrap(function()
          timer:close()
          if S.unload_timers[buf] == timer then
            S.unload_timers[buf] = nil
          end
          if S.unload_pending[buf] then
            S.unload_pending[buf] = nil
            unshare_buffer(buf)
          end
        end)
      )
    end,
  })
  -- A wipeout is an unambiguous close (no reload follows it), unlike
  -- BufUnload: unshare immediately so no deferred path ever publishes
  -- state for an invalid buffer handle.
  api.nvim_create_autocmd("BufWipeout", {
    group = S.augroup,
    callback = function(ev)
      local buf = tonumber(ev.buf)
      if S.unload_pending then
        S.unload_pending[buf] = nil
      end
      if S.unload_timers and S.unload_timers[buf] then
        S.unload_timers[buf]:stop()
        S.unload_timers[buf]:close()
        S.unload_timers[buf] = nil
      end
      if S.reload_tokens then
        S.reload_tokens[buf] = nil
      end
      if S.buffers[buf] then
        unshare_buffer(buf)
      end
    end,
  })
  api.nvim_create_autocmd("VimLeavePre", {
    group = S.augroup,
    callback = function()
      M.stop("nvim_exit")
    end,
  })
  -- Saving settles a buffer's regions — but only a save of the buffer's own
  -- file: `:w! <otherpath>` leaves it modified, and its marks must stay.
  -- Sticky/interrupted gutters clear; a pending approve edit becomes
  -- sticky (saving is keeping what is in the buffer, settled or not, and
  -- the mark must not keep insisting otherwise). A save mid-drip persists
  -- partial agent text: warn, but do not pretend otherwise.
  api.nvim_create_autocmd("BufWritePost", {
    group = S.augroup,
    callback = function(ev)
      local buf = tonumber(ev.buf)
      -- a burst landing just before :w is saved text: announce it now —
      -- unless a drip on this buffer is in flight/stopping, where the
      -- flush would record partial agent text as the human's change;
      -- the debounce timer flushes it after the write settles instead
      if not (S.drip and S.drip.buf == buf) then
        flush_notify(buf)
      end
      if S.drip and S.drip.buf == buf then
        notify("agent_type: saved mid-write (partial)", vim.log.levels.WARN)
        if S.drip then
          S.drip.saved_mid_drip = true
        end
        return
      end
      if api.nvim_get_option_value("modified", { buf = buf }) then
        return -- :w! <otherpath>: written elsewhere, this buffer is not saved
      end
      local settled, cleared = {}, {}
      for _, region in ipairs(S.regions) do
        if region.buf == buf then
          if region.status == "pending" then
            settled[#settled + 1] = region
          elseif region.status == "sticky" or region.status == "interrupted" then
            cleared[#cleared + 1] = region
          end
        end
      end
      if #settled == 0 and #cleared == 0 then
        return
      end
      vim.schedule(function()
        for _, region in ipairs(settled) do
          if find_region(region.id) and region.status == "pending" then
            region.status = "sticky"
            log_notification("edit_saved", { region = region.id, buffer = region.buffer })
            log_event("edit_saved", string.format("region=%d buf=%d", region.id, buf))
          end
        end
        for _, region in ipairs(cleared) do
          if find_region(region.id) then
            remove_region(region)
          end
        end
        write_state()
        redraw()
      end)
    end,
  })
  -- approve mode: hovering the cursor in a pending region offers the
  -- approve/undo commands in place
  api.nvim_create_autocmd("CursorMoved", {
    group = S.augroup,
    callback = function()
      pcall(update_hint)
    end,
  })
  api.nvim_create_autocmd({ "WinEnter", "VimResized" }, {
    group = S.augroup,
    callback = function()
      pcall(update_hint)
    end,
  })
  api.nvim_create_autocmd("ColorScheme", {
    group = S.augroup,
    callback = function()
      define_highlights()
    end,
  })
  api.nvim_create_autocmd("OptionSet", {
    group = S.augroup,
    pattern = "signcolumn",
    callback = function()
      if vim.o.signcolumn == "no" then
        notify("agent_type: signcolumn=no hides gutter signs", vim.log.levels.WARN)
      end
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
  local shared = #shared_buffers()
  log_event("session_start", string.format("buffers=%d", shared))
  log_notification("session_start", { buffers = shared })
  local live_msg = string.format("agent_type: live on %d buffer(s) (%s)", shared, S.mode)
  if vim.o.signcolumn == "no" then
    live_msg = live_msg .. "; signcolumn=no hides gutter signs"
    notify(live_msg, vim.log.levels.WARN)
  else
    notify(live_msg)
  end
  S.mcp_decided = false
  wire_mcp()
  return true
end

function M.stop(reason, opts)
  if not S.active then
    return
  end
  opts = opts or {}
  -- If the dir was taken over (frozen owner, partition), this stop must
  -- not publish over the survivor: no state overwrite, no buffers/ rmdir,
  -- and no draining of requests the survivor should answer.
  local foreign = false
  do
    local own = util.read_json(S.dir .. "/state.json")
    local owner = util.read_json(S.dir .. "/owner.json")
    local owner_pid = lock_pid_of(owner)
    local own_pid = type(own) == "table" and own.pid
    if owner_pid and owner_pid ~= vim.fn.getpid() then
      foreign = true
    elseif
      not owner_pid
      and type(own) == "table"
      and type(own.session) == "string"
      and own.session ~= S.session
    then
      -- same token fallback as owner_foreign(): a successor that took
      -- over and stopped cleanly leaves inactive state (no pid field)
      -- under its token — don't overwrite that audit record with ours
      foreign = true
    elseif own_pid and own_pid ~= vim.fn.getpid() and own.session ~= S.session then
      foreign = true
    end
  end
  local undone = 0
  local kept = 0
  -- a write still being typed fails cleanly; :AgentTypeStop puts it back
  if S.drip then
    undone = undone + 1
    kept = kept + 1
    stop_write(S.drip, "session_stopped", "the human stopped the session", opts.restore ~= false)
  end
  for _, region in ipairs(S.regions) do
    if region.status == "pending" then
      kept = kept + 1
    end
  end
  -- pending approve-mode edits were never settled: stopping puts them back
  -- too (unless stop! said keep everything)
  if opts.restore ~= false then
    local pend = {}
    for _, region in ipairs(S.regions) do
      if region.status == "pending" then
        pend[#pend + 1] = region
      end
    end
    for _, region in ipairs(pend) do
      if find_region(region.id) and undo_region_edit(region) then
        remove_region(region)
        undone = undone + 1
      end
    end
  end
  if foreign then
    for buf in pairs(S.pending) do
      drop_pending(buf)
    end
  else
    flush_all_pending()
  end
  local detail = "the human stopped the session"
  -- drain requests that raced in just before the stop: they must get a
  -- failed tool call, never a silent timeout (a foreign owner's queued
  -- requests are the survivor's to answer, not ours to fail)
  if not foreign then
    for _, name in ipairs(util.list_dir(S.dir, "req-") or {}) do
      local id = name:match("^req%-(.+)%.json$")
      if id then
        respond(
          id,
          { ok = false, error = "session_stopped", detail = detail, revision = S.revision }
        )
      end
      util.unlink(S.dir .. "/" .. name)
    end
  end
  if S.timer then
    S.timer:stop()
    S.timer:close()
    S.timer = nil
  end
  if S.unload_timers then
    for buf, t in pairs(S.unload_timers) do
      t:stop()
      t:close()
      S.unload_timers[buf] = nil
    end
  end
  S.unload_pending = {}
  S.reload_tokens = {}
  if S.augroup then
    pcall(api.nvim_del_augroup_by_name, "AgentType")
    S.augroup = nil
  end
  for _, buf in ipairs(shared_buffers()) do
    unshare_buffer(buf, false, not foreign)
  end
  if S.owner_path then
    local rec = util.read_json(S.owner_path)
    if type(rec) == "table" and tonumber(rec.pid) == vim.fn.getpid() then
      util.unlink(S.owner_path)
    end
    S.owner_path = nil
  end
  -- the MCP lives as long as the session: unwire what the start wired —
  -- unless a successor owns the dir now: unwiring would delete ITS setup
  if S.mcp and not foreign then
    unwire_mcp(S.mcp)
    save_mcp_record()
  end
  S.mcp = nil
  local dir = S.dir
  close_turn()
  S.active = false
  S.interrupted = false
  S.last_note = nil
  if not foreign then
    -- a stale buffer snapshot would mislead an agent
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
  else
    log_event("stop_superseded", "another session owns " .. dir .. "; left its state alone")
  end
  -- later notifies must not journal into the ended session's events.log
  S.dir = nil
  local msg = "agent_type: stopped (" .. (reason or "ok") .. ")"
  if undone > 0 and opts.restore ~= false then
    msg = msg .. string.format("; undid %d unsettled edit(s) (! keeps them)", undone)
  elseif kept > 0 and opts.restore == false then
    msg = msg .. string.format("; kept %d unsettled edit(s)", kept)
  end
  notify(msg)
end

-- :'<,'>AgentType [prompt] — tell the agent about the marked lines (or,
-- without a range, the cursor line), with an optional prompt. It becomes a
-- change like any typed one, carrying the prompt. Starts the session when
-- none is running.
function M.ask(prompt, range)
  if not S.active then
    if not M.start() then
      return false
    end
  end
  local buf = api.nvim_get_current_buf()
  if not S.buffers[buf] then
    notify("agent_type: this buffer is not shared", vim.log.levels.WARN)
    return false
  end
  flush_all_pending() -- typing just before the ask is recorded before the ask joins it
  local first, last
  if range then
    first, last = range[1], range[2]
  else
    first = api.nvim_win_get_cursor(0)[1]
    last = first
  end
  local ch = upsert_change(buf, first, last)
  if not ch then
    return false
  end
  -- an ask that lands on an unread change adds its prompt to the one there
  if prompt and prompt ~= "" and prompt ~= ch.prompt then
    ch.prompt = ch.prompt and (ch.prompt .. "\n" .. prompt) or prompt
  end
  -- a directed prompt counts as consumed the moment it is sent: it opens a
  -- turn without consuming buffer text (the prompt is metadata, not text)
  local ask_prompt = ch.prompt
  if ask_prompt and not S.turn and S.require_turn ~= false then
    ch.prompt = nil
    open_turn("prompt", ch, ask_prompt)
  end
  write_changes()
  log_notification("human_ask", {
    buffer = buffer_obj(buf),
    firstline = ch.first,
    lastline = ch.last,
    change = ch.id,
    prompt = ask_prompt,
  })
  log_event("human_ask", string.format("buf=%d lines %d-%d: %s", buf, first, last, prompt or ""))
  notify(string.format("agent_type: sent lines %d-%d to the agent", ch.first, ch.last))
  return true
end

function M.set_mode(mode)
  if mode ~= "auto" and mode ~= "approve" then
    return false
  end
  S.mode = mode
  vim.g.agent_type_mode = mode
  if S.active then
    write_state()
  end
  log_event("mode", mode)
  notify("agent_type: mode = " .. mode)
  return true
end

function M.mode()
  if not S.active and type(vim.g.agent_type_mode) == "string" then
    return vim.g.agent_type_mode
  end
  return S.mode
end

-- Re-offer MCP wiring when re-running :AgentType in a live session whose
-- wiring was never chosen (cancelled popup); a no-op once decided/wired.
function M.wire_mcp()
  if not S.active then
    return false
  end
  if S.mcp or S.mcp_decided then
    notify("agent_type: session already active")
    return false
  end
  wire_mcp()
  return true
end

-- The prompt-free message path (see notify above), for plugin commands.
M.notify = notify

-- :AgentTypeApprove settles the pending region under the cursor; approved
-- text is ordinary buffer text (no mark). "(N pending in other.txt:
-- :AgentTypeApprove all)" when pending edits live in other buffers, else "".
local function pending_elsewhere_text()
  local cur = api.nvim_get_current_buf()
  local n, first = 0, nil
  for _, region in ipairs(S.regions) do
    if region.status == "pending" and region.buf ~= cur then
      n = n + 1
      first = first or region
    end
  end
  if not first then
    return ""
  end
  return string.format(
    " (%d pending in %s: :AgentTypeApprove all)",
    n,
    first.buffer.bufname ~= "" and first.buffer.bufname or "?"
  )
end

-- Settle a pending region whose text no longer matches: native undo back
-- to `expect` (removed, edit_undone), a genuine human takeover (sticky
-- at the current text), or anchors lost to a reload/close racing us
-- (dropped; the buffer text is whatever the reload left).
-- Returns "undone" | "takeover" | "dropped" | "pending".
decide_pending = function(region)
  local buf = region.buf
  local txt = region_text(region)
  S.last_undone_at = nil
  if txt == nil then
    -- anchors died (reload/close raced us): the region is gone either way
    remove_region(region)
    log_notification(
      "edit_dropped",
      { region = region.id, buffer = region.buffer, reason = "anchors_lost" }
    )
    log_event("edit_dropped", string.format("region=%d buf=%d", region.id, buf))
    write_state()
    return "dropped"
  end
  local drip_txt = nil
  if region.drip_left and region.drip_right then
    local dl = mark_pos(buf, region.drip_left)
    local dr = mark_pos(buf, region.drip_right)
    if dl and dr then
      drip_txt = ops.range_text(lines_of(buf), dl, dr)
    end
  end
  if txt == region.expect or drip_txt == region.expect then
    remove_region(region)
    S.last_undone_at = uv.now()
    log_notification("edit_undone", { region = region.id, buffer = region.buffer })
    log_event("edit_undone", string.format("region=%d buf=%d", region.id, buf))
    write_state()
    notify("agent_type: pending edit undone", vim.log.levels.INFO)
    return "undone"
  end
  if txt ~= region.final_text then
    region.status = "sticky"
    region.final_text = txt
    log_notification("edit_takeover", { region = region.id, buffer = region.buffer })
    log_event("edit_takeover", string.format("region=%d buf=%d", region.id, buf))
    write_state()
    notify("agent_type: pending edit taken over", vim.log.levels.INFO)
    return "takeover"
  end
  return "pending"
end

-- `id` is for programmatic callers/tests only: the user commands are
-- strictly cursor-scoped (`wanted` filters which statuses qualify).
local function pick_region(id, wanted)
  local region = id and find_region(id) or region_at_cursor(api.nvim_get_current_buf(), wanted)
  if region and wanted and not wanted[region.status] then
    return nil -- an explicit id must still match the command's states
  end
  return region
end

-- Settle one pending region as approved (the text stays, the mark goes).
-- Returns true, or false plus the reason it could not.
local function approve_region(region)
  -- settle a deferred undo/takeover verdict first, synchronously: never
  -- approve an edit that native undo already took back or the human
  -- has since taken over
  local verdict = decide_pending(region)
  if verdict ~= "pending" then
    return false, verdict
  end
  region.status = "sticky"
  mark_region(region)
  log_notification("edit_approved", { region = region.id, buffer = region.buffer })
  log_event("edit_approved", string.format("region=%d", region.id))
  write_state()
  return true
end

local APPROVE_REFUSALS = {
  undone = "that edit was already undone",
  takeover = "that edit was taken over — nothing to approve",
  dropped = "that edit was dropped (buffer changed underneath)",
}

function M.approve_edit(id)
  if not S.active then
    return false
  end
  local region = pick_region(id, { pending = true })
  if not region then
    local hint = pending_elsewhere_text()
    if hint == "" and S.last_undone_at and uv.now() - S.last_undone_at < 10000 then
      hint = " (the pending edit was just undone)"
    end
    notify("agent_type: no pending agent edit there" .. hint, vim.log.levels.WARN)
    return false
  end
  local ok, why = approve_region(region)
  update_hint()
  if not ok then
    notify(
      "agent_type: " .. (APPROVE_REFUSALS[why] or "could not approve that edit"),
      vim.log.levels.WARN
    )
    return false
  end
  notify("agent_type: agent edit approved")
  return true
end

-- :AgentTypeApprove all — every pending region, in every shared buffer.
function M.approve_all()
  if not S.active then
    return false
  end
  local n = 0
  for _, region in ipairs(vim.list_extend({}, S.regions)) do
    if region.status == "pending" and find_region(region.id) == region then
      if approve_region(region) then
        n = n + 1
      end
    end
  end
  update_hint()
  if n == 0 then
    notify("agent_type: no pending edits to approve", vim.log.levels.WARN)
    return false
  end
  notify(string.format("agent_type: approved %d edit(s)", n))
  return true
end

-- Undo one region. Returns "undone" (text put back), "settled" (a deferred
-- verdict already settled it: nothing left to do) or "failed".
local function undo_one(region)
  if region.status == "pending" then
    -- a deferred verdict may already have settled it (undo/takeover):
    -- undone/dropped need no action; takeover made it sticky, which undo handles
    local verdict = decide_pending(region)
    if verdict == "undone" or verdict == "dropped" then
      return "settled"
    end
  end
  if not undo_region_edit(region) then
    return "failed"
  end
  remove_region(region)
  S.revision = S.revision + 1
  log_notification("edit_undone", { region = region.id, buffer = region.buffer })
  log_event("edit_undone", string.format("region=%d buf=%d", region.id, region.buf))
  write_snapshot(region.buf)
  write_state()
  return "undone"
end

-- :AgentTypeUndo — take back the agent edit under the cursor (pending in
-- approve mode, or a settled one), keeping the human's own insertions.
function M.undo_edit(id)
  if not S.active then
    return false
  end
  local region = pick_region(id, { pending = true, sticky = true })
  if not region then
    notify("agent_type: no agent edit there" .. pending_elsewhere_text(), vim.log.levels.WARN)
    return false
  end
  local result = undo_one(region)
  redraw()
  if result == "failed" then
    notify("agent_type: could not undo that edit", vim.log.levels.ERROR)
    return false
  end
  if result == "settled" then
    return false -- decide_pending already explained what happened
  end
  notify("agent_type: agent edit undone")
  return true
end

-- :AgentTypeUndo all — every pending region, in every shared buffer.
function M.undo_all()
  if not S.active then
    return false
  end
  local n = 0
  for _, region in ipairs(vim.list_extend({}, S.regions)) do
    if region.status == "pending" and find_region(region.id) == region then
      if undo_one(region) == "undone" then
        n = n + 1
      end
    end
  end
  redraw()
  if n == 0 then
    notify("agent_type: no pending edits to undo", vim.log.levels.WARN)
    return false
  end
  notify(string.format("agent_type: undid %d edit(s)", n))
  return true
end

function M.active()
  return S.active
end

-- The claimed/editing regions (for the demo recorder's/agent probe).
function M.regions()
  return S.regions
end

return M
