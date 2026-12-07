local h = require('helpers')

-- `report[1].txt` read as a pattern also means `report1.txt`.
local NAMED, OTHER = 'report[1].txt', 'report1.txt'

-- Both files committed, then both changed.
local function two_files()
  local d = h.repo()
  h.write(d .. '/' .. NAMED, { 'named' })
  h.write(d .. '/' .. OTHER, { 'other' })
  h.git(d, 'add', '.')
  h.git(d, 'commit', '-q', '-m', 'reports')
  h.write(d .. '/' .. NAMED, { 'named changed' })
  h.write(d .. '/' .. OTHER, { 'other changed' })
  return d
end

local function call(n, fn, ...)
  return n:lua(("return require('nvimos.git').%s(...)"):format(fn), ...)
end

local function staged(d)
  return vim.trim(h.git(d, 'diff', '--cached', '--name-only'))
end

return {
  {
    'literal paths: stage, unstage and discard of a name with brackets leave its neighbour',
    function()
      local d = two_files()
      local n = h.nvim({ cwd = d })
      call(n, 'stage', NAMED)
      h.eq(NAMED, staged(d), 'staged')
      h.git(d, 'add', '--', OTHER)
      call(n, 'unstage', NAMED)
      h.eq(OTHER, staged(d), 'left staged')
      h.git(d, 'reset', '-q')
      call(n, 'discard', NAMED)
      h.eq({ 'named' }, vim.fn.readfile(d .. '/' .. NAMED))
      h.eq({ 'other changed' }, vim.fn.readfile(d .. '/' .. OTHER))
    end,
  },
  {
    'literal paths: the diff of a name with brackets is its own, tracked and untracked',
    function()
      local d = two_files()
      local n = h.nvim({ cwd = d })
      h.eq(NAMED, call(n, 'diff_file', NAMED, false).path)
      h.git(d, 'add', '.')
      h.eq(NAMED, call(n, 'diff_file', NAMED, true).path)
      h.write(d .. '/new[1].txt', { 'named' })
      h.write(d .. '/new1.txt', { 'other' })
      h.git(d, 'add', '--', 'new1.txt')
      h.eq(true, call(n, 'diff_file', 'new[1].txt', false).untracked)
    end,
  },
}
