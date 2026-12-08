-- Writes and discards that must not damage the user's text: conflict picks keep bytes and drop the
-- diff3 base, a stale buffer is never written over the disk, a hunk discard takes only the lines
-- shown, and a failed write leaves the old file.
local h = require('helpers')

local function raw(path)
  local f = assert(io.open(path, 'rb'))
  local data = f:read('*a')
  f:close()
  return data
end

local function put(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local f = assert(io.open(path, 'wb'))
  f:write(data)
  f:close()
end

local function call(n, mod, fn, ...)
  return n:lua(("return require('nvimos.%s').%s(...)"):format(mod, fn), ...)
end

local BOM = '\239\187\191'

local function conflict(style_base)
  local base = style_base and '||||||| 1a2b3c4\r\nbase\r\n' or ''
  return '<<<<<<< HEAD\r\nours\r\n' .. base .. '=======\r\ntheirs\r\n>>>>>>> feature\r\ntail'
end

-- Make every write after the first `n` bytes fail, as a full disk does.
local function break_writes(n, bytes)
  n:lua([[
    local real, left = vim.uv.fs_write, ...
    vim.uv.fs_write = function(fd, data, off)
      if left <= 0 then return nil, 'ENOSPC: no space left' end
      local part = data:sub(1, left)
      left = left - #part
      return real(fd, part, off)
    end
  ]], bytes)
end

return {
  {
    'safe writes: a conflict pick keeps CRLF, the BOM and a missing final newline',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      put(d .. '/c.txt', BOM .. conflict(false))
      call(n, 'merge', 'pick', d, 'c.txt', 1, 'theirs')
      h.eq(BOM .. 'theirs\r\ntail', raw(d .. '/c.txt'))
    end,
  },
  {
    'safe writes: a pick drops the diff3 base section',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      put(d .. '/c.txt', conflict(true))
      h.eq({ { ours = { 'ours' }, theirs = { 'theirs' } } }, call(n, 'merge', 'hunks', d, 'c.txt'))
      call(n, 'merge', 'pick', d, 'c.txt', 1, 'ours')
      h.eq('ours\r\ntail', raw(d .. '/c.txt'))
      put(d .. '/c.txt', 'x\n||||||| 1a2b3c4\ny\n')
      local ok, err = pcall(call, n, 'merge', 'add', d, 'c.txt')
      h.ok(not ok and tostring(err):find('conflict marker'), tostring(err))
    end,
  },
  {
    'safe writes: set_lines never writes a stale buffer over a newer file',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'set noautoread')
      n:request('nvim_command', 'edit a.txt')
      put(d .. '/a.txt', 'one\ntwo\nthree\nfour\nfive\nsix from an agent\n')
      local ok, err = pcall(call, n, 'files', 'set_lines', 'a.txt', { { first = 0, last = 1, lines = { 'ONE' }, expect = { 'one' } } })
      h.ok(not ok and tostring(err):find('changed since'), tostring(err))
      h.ok(raw(d .. '/a.txt'):find('six from an agent'), 'the newer text stays')
      -- the buffer caught up, so the next read and edit work
      local r = call(n, 'files', 'read', { 'a.txt' })
      h.eq('six from an agent', r[1].lines[6])
      call(n, 'files', 'set_lines', 'a.txt', { { first = 0, last = 1, lines = { 'ONE' }, expect = { 'one' } } })
      h.eq('ONE\ntwo\nthree\nfour\nfive\nsix from an agent\n', (raw(d .. '/a.txt'):gsub('\r', '')))
    end,
  },
  {
    'safe writes: read shows the disk, not a stale buffer',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'set noautoread')
      n:request('nvim_command', 'edit a.txt')
      put(d .. '/a.txt', 'rewritten by an agent\n')
      h.eq({ 'rewritten by an agent' }, call(n, 'files', 'read', { 'a.txt' })[1].lines)
    end,
  },
  {
    'safe writes: a failed set_lines leaves an open buffer as it was',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'edit a.txt')
      n:request('nvim_command', 'autocmd BufWritePre * throw "no write"')
      local ok = pcall(call, n, 'files', 'set_lines', 'a.txt', { { first = 0, last = 1, lines = { 'ONE' } } })
      h.ok(not ok, 'the write fails')
      h.eq('one', n:request('nvim_buf_get_lines', 0, 0, 1, false)[1])
      h.eq(false, n:lua('return vim.bo.modified'))
    end,
  },
  {
    'safe writes: a hunk discard is refused when the hunk holds other lines than shown',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      put(d .. '/a.txt', 'one\nTWO\nthree\nfour\nfive\n')
      local hunk = call(n, 'git', 'diff_file', 'a.txt', false).hunks[1]
      put(d .. '/a.txt', 'one\nTWO and more\nthree\nfour\nfive\n')
      local ref = { old_start = hunk.old_start, new_start = hunk.new_start, lines = hunk.lines }
      local ok, err = pcall(call, n, 'git', 'discard_hunk', 'a.txt', ref)
      h.ok(not ok and tostring(err):find('changed'), tostring(err))
      h.ok(raw(d .. '/a.txt'):find('TWO and more'), 'the new line stays')
      ref.lines = call(n, 'git', 'diff_file', 'a.txt', false).hunks[1].lines
      call(n, 'git', 'discard_hunk', 'a.txt', ref)
      h.eq('one\ntwo\nthree\nfour\nfive\n', raw(d .. '/a.txt'))
    end,
  },
  {
    'safe writes: a write that fails partway leaves the old ignore file and restored file',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      put(d .. '/.gitignore', 'keep-me\nand-me\n')
      put(d .. '/spec.md', 'the old spec\n')
      break_writes(n, 3)
      local ref = { path = '.gitignore', exclude = false }
      local ok = pcall(call, n, 'gitignore', 'replace', ref, 1, 'keep-me', 'replaced-by-a-longer-rule')
      h.ok(not ok, 'a short write is an error')
      h.eq('keep-me\nand-me\n', raw(d .. '/.gitignore'))
      break_writes(n, 3)
      ok = pcall(call, n, 'files', 'write_bytes', 'spec.md', { 110, 101, 119, 32, 115, 112, 101, 99 })
      h.ok(not ok, 'a failed write is an error')
      h.eq('the old spec\n', raw(d .. '/spec.md'))
      h.eq({}, vim.fn.glob(d .. '/*.nvimos-tmp', true, true))
      h.eq({}, vim.fn.glob(d .. '/.*.nvimos-tmp', true, true))
    end,
  },
}
