-- agent_type.util: filesystem + misc helpers for the agent-type plugin.
-- Every write is atomic (tmp file + rename) so the agent CLI never observes a
-- half-written file.

local M = {}

local uv = vim.uv or vim.loop

local function fail(err, path)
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

function M.mkdir(path)
  -- vimscript mkdir "p" is idempotent (EEXIST is fine) and creates parents
  local ok = pcall(vim.fn.mkdir, path, "p")
  if not ok then
    return fail("mkdir failed", path)
  end
  return nil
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

return M
