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

local waiting_case = {
  'merge: waiting describes the merge that start would delete, committed or not',
  function()
    local d = conflicting()
    local n = h.nvim({ cwd = d })
    h.ok(n:lua("return require('nvimos.merge').waiting(...) == nil", 'main', 'feature'))
    local s = start(n)
    local w = M(n, 'waiting', 'main', 'feature')
    h.eq('b.txt', table.concat(w.unresolved, ' '))
    h.ok(w.can_go_on, 'made from the commits main and feature have')
    resolve(n, s.path)
    h.git(s.path, 'commit', '-q', '-m', 'kept')
    w = M(n, 'waiting', 'main', 'feature')
    h.eq('b.txt', table.concat(w.files, ' '))
    h.eq(0, #w.unresolved)
    h.git(d, 'commit', '-q', '--allow-empty', '-m', 'main moved')
    h.ok(not M(n, 'waiting', 'main', 'feature').can_go_on, 'main moved')
    M(n, 'abort', s.path)
  end,
}

local work_case = {
  'merge: work names what throwing the open merge away loses',
  function()
    local d = conflicting()
    local n = h.nvim({ cwd = d })
    local s = start(n)
    local function work()
      return table.concat(M(n, 'work', s.path), ' ')
    end
    h.eq('', work())
    h.write(s.path .. '/c.txt', { 'edited' })
    h.write(s.path .. '/mine.txt', { 'mine' })
    h.eq('c.txt mine.txt', work())
    resolve(n, s.path)
    h.eq('b.txt c.txt mine.txt', work())
    h.git(s.path, 'commit', '-q', '-am', 'kept')
    h.eq('b.txt c.txt mine.txt', work())
    os.remove(vim.trim(h.git(s.path, 'rev-parse', '--absolute-git-dir')) .. '/ops-start')
    h.ok(n:lua("return require('nvimos.merge').work(...) == nil", s.path), 'no record: cannot tell')
    M(n, 'abort', s.path)
  end,
}

-- A clean merge onto the checked-out main: b.txt has five lines, feature changes line 1 and adds
-- c.txt. My uncommitted edits: a.txt (the merge does not touch it) and b.txt at `line` (1: the same
-- line as feature, 5: another one).
local B = { 'b1', 'b2', 'b3', 'b4', 'b5' }
local function editing(line)
  local d = h.repo()
  h.write(d .. '/b.txt', B)
  h.git(d, 'commit', '-q', '-am', 'five lines')
  h.git(d, 'checkout', '-q', '-b', 'feature')
  local f = vim.deepcopy(B)
  f[1] = 'feature'
  h.write(d .. '/b.txt', f)
  h.write(d .. '/c.txt', { 'new' })
  h.git(d, 'add', '.')
  h.git(d, 'commit', '-q', '-m', 'feature work')
  h.git(d, 'checkout', '-q', 'main')
  h.write(d .. '/a.txt', { 'my a' })
  if line then
    local mine = vim.deepcopy(B)
    mine[line] = 'mine'
    h.write(d .. '/b.txt', mine)
  end
  return d
end

local function git_merge(n, how)
  return n:lua("return require('nvimos.git').merge(...)", 'main', 'feature', how)
end

local function merge_fails(n, how)
  local ok, err = pcall(n.lua, n, "return require('nvimos.git').merge(...)", 'main', 'feature', how)
  h.ok(not ok, 'merge should fail')
  return tostring(err)
end

local function stashes(d)
  return vim.trim(h.git(d, 'stash', 'list'))
end

-- A `read-tree` that fails, leaving `partly` half merged, as with a file another program holds.
local function half_read_tree(n, partly)
  n:lua([[
    local partly = ...
    local repo = require('nvimos.repo')
    local real = repo.git
    repo.git = function(args, opts)
      if args[1] ~= 'read-tree' then
        return real(args, opts)
      end
      if partly ~= vim.NIL then
        vim.fn.writefile({ 'half merged' }, partly)
      end
      error('nvimos: git read-tree: cannot write', 0)
    end
  ]], partly or vim.NIL)
end

return {
  waiting_case,
  work_case,
  {
    'merge: check names the merged files I am editing and their unsaved buffers',
    function()
      local d = editing(5)
      local n = h.nvim({ cwd = d })
      h.eq({ here = true, files = { 'b.txt' }, unsaved = {} }, M(n, 'check', 'main', 'feature', vim.NIL))
      local buf = n:lua('vim.cmd.edit(...); vim.api.nvim_buf_set_lines(0, 0, 1, false, { "x" }); return vim.api.nvim_get_current_buf()', d .. '/b.txt')
      h.eq({ { path = 'b.txt', buf = buf } }, M(n, 'check', 'main', 'feature', vim.NIL).unsaved)
      h.git(d, 'checkout', '-q', '-b', 'mine')
      h.eq({ here = false, files = {}, unsaved = {} }, M(n, 'check', 'main', 'feature', vim.NIL))
    end,
  },
  {
    'merge: an edit in a merged file refuses by default and with refuse; nothing moves',
    function()
      local d = editing(5)
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'main')
      h.ok(merge_fails(n):find('uncommitted changes in b.txt'))
      h.ok(merge_fails(n, 'refuse'):find('uncommitted changes in b.txt'))
      h.ok(merge_fails(n, 'later'):find('unknown choice'))
      h.eq(before, sha(d, 'main'))
      h.eq('mine', vim.fn.readfile(d .. '/b.txt')[5])
    end,
  },
  {
    'merge: stash, apply, pop keeps my edit on top of the merge and drops the stash',
    function()
      local d = editing(5)
      local n = h.nvim({ cwd = d })
      local r = git_merge(n, 'stash')
      h.eq(r.commit, sha(d, 'main'))
      h.eq({ 'dropped', false }, { r.stash, r.behind })
      h.eq({ 'feature', 'b2', 'b3', 'b4', 'mine' }, vim.fn.readfile(d .. '/b.txt'))
      h.eq({ 'my a' }, vim.fn.readfile(d .. '/a.txt'))
      h.eq({ 'new' }, vim.fn.readfile(d .. '/c.txt'))
      h.eq('', stashes(d))
    end,
  },
  {
    'merge: stash, apply, pop on the same lines leaves markers and keeps the stash',
    function()
      local d = editing(1)
      local n = h.nvim({ cwd = d })
      local r = git_merge(n, 'stash')
      h.eq(r.commit, sha(d, 'main'))
      h.eq('kept', r.stash)
      h.ok(table.concat(vim.fn.readfile(d .. '/b.txt'), '\n'):find('<<<<<<<'), 'markers in b.txt')
      h.ok(stashes(d):find('ops: merge feature', 1, true), stashes(d))
    end,
  },
  {
    'merge: discard throws my edit in a merged file away and keeps the others',
    function()
      local d = editing(5)
      local n = h.nvim({ cwd = d })
      local r = git_merge(n, 'discard')
      h.eq(r.commit, sha(d, 'main'))
      h.eq({ 'feature', 'b2', 'b3', 'b4', 'b5' }, vim.fn.readfile(d .. '/b.txt'))
      h.eq({ 'my a' }, vim.fn.readfile(d .. '/a.txt'))
      h.eq('M a.txt', vim.trim(h.git(d, 'status', '--porcelain')))
    end,
  },
  {
    'merge: behind moves main only and leaves the folder as it was',
    function()
      local d = editing(5)
      local n = h.nvim({ cwd = d })
      local r = git_merge(n, 'behind')
      h.eq(r.commit, sha(d, 'main'))
      h.eq(true, r.behind)
      h.eq('mine', vim.fn.readfile(d .. '/b.txt')[5])
      h.eq('b1', vim.fn.readfile(d .. '/b.txt')[1])
      h.ok(not exists(d .. '/c.txt'), 'c.txt not written')
    end,
  },
  {
    'merge: an unsaved buffer on a merged file refuses with its buffer number, whatever the choice',
    function()
      local d = editing(nil)
      local n = h.nvim({ cwd = d })
      local buf = n:lua('vim.cmd.edit(...); vim.api.nvim_buf_set_lines(0, 0, 1, false, { "x" }); return vim.api.nvim_get_current_buf()', d .. '/b.txt')
      local before = sha(d, 'main')
      local err = merge_fails(n, 'stash')
      h.ok(err:find(('b.txt (buffer %d) has unsaved changes, and the merge changes it'):format(buf), 1, true), err)
      h.eq(before, sha(d, 'main'))
    end,
  },
  {
    'merge: open_buffer shows the refused buffer in a new tab',
    function()
      local d = editing(nil)
      local n = h.nvim({ cwd = d })
      local buf = n:lua('vim.cmd.edit(...); return vim.api.nvim_get_current_buf()', d .. '/b.txt')
      n:lua('vim.cmd.enew()')
      M(n, 'open_buffer', buf)
      h.eq({ 2, buf }, n:lua('return { #vim.api.nvim_list_tabpages(), vim.api.nvim_get_current_buf() }'))
    end,
  },
  {
    'merge: an open buffer on a merged file shows the merged text afterwards',
    function()
      local d = editing(nil)
      local n = h.nvim({ cwd = d })
      n:lua('vim.cmd.edit(...)', d .. '/b.txt')
      git_merge(n, 'refuse')
      h.eq({ 'feature', 'b2', 'b3', 'b4', 'b5' }, n:lua('return vim.api.nvim_buf_get_lines(0, 0, -1, false)'))
      h.eq({ 'my a' }, vim.fn.readfile(d .. '/a.txt'))
    end,
  },
  {
    'merge: finish takes the same choices for a merge from its worktree',
    function()
      local d = conflicting()
      local n = h.nvim({ cwd = d })
      local s = start(n)
      resolve(n, s.path)
      h.write(d .. '/b.txt', { 'mine' })
      h.eq({ here = true, files = { 'b.txt' }, unsaved = {} }, M(n, 'check', 'main', 'feature', s.path))
      local r = M(n, 'finish', 'main', 'feature', s.path, 'discard')
      h.eq(r.commit, sha(d, 'main'))
      h.eq({ 'feature' }, vim.fn.readfile(d .. '/b.txt'))
      h.ok(not exists(s.path), 'worktree removed')
    end,
  },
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
      h.ok(fails(n, 'finish', 'main', 'feature', s.path):find('b.txt (buffer ', 1, true))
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
    'merge: rebase puts head on the moved base beside the checkout, then the merge is a fast-forward',
    function()
      local d = editing(nil) -- on main, a.txt edited
      h.git(d, 'stash', '-q')
      h.write(d .. '/d.txt', { 'agent fix' })
      h.git(d, 'add', 'd.txt')
      h.git(d, 'commit', '-q', '-m', 'agent fix on main')
      h.git(d, 'stash', 'pop', '-q')
      local n = h.nvim({ cwd = d })
      local new = M(n, 'rebase', 'main', 'feature')
      h.keep(n:lua("return require('nvimos.merge').path_for('feature')") .. '.rebase')
      h.eq(new, sha(d, 'feature'))
      h.eq(sha(d, 'main'), sha(d, 'feature~1'))
      h.eq('main', vim.trim(h.git(d, 'branch', '--show-current')))
      h.eq({ 'my a' }, vim.fn.readfile(d .. '/a.txt'))
      h.eq('up-to-date', M(n, 'rebase', 'main', 'feature'))
      h.eq(new, git_merge(n, 'refuse').commit)
      h.eq({ 'new' }, vim.fn.readfile(d .. '/c.txt'))
    end,
  },
  {
    'merge: a rebase with a conflict is undone and names the files',
    function()
      local d = conflicting()
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'feature')
      local ok, err = pcall(n.lua, n, "return require('nvimos.merge').rebase(...)", 'main', 'feature')
      h.keep(n:lua("return require('nvimos.merge').path_for('feature')") .. '.rebase')
      h.ok(not ok and tostring(err):find('rebase conflict in b.txt'), tostring(err))
      h.eq(before, sha(d, 'feature'))
      h.ok(not h.git(d, 'worktree', 'list'):find('rebase'), 'worktree removed')
    end,
  },
  {
    'merge: an untracked file in the way refuses before anything moves, whatever the choice',
    function()
      local d = editing(5)
      h.write(d .. '/c.txt', { 'my untracked' })
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'main')
      for _, how in ipairs({ 'refuse', 'stash', 'discard' }) do
        local err = merge_fails(n, how)
        h.ok(err:find('untracked files in the way of the merge: c.txt', 1, true), err)
        h.eq(before, sha(d, 'main'), how)
        h.eq({ 'my untracked' }, vim.fn.readfile(d .. '/c.txt'))
        h.eq('mine', vim.fn.readfile(d .. '/b.txt')[5], how)
        h.eq('', stashes(d))
      end
    end,
  },
  {
    'merge: an edit to a file the merge renames is named, nothing moves',
    function()
      local d = h.repo()
      h.git(d, 'checkout', '-q', '-b', 'feature')
      h.git(d, 'mv', 'a.txt', 'z.txt')
      h.git(d, 'commit', '-q', '-m', 'rename')
      h.git(d, 'checkout', '-q', 'main')
      h.write(d .. '/a.txt', { 'my a' })
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'main')
      local err = fails(n, 'forward', 'main', 'feature', before, sha(d, 'feature'), 'refuse')
      h.ok(err:find('uncommitted changes in a.txt', 1, true), err)
      h.eq(before, sha(d, 'main'))
      h.eq({ 'my a' }, vim.fn.readfile(d .. '/a.txt'))
    end,
  },
  {
    'merge: a folder that cannot follow puts base back',
    function()
      local d = editing(nil)
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'main')
      h.write(d .. '/.git/index.lock', {})
      local err = fails(n, 'forward', 'main', 'feature', before, sha(d, 'feature'), 'refuse')
      h.ok(err:find('main was put back', 1, true), err)
      h.eq(before, sha(d, 'main'))
      vim.fn.delete(d .. '/.git/index.lock')
      h.eq('M a.txt', vim.trim(h.git(d, 'status', '--porcelain')))
    end,
  },
  {
    'merge: a stash that cannot come back after a failed merge is named in the error',
    function()
      local d = editing(5)
      local n = h.nvim({ cwd = d })
      half_read_tree(n, d .. '/b.txt')
      local err = merge_fails(n, 'stash')
      h.ok(err:find('git stash', 1, true) and err:find('ops: merge feature', 1, true) and err:find('may remain', 1, true), err)
      h.ok(stashes(d):find('ops: merge feature', 1, true), stashes(d))
    end,
  },
  {
    'merge: discard gives my edits back when the folder cannot follow',
    function()
      local d = editing(5)
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'main')
      half_read_tree(n)
      merge_fails(n, 'discard')
      h.eq(before, sha(d, 'main'))
      h.eq('mine', vim.fn.readfile(d .. '/b.txt')[5])
      h.eq('', stashes(d))
    end,
  },
  {
    'merge: discard leaves no stash when the merge goes through, a staged deletion too',
    function()
      local d = editing(nil)
      h.git(d, 'rm', '-q', 'b.txt')
      local n = h.nvim({ cwd = d })
      git_merge(n, 'discard')
      h.eq('feature', vim.fn.readfile(d .. '/b.txt')[1])
      h.eq('', stashes(d))
    end,
  },
  {
    'merge: an untracked file that differs only in case is in the way, where git ignores case',
    function()
      local d = editing(5)
      if vim.trim(h.git(d, 'config', '--default', 'false', '--get', 'core.ignorecase')) ~= 'true' then
        return
      end
      h.write(d .. '/C.txt', { 'my notes' })
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'main')
      local err = merge_fails(n, 'discard')
      h.ok(err:find('untracked files in the way of the merge: C.txt', 1, true), err)
      h.eq(before, sha(d, 'main'))
      h.eq('mine', vim.fn.readfile(d .. '/b.txt')[5])
      h.eq({ 'my notes' }, vim.fn.readfile(d .. '/C.txt'))
    end,
  },
  {
    'merge: with a clean folder an ignored file is not written over',
    function()
      local d = editing(nil)
      h.git(d, 'checkout', '-q', '--', 'a.txt')
      h.write(d .. '/.git/info/exclude', { 'c.txt' })
      h.write(d .. '/c.txt', { 'my secrets' })
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'main')
      local err = merge_fails(n)
      h.ok(err:find('untracked files in the way of the merge: c.txt', 1, true), err)
      h.eq(before, sha(d, 'main'))
      h.eq({ 'my secrets' }, vim.fn.readfile(d .. '/c.txt'))
    end,
  },
  {
    -- the user's own config has rerere with autoUpdate: git fills in and stages a fix it recorded
    -- before and stops with nothing unmerged; Merge and Rebase still name the conflict (Ops' review,
    -- 2026-12-11)
    'merge: with rerere and autoUpdate in my config, a conflict it fills in is still named and undone',
    function()
      local d = conflicting()
      h.git(d, 'config', 'rerere.enabled', 'true')
      h.git(d, 'config', 'rerere.autoUpdate', 'true')
      pcall(h.git, d, 'merge', 'feature') -- the conflict; I resolve it once by hand, rerere records
      h.write(d .. '/b.txt', { 'both' })
      h.git(d, 'add', '.')
      h.git(d, 'commit', '-q', '-m', 'resolved')
      h.git(d, 'reset', '-q', '--hard', 'HEAD~1')
      local n = h.nvim({ cwd = d })
      local before = sha(d, 'main')
      local err = merge_fails(n)
      h.ok(err:find('merge conflict in b.txt (merge undone); your git (rerere) had earlier fixes for b.txt', 1, true), err)
      h.eq(before, sha(d, 'main'))
      h.eq({ 'main' }, vim.fn.readfile(d .. '/b.txt'))
      local head = sha(d, 'feature')
      h.keep(n:lua("return require('nvimos.merge').path_for('feature')") .. '.rebase')
      err = fails(n, 'rebase', 'main', 'feature')
      h.ok(err:find('rebase conflict in b.txt (rebase undone); your git (rerere)', 1, true), err)
      h.eq(head, sha(d, 'feature'))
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
