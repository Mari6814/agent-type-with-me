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

-- Characters of `now` that are not part of `was`. With the text the agent
-- typed as `was` and the current block as `now`, this is exactly what the
-- human typed inside the agent's block (common prefix and suffix are trimmed
-- first, so the alignment only ever runs on the small edited middle).
function M.human_insertions(was, now)
  local limit = math.min(#was, #now)
  local p = 0
  while p < limit and was:byte(p + 1) == now:byte(p + 1) do
    p = p + 1
  end
  local s = 0
  while s < limit - p and was:byte(#was - s) == now:byte(#now - s) do
    s = s + 1
  end
  local wm = was:sub(p + 1, #was - s)
  local nm = now:sub(p + 1, #now - s)
  if wm == "" then
    return nm
  end
  if nm == "" then
    return ""
  end
  if #wm * #nm > 250000 then
    -- too large to align: keep everything rather than risk human text
    return nm
  end
  local n, m = #wm, #nm
  local dp = {}
  for i = 0, n + 1 do
    dp[i] = {}
  end
  for i = n, 1, -1 do
    for j = m, 1, -1 do
      if wm:byte(i) == nm:byte(j) then
        dp[i][j] = 1 + (dp[i + 1][j + 1] or 0)
      else
        dp[i][j] = math.max(dp[i + 1][j] or 0, dp[i][j + 1] or 0)
      end
    end
  end
  local out = {}
  local i, j = 1, 1
  while i <= n and j <= m do
    if wm:byte(i) == nm:byte(j) then
      i, j = i + 1, j + 1
    elseif (dp[i + 1][j] or 0) >= (dp[i][j + 1] or 0) then
      i = i + 1
    else
      out[#out + 1] = nm:sub(j, j)
      j = j + 1
    end
  end
  while j <= m do
    out[#out + 1] = nm:sub(j, j)
    j = j + 1
  end
  return table.concat(out)
end

return M
