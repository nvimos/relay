local h = require('helpers')

local function read(path)
  return vim.fn.readfile(path)
end

local function st(n, path)
  for _, f in ipairs(n:lua("return require('nvimos.git').status()").files) do
    if f.path == path then
      return f
    end
  end
end

-- a.txt with two separate changes (lines 1 and 10), so the diff has two hunks.
local function two_hunks()
  local d = h.repo()
  local orig = {}
  for i = 1, 12 do
    orig[i] = 'line ' .. i
  end
  h.write(d .. '/a.txt', orig)
  h.git(d, 'commit', '-q', '-am', 'twelve lines')
  local new = vim.deepcopy(orig)
  new[1] = 'LINE 1'
  new[10] = 'LINE 10'
  h.write(d .. '/a.txt', new)
  return d, orig, new
end

local function hunks(n, staged)
  local f = n:lua("return require('nvimos.git').diff_file(...)", 'a.txt', staged)
  return f and f.hunks or {}
end

local function pick(hk)
  return { old_start = hk.old_start, new_start = hk.new_start }
end

return {
  {
    'git write: stage, unstage and discard a whole file',
    function()
      local d = h.repo()
      h.write(d .. '/a.txt', { 'x' })
      local n = h.nvim({ cwd = d })
      n:lua("return require('nvimos.git').stage(...)", 'a.txt')
      h.eq(true, st(n, 'a.txt').staged)
      n:lua("return require('nvimos.git').unstage(...)", 'a.txt')
      h.eq({ false, true }, { st(n, 'a.txt').staged, st(n, 'a.txt').unstaged })
      n:lua("return require('nvimos.git').discard(...)", 'a.txt')
      h.eq(nil, st(n, 'a.txt'))
      h.eq({ 'one', 'two', 'three', 'four', 'five' }, read(d .. '/a.txt'))
    end,
  },
  {
    'git write: discard deletes an untracked file',
    function()
      local d = h.repo()
      h.write(d .. '/u.txt', { 'u' })
      local n = h.nvim({ cwd = d })
      n:lua("return require('nvimos.git').discard(...)", 'u.txt')
      h.eq(0, vim.fn.filereadable(d .. '/u.txt'))
    end,
  },
  {
    'git write: stage and unstage one hunk',
    function()
      local d = two_hunks()
      local n = h.nvim({ cwd = d })
      local hs = hunks(n, false)
      h.eq(2, #hs)
      n:lua("return require('nvimos.git').stage_hunk(...)", 'a.txt', pick(hs[2]))
      local staged, unstaged = hunks(n, true), hunks(n, false)
      h.eq({ 1, 1 }, { #staged, #unstaged })
      local added = {}
      for _, l in ipairs(staged[1].lines) do
        if l.kind == 'add' then
          added[#added + 1] = l.text .. '@' .. l.new
        end
      end
      h.eq({ 'LINE 10@10' }, added)
      n:lua("return require('nvimos.git').unstage_hunk(...)", 'a.txt', pick(staged[1]))
      h.eq({ 0, 2 }, { #hunks(n, true), #hunks(n, false) })
    end,
  },
  {
    'git write: discard one hunk reloads the open buffer',
    function()
      local d, _, new = two_hunks()
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'edit a.txt')
      n:lua("return require('nvimos.git').discard_hunk(...)", 'a.txt', pick(hunks(n, false)[1]))
      local want = vim.deepcopy(new)
      want[1] = 'line 1'
      h.eq(want, read(d .. '/a.txt'))
      h.eq(want, n:request('nvim_buf_get_lines', 0, 0, -1, false))
    end,
  },
  {
    'git write: discard refuses a file with unsaved changes in Neovim',
    function()
      local d = two_hunks()
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'edit a.txt')
      n:request('nvim_buf_set_lines', 0, 0, 1, false, { 'unsaved' })
      local ok, err = pcall(n.lua, n, "return require('nvimos.git').discard(...)", 'a.txt')
      h.ok(not ok and tostring(err):find('unsaved changes'), tostring(err))
    end,
  },
  {
    'git write: a stale hunk is refused',
    function()
      local d = two_hunks()
      local n = h.nvim({ cwd = d })
      local ok, err = pcall(n.lua, n, "return require('nvimos.git').stage_hunk(...)", 'a.txt', { old_start = 99, new_start = 99 })
      h.ok(not ok and tostring(err):find('refresh'), tostring(err))
    end,
  },
  {
    'git write: checkout switches and reloads; refuses with changes',
    function()
      local d = h.repo()
      h.git(d, 'checkout', '-q', '-b', 'other')
      h.write(d .. '/a.txt', { 'other' })
      h.git(d, 'commit', '-q', '-am', 'other')
      h.git(d, 'checkout', '-q', 'main')
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'edit a.txt')
      n:lua("return require('nvimos.git').checkout(...)", 'other')
      h.eq('other', n:lua("return require('nvimos.git').status()").branch)
      h.eq({ 'other' }, n:request('nvim_buf_get_lines', 0, 0, -1, false))
      h.write(d .. '/a.txt', { 'dirty' })
      local ok, err = pcall(n.lua, n, "return require('nvimos.git').checkout(...)", 'main')
      h.ok(not ok and tostring(err):find('commit or discard'), tostring(err))
    end,
  },
  {
    'git write: checkout can stash the changes or force them away',
    function()
      local d = h.repo()
      h.git(d, 'checkout', '-q', '-b', 'other')
      h.write(d .. '/a.txt', { 'other' })
      h.git(d, 'commit', '-q', '-am', 'other')
      h.git(d, 'checkout', '-q', 'main')
      local n = h.nvim({ cwd = d })
      h.write(d .. '/a.txt', { 'dirty' })
      n:lua("return require('nvimos.git').checkout(...)", 'other', 'stash')
      h.eq('other', n:lua("return require('nvimos.git').status()").branch)
      h.ok(h.git(d, 'stash', 'list'):find('before switching to other', 1, true))
      h.git(d, 'checkout', '-q', 'main')
      h.write(d .. '/a.txt', { 'dirty again' })
      n:lua("return require('nvimos.git').checkout(...)", 'other', 'force')
      h.eq('other', n:lua("return require('nvimos.git').status()").branch)
      h.eq(0, #n:lua("return require('nvimos.git').status()").files)
    end,
  },
  {
    'git write: checkout_overwrites names the untracked and ignored files a forced checkout takes',
    function()
      local d = h.repo()
      h.git(d, 'checkout', '-q', '-b', 'other')
      h.write(d .. '/notes.txt', { 'theirs' })
      h.write(d .. '/out.log', { 'theirs' })
      h.git(d, 'add', '-f', 'notes.txt', 'out.log')
      h.git(d, 'commit', '-q', '-m', 'other')
      h.git(d, 'checkout', '-q', 'main')
      h.write(d .. '/.git/info/exclude', { '*.log' })
      h.write(d .. '/notes.txt', { 'mine' })
      h.write(d .. '/out.log', { 'mine' })
      h.write(d .. '/unrelated.txt', { 'mine' })
      local n = h.nvim({ cwd = d })
      local files = n:lua("return require('nvimos.git').checkout_overwrites(...)", 'refs/heads/other')
      table.sort(files)
      h.eq('notes.txt out.log', table.concat(files, ' '))
    end,
  },
  {
    'git write: rebase_overwrites names the files of base and of every replayed commit',
    function()
      local d = h.repo()
      local function commit(name)
        h.write(d .. '/' .. name, { 'theirs' })
        h.git(d, 'add', '-f', name)
        h.git(d, 'commit', '-q', '-m', name)
      end
      h.git(d, 'checkout', '-q', '-b', 'feature')
      commit('mid.log')
      h.git(d, 'rm', '-q', 'mid.log')
      h.git(d, 'commit', '-q', '-m', 'drop mid.log')
      h.git(d, 'checkout', '-q', 'main')
      commit('up.log')
      h.git(d, 'checkout', '-q', 'feature')
      h.write(d .. '/.git/info/exclude', { '*.log' })
      for _, name in ipairs({ 'mid.log', 'up.log', 'unrelated.log' }) do
        h.write(d .. '/' .. name, { 'mine' })
      end
      local n = h.nvim({ cwd = d })
      local ask = "return require('nvimos.git').rebase_overwrites(...)"
      local files = n:lua(ask, 'main', 'feature')
      table.sort(files)
      h.eq('mid.log up.log', table.concat(files, ' '))
      h.eq(0, #n:lua(ask, 'feature', 'feature'))
    end,
  },
  {
    'git write: merge fast-forwards a base that head already contains, without checking it out',
    function()
      local d = h.repo()
      h.git(d, 'checkout', '-q', '-b', 'feature')
      h.write(d .. '/b.txt', { 'feature' })
      h.git(d, 'commit', '-q', '-am', 'feature work')
      local n = h.nvim({ cwd = d }) -- on feature; the base main is not checked out
      local sha = n:lua("return require('nvimos.git').merge(...)", 'main', 'feature')
      h.eq(40, #sha)
      h.eq('feature', n:lua("return require('nvimos.git').status()").branch)
      h.eq(sha, vim.trim(h.git(d, 'rev-parse', 'main')))
      h.eq(1, #vim.split(vim.trim(h.git(d, 'log', '-1', '--format=%P', 'main')), ' '))
      h.eq({ 'feature' }, vim.fn.readfile(d .. '/b.txt'))
      local ok, err = pcall(n.lua, n, "return require('nvimos.git').merge(...)", 'main', 'feature')
      h.ok(not ok and tostring(err):find('nothing that main lacks'), tostring(err))
    end,
  },
  {
    'git write: a conflicting merge is undone and names the files',
    function()
      local d = h.repo()
      h.git(d, 'checkout', '-q', '-b', 'feature')
      h.write(d .. '/b.txt', { 'feature' })
      h.git(d, 'commit', '-q', '-am', 'feature work')
      h.git(d, 'checkout', '-q', 'main')
      h.write(d .. '/b.txt', { 'main' })
      h.git(d, 'commit', '-q', '-am', 'main work')
      local n = h.nvim({ cwd = d })
      local ok, err = pcall(n.lua, n, "return require('nvimos.git').merge(...)", 'main', 'feature')
      h.ok(not ok and tostring(err):find('conflict in b.txt'), tostring(err))
      h.eq({ 'main' }, vim.fn.readfile(d .. '/b.txt'))
      h.eq('', vim.trim(h.git(d, 'status', '--porcelain', '--untracked-files=no')))
    end,
  },
  {
    'git write: merge refuses a non-branch base and the same branch twice; a dirty tree merges beside it',
    function()
      local d = h.repo()
      h.git(d, 'checkout', '-q', '-b', 'feature')
      h.write(d .. '/b.txt', { 'feature' })
      h.git(d, 'commit', '-q', '-am', 'feature work')
      h.git(d, 'checkout', '-q', 'main')
      local n = h.nvim({ cwd = d })
      local function merge(b, hd)
        local ok, err = pcall(n.lua, n, "return require('nvimos.git').merge(...)", b, hd)
        return not ok and tostring(err) or nil
      end
      h.ok((merge('main', 'main') or ''):find('the same'), 'same')
      h.ok((merge('HEAD~1', 'feature') or ''):find('local branch'), 'not a branch')
      -- an edit the merge does not touch: merged without a work tree, the folder brought forward
      h.write(d .. '/a.txt', { 'dirty' })
      h.eq(nil, merge('main', 'feature'), 'dirty elsewhere merges')
      h.eq({ 'feature' }, vim.fn.readfile(d .. '/b.txt'))
      h.eq({ 'dirty' }, vim.fn.readfile(d .. '/a.txt'))
      h.eq('M a.txt', vim.trim(h.git(d, 'status', '--porcelain')))
    end,
  },
  {
    'git write: rebase puts head on top of base, says when there is nothing to do, undoes a conflict',
    function()
      local d = h.repo()
      h.git(d, 'checkout', '-q', '-b', 'feature')
      h.write(d .. '/b.txt', { 'feature' })
      h.git(d, 'add', 'b.txt')
      h.git(d, 'commit', '-q', '-m', 'feature work')
      h.git(d, 'checkout', '-q', 'main')
      h.write(d .. '/c.txt', { 'main' })
      h.git(d, 'add', 'c.txt')
      h.git(d, 'commit', '-q', '-m', 'main work')
      local n = h.nvim({ cwd = d }) -- on main; the head feature is not checked out
      local rebase = "return require('nvimos.git').rebase(...)"
      local sha = n:lua(rebase, 'main', 'feature')
      h.eq(40, #sha)
      h.eq('feature', n:lua("return require('nvimos.git').status()").branch)
      h.eq(1, #vim.split(vim.trim(h.git(d, 'log', '-1', '--format=%P')), ' ')) -- a plain commit on top
      h.eq('main work', vim.trim(h.git(d, 'log', '-1', '--format=%s', 'HEAD~1')))
      h.eq('up-to-date', n:lua(rebase, 'main', 'feature'))

      h.git(d, 'checkout', '-q', '-b', 'clash', 'main~1')
      h.write(d .. '/c.txt', { 'clash' })
      h.git(d, 'add', 'c.txt')
      h.git(d, 'commit', '-q', '-m', 'clash work')
      local ok, err = pcall(n.lua, n, rebase, 'main', 'clash')
      h.ok(not ok and tostring(err):find('conflict in c.txt'), tostring(err))
      h.eq({ 'clash' }, vim.fn.readfile(d .. '/c.txt'))
      h.eq('', vim.trim(h.git(d, 'status', '--porcelain', '--untracked-files=no')))
    end,
  },
  {
    'git write: commit the index, refuse an empty message',
    function()
      local d = h.repo()
      h.write(d .. '/a.txt', { 'x' })
      local n = h.nvim({ cwd = d })
      n:lua("return require('nvimos.git').stage(...)", 'a.txt')
      local sha = n:lua("return require('nvimos.git').commit(...)", 'change a\n\nbody')
      h.eq(40, #sha)
      h.eq('change a', vim.trim(h.git(d, 'log', '-1', '--format=%s')))
      local ok = pcall(n.lua, n, "return require('nvimos.git').commit(...)", '  ')
      h.eq(false, ok)
    end,
  },
}
