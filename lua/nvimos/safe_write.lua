-- Replace a file's bytes so that a failure (full disk, a killed Neovim) leaves the old file: the
-- text goes to a temp file beside it first, which then takes its place.
local uv = vim.uv

local M = {}

local function write_all(fd, data)
  local off = 0
  while off < #data do
    local n, err = uv.fs_write(fd, data:sub(off + 1), off)
    if not n or n == 0 then
      return nil, err or 'short write'
    end
    off = off + n
  end
  return true
end

local function put(path, flags, data)
  local fd, err = uv.fs_open(path, flags, 438)
  if not fd then
    return nil, err
  end
  local ok, werr = write_all(fd, data)
  if ok then
    ok, werr = uv.fs_ftruncate(fd, #data)
  end
  uv.fs_close(fd)
  return ok, werr
end

--- Write `data` to `full`. `in_place`: keep the file itself on Windows, where replacing it would
--- drop attributes such as Hidden; the temp file then only proves there is room.
--- Returns true, or nil and the reason.
function M.write(full, data, in_place)
  local real = uv.fs_realpath(full) or full
  local st = uv.fs_stat(real)
  local tmp = real .. '.nvimos-tmp'
  local ok, err = put(tmp, 'w', data)
  if not ok then
    uv.fs_unlink(tmp)
    return nil, err
  end
  if st then
    uv.fs_chmod(tmp, st.mode % 4096)
  end
  if not (in_place and st and vim.fn.has('win32') == 1) and uv.fs_rename(tmp, real) then
    return true
  end
  -- the file is held open, or has to stay itself: write into it
  uv.fs_unlink(tmp)
  return put(real, st and 'r+' or 'w', data)
end

return M
