-- agent_type.util: filesystem + misc helpers for the agent-type plugin.
-- Every write is atomic (tmp file + rename) so the agent CLI never observes a
-- half-written file.

local M = {}

local uv = vim.uv or vim.loop

local fail = function(err, path)
  return string.format("agent_type: %s (%s)", err or "io error", path)
end

function M.read_file(path)
  local fd, err = uv.fs_open(path, "r", 438)
  if not fd then
    return nil, fail(err, path)
  end
  local stat, serr = uv.fs_fstat(fd)
  if not stat then
    uv.fs_close(fd)
    return nil, fail(serr, path)
  end
  local data, rerr = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  if not data then
    return nil, fail(rerr, path)
  end
  return data
end

function M.write_file(path, data)
  local tmp = path .. ".tmp"
  local fd, err = uv.fs_open(tmp, "w", 438)
  if not fd then
    return fail(err, tmp)
  end
  uv.fs_write(fd, data)
  uv.fs_close(fd)
  local ok, rerr = uv.fs_rename(tmp, path)
  if not ok then
    return fail(rerr, path)
  end
  return nil
end

function M.read_json(path)
  local data, err = M.read_file(path)
  if not data then
    return nil, err
  end
  local ok, obj = pcall(vim.json.decode, data)
  if not ok then
    return nil, fail("invalid JSON", path)
  end
  return obj
end

function M.write_json(path, obj)
  return M.write_file(path, vim.json.encode(obj) .. "\n")
end

function M.append_line(path, line)
  local fd, err = uv.fs_open(path, "a", 438)
  if not fd then
    return fail(err, path)
  end
  uv.fs_write(fd, line .. "\n")
  uv.fs_close(fd)
  return nil
end

-- Sorted names of regular files in dir whose name starts with prefix.
function M.list_dir(dir, prefix)
  local scan, err = uv.fs_scandir(dir)
  if not scan then
    return nil, fail(err, dir)
  end
  local names = {}
  while true do
    local name, kind = uv.fs_scandir_next(scan)
    if name == nil then
      break
    end
    if (kind == "file" or kind == nil) and vim.startswith(name, prefix) then
      table.insert(names, name)
    end
  end
  table.sort(names)
  return names
end

function M.unlink(path)
  local stat = uv.fs_stat(path)
  if not stat then
    return nil
  end
  local ok, err = uv.fs_unlink(path)
  if not ok then
    return fail(err, path)
  end
  return nil
end

-- Remove a directory tree inside the session dir (buffer snapshots).
function M.rmdir(path)
  if uv.fs_stat(path) then
    vim.fn.delete(path, "rf")
  end
  return nil
end

-- Create path (and parents) and make sure `private` is owned by the current
-- user and readable by nobody else: it holds buffer text and nonces.
-- ok, err = mkdir_private(path, private)
function M.mkdir_private(path, private)
  local ok = pcall(vim.fn.mkdir, path, "p", 448)
  if not ok then
    return false, fail("mkdir failed", path)
  end
  local stat = uv.fs_stat(private)
  if not stat or stat.uid ~= uv.getuid() then
    return false, fail("not owned by the current user", private)
  end
  uv.fs_chmod(private, 448)
  return true, nil
end

-- 16 hex chars of randomness: the proof that the agent read the current state.
function M.nonce()
  local f = io.open("/dev/urandom", "rb")
  if f then
    local bytes = f:read(8)
    f:close()
    local out = {}
    for i = 1, #bytes do
      out[i] = string.format("%02x", string.byte(bytes, i))
    end
    return table.concat(out)
  end
  math.randomseed(uv.hrtime() % 2147483647)
  return string.format("%08x%08x", math.random(0, 2147483646), math.random(0, 2147483646))
end

function M.now()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

-- The directory lazy.nvim (or any plugin manager) cloned this plugin into:
-- lua/agent_type/util.lua -> two levels up.
function M.plugin_root()
  local source = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(source, ":p:h:h:h")
end

-- The directory a session is keyed by: the git work tree containing `cwd`
-- (.git file or directory), or `cwd` itself outside a repository. The agent
-- CLI computes the identical key (python/atm_core.py), so nvim and the agent
-- meet even when they were started in different subdirectories.
function M.project_root(cwd)
  local dir = cwd
  while true do
    if uv.fs_stat(dir .. "/.git") then
      return dir
    end
    local parent = vim.fn.fnamemodify(dir, ":h")
    if parent == dir then
      return cwd
    end
    dir = parent
  end
end

-- Readable + unique: <basename>-<sha256(root)[:8]>.
function M.session_key(root)
  local name = vim.fn.fnamemodify(root, ":t")
  if name == "" or name == "/" then
    name = "root"
  end
  name = name:gsub("[^0-9A-Za-z._%-]", "_")
  return name .. "-" .. vim.fn.sha256(root):sub(1, 8)
end

-- Default session dir: $ATM_DIR (explicit override; docker mode sets /state)
-- or ${TMPDIR:-/tmp}/type-with-me/<key>.
function M.default_dir()
  local env_dir = os.getenv("ATM_DIR")
  if env_dir and env_dir ~= "" then
    return env_dir
  end
  -- the temp dir, like python's tempfile.gettempdir(): TMPDIR, TEMP, TMP
  local tmp = os.getenv("TMPDIR") or ""
  if tmp == "" then
    tmp = os.getenv("TEMP") or ""
  end
  if tmp == "" then
    tmp = os.getenv("TMP") or ""
  end
  if tmp == "" then
    tmp = "/tmp"
  end
  return tmp .. "/type-with-me/" .. M.session_key(M.project_root(uv.cwd() or "."))
end

-- Split a string into UTF-8 characters (each as its byte string). Invalid
-- bytes are treated as single-byte characters so splitting never loses bytes.
function M.utf8_chars(s)
  local chars = {}
  local i = 1
  while i <= #s do
    local b = s:byte(i)
    local len = 1
    if b >= 0xF0 then
      len = 4
    elseif b >= 0xE0 then
      len = 3
    elseif b >= 0xC0 then
      len = 2
    end
    if len > 1 then
      local ok = i + len - 1 <= #s
      if ok then
        for j = 1, len - 1 do
          local cb = s:byte(i + j)
          if not cb or cb < 0x80 or cb > 0xBF then
            ok = false
            break
          end
        end
      end
      if not ok then
        len = 1
      end
    end
    chars[#chars + 1] = s:sub(i, i + len - 1)
    i = i + len
  end
  return chars
end

-- Truncate to at most `max` bytes without splitting a UTF-8 character, so
-- the result is always valid UTF-8 when the input is.
function M.truncate_bytes(s, max)
  if #s <= max then
    return s
  end
  local cut = max
  while cut > 0 do
    local b = s:byte(cut)
    if b and b >= 0x80 and b <= 0xBF then
      cut = cut - 1 -- continuation byte: back off to the character's lead
    elseif b and b >= 0xC0 then
      local need = b >= 0xF0 and 4 or (b >= 0xE0 and 3 or 2)
      if cut + need - 1 > max then
        cut = cut - 1 -- the character straddles the cut: drop it whole
      end
      break
    else
      break
    end
  end
  return s:sub(1, cut)
end

-- Characters of `now` that are not part of `was`, character-aligned. With
-- the text the agent typed as `was` and the current block as `now`, this is
-- what the human typed inside the agent's block: an LCS alignment over
-- characters (never bytes, so it cannot emit half a character), emitting
-- every inserted character of each non-matching run — replacement runs
-- therefore keep the human's segment whole instead of filtering it through
-- whatever letters the agent happened to share.
function M.human_insertions(was, now)
  local a_all = M.utf8_chars(was)
  local b_all = M.utf8_chars(now)
  -- trim the common prefix/suffix first: alignments anchored in the middle
  -- are where a full-string LCS misaligns a mid-region insertion (duplicating
  -- the agent's surrounding fragment into the keep set)
  local p = 0
  while p < math.min(#a_all, #b_all) and a_all[p + 1] == b_all[p + 1] do
    p = p + 1
  end
  local s = 0
  while s < math.min(#a_all, #b_all) - p and a_all[#a_all - s] == b_all[#b_all - s] do
    s = s + 1
  end
  local a, b = {}, {}
  for i = p + 1, #a_all - s do
    a[#a + 1] = a_all[i]
  end
  for i = p + 1, #b_all - s do
    b[#b + 1] = b_all[i]
  end
  local n, m = #a, #b
  if n == 0 then
    return table.concat(b)
  end
  if m == 0 then
    return ""
  end
  if n * m > 250000 then
    -- too large to align: keep everything rather than risk human text
    return table.concat(b)
  end
  local dp = {}
  for i = 0, n + 1 do
    dp[i] = {}
  end
  for i = n, 1, -1 do
    for j = m, 1, -1 do
      if a[i] == b[j] then
        dp[i][j] = 1 + (dp[i + 1][j + 1] or 0)
      else
        dp[i][j] = math.max(dp[i + 1][j] or 0, dp[i][j + 1] or 0)
      end
    end
  end
  -- backtrack into an op list (match / delete / insert), then emit the
  -- inserted characters of every non-matching run, in order
  local ops = {}
  local i, j = n, m
  while i > 0 and j > 0 do
    if a[i] == b[j] and dp[i][j] == 1 + (dp[i + 1][j + 1] or 0) then
      ops[#ops + 1] = { kind = "match" }
      i, j = i - 1, j - 1
    elseif (dp[i + 1][j] or 0) >= (dp[i][j + 1] or 0) then
      ops[#ops + 1] = { kind = "delete" }
      i = i - 1
    else
      ops[#ops + 1] = { kind = "insert", ch = b[j] }
      j = j - 1
    end
  end
  while i > 0 do
    ops[#ops + 1] = { kind = "delete" }
    i = i - 1
  end
  while j > 0 do
    ops[#ops + 1] = { kind = "insert", ch = b[j] }
    j = j - 1
  end
  local out = {}
  local k = #ops
  while k >= 1 do
    if ops[k].kind == "match" then
      k = k - 1
    else
      while k >= 1 and ops[k].kind ~= "match" do
        if ops[k].kind == "insert" then
          out[#out + 1] = ops[k].ch
        end
        k = k - 1
      end
    end
  end
  return table.concat(out)
end

return M
