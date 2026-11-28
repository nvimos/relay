-- nvimos.merge: the pre-flight, the merge worktree for conflicts, picking sides, finishing (also with
-- base checked out here: the folder is brought forward) and throwing a merge away.
local h = require('helpers')

local function M(n, fn, ...)
  return n:lua(("return require('nvimos.merge').%s(...)"):format(fn), ...)
end

local function fails(n, fn, ...)
  local ok, err = pcall(n.lua, n, ("return require('nvimos.merge').%s(...)"):format(fn), ...)
  h.ok(not ok, fn .. ' should fail')
  return tostring(err)
end

local function sha(d, rev)
  return vim.trim(h.git(d, 'rev-parse', rev))
end

local function exists(path)
  return vim.uv.fs_stat(path) ~= nil
end

-- main and feature both change b.txt (a conflict); feature also adds c.txt. Checked out: main.
local function conflicting()
  local d = h.repo()
  h.git(d, 'checkout', '-q', '-b', 'feature')
  h.write(d .. '/b.txt', { 'feature' })
  h.write(d .. '/c.txt', { 'new' })
  h.git(d, 'add', '.')
  h.git(d, 'commit', '-q', '-m', 'feature work')
  h.git(d, 'checkout', '-q', 'main')
  h.write(d .. '/b.txt', { 'main' })
  h.git(d, 'commit', '-q', '-am', 'main work')
  return d
end

-- Start the merge of feature into main; the worktree is removed at cleanup if a test fails.
local function start(n)
  local s = M(n, 'start', 'main', 'feature')
  h.keep(s.path)
  return s
end

-- Resolve b.txt with feature's side and mark it resolved.
local function resolve(n, path)
  M(n, 'pick', path, 'b.txt', 1, 'theirs')
  M(n, 'add', path, 'b.txt')
end

return {
  {
    'merge: the pre-flight names the conflicts and changes nothing',
    function()
      local d = conflicting()
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'main')
      h.eq({ 'b.txt' }, M(n, 'preflight', 'main', 'feature'))
      h.eq(before, sha(d, 'main'))
      h.eq('', vim.trim(h.git(d, 'status', '--porcelain')))
      h.git(d, 'branch', 'side', 'main~1')
      h.eq({}, M(n, 'preflight', 'main', 'side'))
    end,
  },
  {
    'merge: a conflict waits in its own worktree; hunks, pick and add work there',
    function()
      local d = conflicting()
      local n = h.nvim({ cwd = d })
      local s = start(n)
      h.eq({ 'b.txt' }, s.files)
      h.ok(s.path:find('merge%.') ~= nil, s.path)
      h.eq({ 'main' }, vim.fn.readfile(d .. '/b.txt'))
      h.eq({ { ours = { 'main' }, theirs = { 'feature' } } }, M(n, 'hunks', s.path, 'b.txt'))
      h.ok(fails(n, 'add', s.path, 'b.txt'):find('conflict marker at line 1'))
      h.ok(fails(n, 'pick', s.path, 'b.txt', 2, 'ours'):find('no conflict hunk 2'))
      h.ok(fails(n, 'pick', s.path, 'b.txt', 1, 'both'):find('ours or theirs'))
      M(n, 'pick', s.path, 'b.txt', 1, 'theirs')
      h.eq({ 'feature' }, vim.fn.readfile(s.path .. '/b.txt'))
      h.eq({ 'b.txt' }, M(n, 'unmerged', s.path))
      M(n, 'add', s.path, 'b.txt')
      h.eq({}, M(n, 'unmerged', s.path))
      M(n, 'abort', s.path)
    end,
  },
  {
    'merge: finish into a base that is not checked out moves only the branch',
    function()
      local d = conflicting()
      h.git(d, 'checkout', '-q', '-b', 'mine', 'main~1')
      local n = h.nvim({ cwd = d })
      local s = start(n)
      h.ok(fails(n, 'finish', 'main', 'feature', s.path):find('still unresolved: b.txt'))
      resolve(n, s.path)
      local commit = M(n, 'finish', 'main', 'feature', s.path)
      h.eq(commit, sha(d, 'main'))
      h.eq(2, #vim.split(vim.trim(h.git(d, 'log', '-1', '--format=%P', 'main')), ' '))
      h.eq('mine', vim.trim(h.git(d, 'branch', '--show-current')))
      h.eq({ 'bee' }, vim.fn.readfile(d .. '/b.txt'))
      h.ok(not exists(s.path), 'worktree removed')
    end,
  },
  {
    'merge: finish with base checked out brings the folder forward and keeps other edits',
    function()
      local d = conflicting()
      local n = h.nvim({ cwd = d })
      local s = start(n)
      resolve(n, s.path)
      h.write(d .. '/a.txt', { 'my edit' })
      M(n, 'finish', 'main', 'feature', s.path)
      h.eq({ 'feature' }, vim.fn.readfile(d .. '/b.txt'))
      h.eq({ 'new' }, vim.fn.readfile(d .. '/c.txt'))
      h.eq({ 'my edit' }, vim.fn.readfile(d .. '/a.txt'))
      h.eq('M a.txt', vim.trim(h.git(d, 'status', '--porcelain')))
    end,
  },
  {
    'merge: finish refuses uncommitted or unsaved changes in a merged file and keeps the commit',
    function()
      local d = conflicting()
      local n = h.nvim({ cwd = d })
      local s = start(n)
      resolve(n, s.path)
      local before = sha(d, 'main')
      h.write(d .. '/b.txt', { 'my edit' })
      h.ok(fails(n, 'finish', 'main', 'feature', s.path):find('uncommitted changes in b.txt'))
      h.eq(before, sha(d, 'main'))
      h.ok(exists(s.path), 'worktree kept')
      h.git(d, 'checkout', '--', 'b.txt')
      n:lua('vim.cmd.edit(...); vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })', d .. '/b.txt')
      h.ok(fails(n, 'finish', 'main', 'feature', s.path):find('unsaved changes in b.txt'))
      h.eq(before, sha(d, 'main'))
      -- the retry finds the merge commit already made and moves base from where the merge started
      n:lua('vim.cmd("edit!")')
      local commit = M(n, 'finish', 'main', 'feature', s.path)
      h.eq(commit, sha(d, 'main'))
      h.eq(before, sha(d, 'main^1'))
      h.eq({ 'feature' }, vim.fn.readfile(d .. '/b.txt'))
    end,
  },
  {
    'merge: finish refuses when base moved during the merge',
    function()
      local d = conflicting()
      h.git(d, 'checkout', '-q', '-b', 'mine', 'main~1')
      local n = h.nvim({ cwd = d })
      local s = start(n)
      resolve(n, s.path)
      h.git(d, 'checkout', '-q', 'main')
      h.write(d .. '/a.txt', { 'agent fix' })
      h.git(d, 'commit', '-q', '-am', 'agent fix')
      local moved = sha(d, 'main')
      h.git(d, 'checkout', '-q', 'mine')
      h.ok(fails(n, 'finish', 'main', 'feature', s.path):find('base moved during the merge'))
      h.eq(moved, sha(d, 'main'))
      M(n, 'abort', s.path)
    end,
  },
  {
    'merge: abort throws the worktree away and leaves base alone',
    function()
      local d = conflicting()
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'main')
      local s = start(n)
      M(n, 'abort', s.path)
      h.ok(not exists(s.path), 'worktree removed')
      h.eq(before, sha(d, 'main'))
      h.ok(not h.git(d, 'worktree', 'list'):find('merge%.'), 'worktree pruned')
    end,
  },
}
