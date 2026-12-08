-- Files of the repo for the GUI's Tasks mode (OpenSpec, Backlog.md). Generic on purpose: the app
-- parses; this lists, reads, edits through buffers, moves and creates. Paths are relative to the
-- planning folder (the repo root, or the folder its `.nvimos` names; see tracking.lua), with forward
-- slashes.
local repo = require('nvimos.tracking')
local api = vim.api

local M = {}

local function rel(root, full)
  full = vim.fs.normalize(full)
  if full:lower():sub(1, #root + 1) == (root .. '/'):lower() then
    return full:sub(#root + 2)
  end
  return full
end

local function loaded_buf(full)
  local want = vim.fs.normalize(full):lower()
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.fs.normalize(api.nvim_buf_get_name(buf)):lower() == want then
      return buf
    end
  end
end

--- Every file under the given dirs (relative to the planning folder): { { path, size, mtime } }, sorted.
--- Missing dirs are skipped.
function M.list(dirs)
  local root = repo.root()
  local out = {}
  for _, dir in ipairs(dirs) do
    local base = vim.fs.joinpath(root, dir)
    if vim.fn.isdirectory(base) == 1 then
      for name, kind in vim.fs.dir(base, { depth = 20 }) do
        if kind == 'file' then
          local full = vim.fs.joinpath(base, name)
          local st = vim.uv.fs_stat(full)
          out[#out + 1] = {
            path = rel(root, full),
            size = st and st.size or 0,
            mtime = st and st.mtime.sec or 0,
          }
        end
      end
    end
  end
  table.sort(out, function(a, b)
    return a.path < b.path
  end)
  return out
end

-- Reload an unmodified buffer whose file changed on disk since it was read, without the question
-- Neovim would ask (an RPC call would hang on it). True when it was behind.
local function catch_up(buf)
  if vim.bo[buf].modified then
    return false
  end
  local stale = false
  local id = api.nvim_create_autocmd('FileChangedShell', {
    buffer = buf,
    callback = function()
      local why = vim.v.fcs_reason
      stale = stale or why == 'changed' or why == 'conflict'
      vim.v.fcs_choice = ''
    end,
  })
  api.nvim_buf_call(buf, function()
    vim.cmd('setlocal noautoread')
    pcall(vim.cmd, 'checktime ' .. buf)
    vim.cmd('setlocal autoread<')
  end)
  api.nvim_del_autocmd(id)
  if stale then
    api.nvim_buf_call(buf, function()
      vim.cmd('silent edit!')
    end)
  end
  return stale
end

--- Contents of files: { { path, exists, lines, buffer } }. A loaded buffer wins over the disk, so
--- unsaved edits in Neovim show up (buffer = true). One without edits is brought up to date first.
function M.read(paths)
  local out = {}
  for _, p in ipairs(paths) do
    local full = repo.path(p)
    local buf = loaded_buf(full)
    if buf then
      catch_up(buf)
      out[#out + 1] = { path = p, exists = true, buffer = true, lines = api.nvim_buf_get_lines(buf, 0, -1, false) }
    elseif vim.fn.filereadable(full) == 1 then
      out[#out + 1] = { path = p, exists = true, buffer = false, lines = vim.fn.readfile(full) }
    else
      out[#out + 1] = { path = p, exists = false, buffer = false, lines = {} }
    end
  end
  return out
end

--- Replace line ranges of a file through its buffer, then write it. edits: list of
--- { first, last, lines, expect? } (zero-based, end exclusive). expect: the lines the range must
--- hold now; otherwise the file changed since the client read it and nothing is written.
--- Refuses a buffer with unsaved changes. Returns the new line count.
function M.set_lines(path, edits)
  local full = repo.path(path)
  if vim.fn.filereadable(full) ~= 1 then
    error('nvimos: no such file ' .. path, 0)
  end
  local buf = loaded_buf(full)
  local created = false
  if buf and vim.bo[buf].modified then
    error('nvimos: ' .. path .. ' has unsaved changes in Neovim', 0)
  end
  if buf and catch_up(buf) then
    error('nvimos: ' .. path .. ' changed since it was read; refresh and try again', 0)
  end
  if not buf then
    buf = vim.fn.bufadd(full)
    vim.fn.bufload(buf)
    created = true
  end
  local before = not created and api.nvim_buf_get_lines(buf, 0, -1, false)
  local ok, err = pcall(function()
    local sorted = vim.deepcopy(edits)
    for _, e in ipairs(sorted) do
      if e.expect then
        local now = api.nvim_buf_get_lines(buf, e.first, e.last, false)
        if not vim.deep_equal(now, e.expect) then
          error('nvimos: ' .. path .. ' changed since it was read; refresh and try again', 0)
        end
      end
    end
    table.sort(sorted, function(a, b)
      return a.first > b.first
    end)
    for _, e in ipairs(sorted) do
      api.nvim_buf_set_lines(buf, e.first, e.last, false, e.lines)
    end
    api.nvim_buf_call(buf, function()
      vim.cmd('silent write')
    end)
  end)
  local count = api.nvim_buf_line_count(buf)
  if created then
    if not ok and vim.bo[buf].modified then
      api.nvim_buf_call(buf, function()
        vim.cmd('silent edit!')
      end)
    end
    pcall(api.nvim_buf_delete, buf, { force = true })
  elseif not ok and vim.bo[buf].modified then
    -- the user's own buffer keeps no half of a refused edit
    api.nvim_buf_set_lines(buf, 0, -1, false, before)
    vim.bo[buf].modified = false
  end
  if not ok then
    error(err, 0)
  end
  return count
end

--- Move a file or folder (archiving a change). Loaded, unchanged buffers under it are wiped first;
--- unsaved ones make it refuse.
function M.move(from, to)
  local src, dst = repo.path(from), repo.path(to)
  if not vim.uv.fs_stat(src) then
    error('nvimos: no such file or folder ' .. from, 0)
  end
  if vim.uv.fs_stat(dst) then
    error('nvimos: ' .. to .. ' already exists', 0)
  end
  local prefix = src:lower()
  for _, buf in ipairs(api.nvim_list_bufs()) do
    local name = vim.fs.normalize(api.nvim_buf_get_name(buf)):lower()
    if name == prefix or name:sub(1, #prefix + 1) == prefix .. '/' then
      if vim.bo[buf].modified then
        error('nvimos: unsaved changes in ' .. api.nvim_buf_get_name(buf), 0)
      end
      api.nvim_buf_delete(buf, { force = true })
    end
  end
  vim.fn.mkdir(vim.fs.dirname(dst), 'p')
  local ok, err = vim.uv.fs_rename(src, dst)
  if not ok then
    error('nvimos: move failed: ' .. tostring(err), 0)
  end
  return true
end

--- Create a file; refuses to overwrite.
function M.create(path, lines)
  local full = repo.path(path)
  if vim.uv.fs_stat(full) then
    error('nvimos: ' .. path .. ' already exists', 0)
  end
  vim.fn.mkdir(vim.fs.dirname(full), 'p')
  vim.fn.writefile(lines, full)
  return true
end

--- True when a file or a directory is at path (relative to the planning folder).
function M.path_exists(path)
  return vim.uv.fs_stat(repo.path(path)) ~= nil
end

local function read_all(fd, size)
  if size == 0 then
    return ''
  end
  local parts = {}
  local off = 0
  while off < size do
    local chunk, err = vim.uv.fs_read(fd, size - off, off)
    if not chunk then
      return nil, err
    end
    if chunk == '' then
      break
    end
    parts[#parts + 1] = chunk
    off = off + #chunk
  end
  return table.concat(parts)
end

local function write_all(fd, data)
  local off = 0
  while off < #data do
    local n, err = vim.uv.fs_write(fd, data:sub(off + 1), off)
    if not n or n == 0 then
      return nil, err or 'short write'
    end
    off = off + n
  end
  return true
end

local function bytes_of(data)
  local out = {}
  for i = 1, #data do
    out[i] = data:byte(i)
  end
  return out
end

local function from_bytes(path, bytes)
  local parts = {}
  for i, b in ipairs(bytes or {}) do
    if type(b) ~= 'number' or b < 0 or b > 255 or b ~= math.floor(b) then
      error('nvimos: bad byte in ' .. path, 0)
    end
    parts[i] = string.char(b)
  end
  return table.concat(parts)
end

--- A loaded buffer for this file, or nil. Refuses one with unsaved changes so a restore cannot
--- throw an edit away.
local function unmodified_buf(full, path)
  local buf = loaded_buf(full)
  if buf and vim.bo[buf].modified then
    error('nvimos: ' .. path .. ' has unsaved changes in Neovim', 0)
  end
  return buf
end

--- Exact bytes of a file, or nil when it is missing. Not a line split: a CR stays a CR.
function M.read_bytes(path)
  local full = repo.path(path)
  local fd, err, name = vim.uv.fs_open(full, 'r', 438)
  if not fd then
    if name == 'ENOENT' then
      return nil
    end
    error('nvimos: cannot read ' .. path .. ': ' .. tostring(err), 0)
  end
  local st, serr = vim.uv.fs_fstat(fd)
  if not st then
    vim.uv.fs_close(fd)
    error('nvimos: cannot read ' .. path .. ': ' .. tostring(serr), 0)
  end
  local data, rerr = read_all(fd, st.size)
  vim.uv.fs_close(fd)
  if not data then
    error('nvimos: cannot read ' .. path .. ': ' .. tostring(rerr), 0)
  end
  return bytes_of(data)
end

--- Write bytes exactly, creating parent directories. A loaded buffer with no unsaved changes is
--- reloaded; one with unsaved changes is refused, and nothing is written.
function M.write_bytes(path, bytes)
  local full = repo.path(path)
  local buf = unmodified_buf(full, path)
  local data = from_bytes(path, bytes)
  vim.fn.mkdir(vim.fs.dirname(full), 'p')
  local fd, err = vim.uv.fs_open(full, 'w', 438)
  if not fd then
    error('nvimos: cannot write ' .. path .. ': ' .. tostring(err), 0)
  end
  local ok, werr = write_all(fd, data)
  vim.uv.fs_close(fd)
  if not ok then
    error('nvimos: cannot write ' .. path .. ': ' .. tostring(werr), 0)
  end
  if buf then
    api.nvim_buf_call(buf, function()
      vim.cmd('silent edit!')
    end)
  end
  return true
end

--- Remove a file. Missing is fine. A loaded unmodified buffer is wiped afterwards; unsaved changes
--- are refused and the file stays.
function M.delete_file(path)
  local full = repo.path(path)
  local buf = unmodified_buf(full, path)
  local st = vim.uv.fs_stat(full)
  if st and st.type == 'directory' then
    error('nvimos: ' .. path .. ' is a folder', 0)
  end
  if st then
    local ok, err = vim.uv.fs_unlink(full)
    if not ok then
      error('nvimos: cannot delete ' .. path .. ': ' .. tostring(err), 0)
    end
  end
  if buf then
    api.nvim_buf_delete(buf, { force = true })
  end
  return true
end

local CLIS = { openspec = true, backlog = true }

--- Run the openspec or backlog CLI in the planning folder: { code, stdout, stderr }. code -1 when the
--- tool isn't installed.
function M.cli(cmd, args)
  if not CLIS[cmd] then
    error('nvimos: only ' .. table.concat(vim.tbl_keys(CLIS), ', ') .. ' can run', 0)
  end
  local exe = vim.fn.exepath(cmd)
  if exe == '' then
    return { code = -1, stdout = '', stderr = cmd .. ' is not installed' }
  end
  local argv = { exe }
  vim.list_extend(argv, args or {})
  local ok, r = pcall(function()
    return vim.system(argv, { cwd = repo.root(), text = true }):wait(30000)
  end)
  if not ok then
    return { code = -1, stdout = '', stderr = tostring(r) }
  end
  return { code = r.code, stdout = r.stdout or '', stderr = r.stderr or '' }
end

return M
