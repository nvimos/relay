local h = require('helpers')

-- main: a.txt (5 lines), b.txt. feature: two commits changing a.txt, adding c.txt, removing b.txt.
local function pr_repo()
  local d = h.repo()
  h.git(d, 'checkout', '-q', '-b', 'feature')
  h.write(d .. '/a.txt', { 'one', 'TWO', 'three', 'four', 'five', 'six' })
  h.git(d, 'commit', '-q', '-am', 'edit a')
  h.write(d .. '/c.txt', { 'new file' })
  h.git(d, 'add', 'c.txt')
  h.git(d, 'rm', '-q', 'b.txt')
  h.git(d, 'commit', '-q', '-m', 'add c | drop b')
  h.git(d, 'checkout', '-q', 'main')
  return d
end

local function by_path(files)
  local out = {}
  for _, f in ipairs(files) do
    out[f.path] = f
  end
  return out
end

return {
  {
    'git read: branches lists local branches and the current one',
    function()
      local d = pr_repo()
      local n = h.nvim({ cwd = d })
      local r = n:lua("return require('nvimos.git').branches()")
      h.eq('main', r.current)
      local names = {}
      for _, b in ipairs(r.branches) do
        names[#names + 1] = b.name .. (b.current and '*' or '')
      end
      table.sort(names)
      h.eq({ 'feature', 'main*' }, names)
    end,
  },
  {
    'git read: log of base..head, newest first, subjects with | intact',
    function()
      local d = pr_repo()
      local n = h.nvim({ cwd = d })
      local r = n:lua("return require('nvimos.git').log(...)", 'main', 'feature')
      h.eq(2, #r)
      h.eq('add c | drop b', r[1].subject)
      h.eq('edit a', r[2].subject)
      h.eq('Test', r[1].author)
      h.ok(#r[1].sha == 40 and r[1].date > 0, vim.inspect(r[1]))
    end,
  },
  {
    'git read: log and branch_messages have the full message; branch_messages the tips',
    function()
      local d = pr_repo()
      h.git(d, 'checkout', '-q', '-b', 'top/two', 'feature')
      h.git(d, 'commit', '-q', '--allow-empty', '-m', 'marked', '-m', '#TASK-17', '-m', 'Task: TASK-17\nProposal: inv')
      local n = h.nvim({ cwd = d })
      local text = 'marked\n\n#TASK-17\n\nTask: TASK-17\nProposal: inv'
      local log = n:lua("return require('nvimos.git').log(...)", 'main', 'top/two')
      h.eq(3, #log)
      h.eq({ 'marked', text }, { log[1].subject, log[1].message })
      h.eq('edit a', log[3].message)
      local r = n:lua("return require('nvimos.git').branch_messages(...)", 'main')
      h.eq(3, #r)
      h.eq({ text, { 'top/two' }, { r[2].sha } }, { r[1].message, r[1].branches, r[1].parents }) -- HEAD is here
      h.eq({ 'feature' }, r[2].branches)
      h.eq(0, #r[3].branches)
      h.eq(1, #n:lua("return require('nvimos.git').branch_messages(...)", 'main', 1))
      h.eq(0, #n:lua("return require('nvimos.git').branch_messages(...)", 'top/two'))
    end,
  },
  {
    'git read: diff base...head has files, statuses, counts and line numbers',
    function()
      local d = pr_repo()
      local n = h.nvim({ cwd = d })
      local r = n:lua("return require('nvimos.git').diff(...)", 'main', 'feature')
      local f = by_path(r.files)
      h.eq('modified', f['a.txt'].status)
      h.eq('added', f['c.txt'].status)
      h.eq('deleted', f['b.txt'].status)
      h.eq({ 2, 1 }, { f['a.txt'].additions, f['a.txt'].deletions })
      local hk = f['a.txt'].hunks[1]
      h.eq(1, hk.old_start)
      local two
      for _, l in ipairs(hk.lines) do
        if l.text == 'TWO' then
          two = l
        end
      end
      h.eq({ kind = 'add', text = 'TWO', new = 2 }, two)
      h.eq(40, #r.merge_base)
    end,
  },
  {
    'git read: graph lists the branches commits with parents and refs; commit_info a commit',
    function()
      local d = pr_repo()
      local n = h.nvim({ cwd = d })
      local r = n:lua("return require('nvimos.git').graph(...)", 50)
      h.eq('add c | drop b', r[1].subject)
      h.eq({ 'feature' }, r[1].refs)
      h.eq(1, #r[1].parents)
      h.eq(r[2].sha, r[1].parents[1])
      local root = r[#r]
      h.eq(0, #root.parents)
      local c = n:lua("return require('nvimos.git').commit_info(...)", r[1].sha)
      h.eq('add c | drop b', c.message)
      h.eq(r[2].sha, c.parents[1])
      h.eq({ 'b.txt', 'c.txt' }, { c.files[1].path, c.files[2].path })
      local first = n:lua("return require('nvimos.git').commit_info(...)", root.sha)
      h.ok(#first.files >= 1, vim.inspect(first.files))
    end,
  },
  {
    'git read: graph pages, revs and path; commit_info combined on a merge',
    function()
      local d = pr_repo()
      h.git(d, 'merge', '-q', '--no-ff', '-m', 'merge feature', 'feature')
      local n = h.nvim({ cwd = d })
      local all = n:lua("return require('nvimos.git').graph(...)", 50)
      local page = n:lua("return require('nvimos.git').graph(...)", 1, { skip = 1 })
      h.eq(all[2].sha, page[1].sha)
      local only = n:lua("return require('nvimos.git').graph(...)", 50, { revs = { '^main~1', 'feature' } })
      h.eq(2, #only)
      local c = n:lua("return require('nvimos.git').graph(...)", 50, { path = 'c.txt' })
      h.eq(1, #c)
      h.eq('add c | drop b', c[1].subject)
      h.ok(all[1].cdate > 0, vim.inspect(all[1]))
      local merge = n:lua("return require('nvimos.git').commit_info(...)", all[1].sha, true)
      h.eq(true, merge.combined)
      h.eq('string', type(merge.raw))
      local plain = n:lua("return require('nvimos.git').commit_info(...)", all[1].sha, false)
      h.ok(#plain.files >= 2, vim.inspect(plain.files))
    end,
  },
  {
    'git read: graph of a path says which commits are merges, whatever their rewritten parents',
    function()
      local d = pr_repo()
      h.git(d, 'merge', '-q', '--no-ff', '--no-commit', 'feature')
      h.write(d .. '/only.txt', { 'changed by the merge itself' })
      h.git(d, 'add', 'only.txt')
      h.git(d, 'commit', '-q', '-m', 'not named as one')
      local n = h.nvim({ cwd = d })
      local r = n:lua("return require('nvimos.git').graph(...)", 50, { path = 'only.txt' })
      h.eq({ 1, true }, { #r, r[1].merge })
      h.ok(#r[1].parents < 2, vim.inspect(r[1].parents)) -- rewritten: counting them misses it
      local c = n:lua("return require('nvimos.git').graph(...)", 50, { path = 'c.txt' })
      h.eq(false, c[#c].merge)
    end,
  },
  {
    'git read: diff detects renames',
    function()
      local d = h.repo()
      h.git(d, 'checkout', '-q', '-b', 'mv')
      h.git(d, 'mv', 'a.txt', 'z.txt')
      h.git(d, 'commit', '-q', '-m', 'rename')
      local n = h.nvim({ cwd = d })
      local r = n:lua("return require('nvimos.git').diff(...)", 'main', 'mv')
      h.eq(1, #r.files)
      h.eq({ 'renamed', 'a.txt', 'z.txt' }, { r.files[1].status, r.files[1].old_path, r.files[1].path })
    end,
  },
  {
    'git read: status splits staged, unstaged and untracked',
    function()
      local d = h.repo()
      h.write(d .. '/a.txt', { 'changed' })
      h.git(d, 'add', 'a.txt')
      h.write(d .. '/b.txt', { 'changed too' })
      h.write(d .. '/new dir/n.txt', { 'n' })
      local n = h.nvim({ cwd = d })
      local r = n:lua("return require('nvimos.git').status()")
      h.eq('main', r.branch)
      local f = by_path(r.files)
      h.eq({ true, false, false }, { f['a.txt'].staged, f['a.txt'].unstaged, f['a.txt'].untracked })
      h.eq({ false, true, false }, { f['b.txt'].staged, f['b.txt'].unstaged, f['b.txt'].untracked })
      h.eq(true, f['new dir/n.txt'].untracked)
    end,
  },
  {
    'git read: diff_file for unstaged, staged and untracked files',
    function()
      local d = h.repo()
      h.write(d .. '/a.txt', { 'one', 'two', 'THREE', 'four', 'five' })
      h.git(d, 'add', 'a.txt')
      h.write(d .. '/a.txt', { 'one', 'two', 'THREE', 'four', 'FIVE' })
      h.write(d .. '/u.txt', { 'u1', 'u2' })
      local n = h.nvim({ cwd = d })
      local staged = n:lua("return require('nvimos.git').diff_file(...)", 'a.txt', true)
      local unstaged = n:lua("return require('nvimos.git').diff_file(...)", 'a.txt', false)
      local untracked = n:lua("return require('nvimos.git').diff_file(...)", 'u.txt', false)
      h.eq(1, staged.additions)
      h.eq({ kind = 'del', text = 'three', old = 3 }, staged.hunks[1].lines[3])
      h.eq({ kind = 'add', text = 'THREE', new = 3 }, staged.hunks[1].lines[4])
      h.eq('FIVE', unstaged.hunks[1].lines[#unstaged.hunks[1].lines].text)
      h.eq({ 'added', 2, 'u.txt' }, { untracked.status, untracked.additions, untracked.path })
      h.eq(nil, n:lua("return require('nvimos.git').diff_file(...)", 'b.txt', false))
    end,
  },
  {
    'git read: diff_all gives each side in one call, as diff_file gives each file',
    function()
      local d = h.repo()
      h.write(d .. '/a.txt', { 'one', 'two', 'THREE', 'four', 'five' })
      h.git(d, 'add', 'a.txt')
      h.write(d .. '/a.txt', { 'one', 'two', 'THREE', 'four', 'FIVE' })
      h.write(d .. '/b.txt', { 'B' })
      h.write(d .. '/u.txt', { 'u1', 'u2' })
      local n = h.nvim({ cwd = d })
      local function all(staged)
        return by_path(n:lua("return require('nvimos.git').diff_all(...)", staged))
      end
      local function one(path, staged)
        return n:lua("return require('nvimos.git').diff_file(...)", path, staged)
      end
      local staged, unstaged = all(true), all(false)
      h.eq(one('a.txt', true), staged['a.txt'])
      h.eq(nil, staged['b.txt'])
      h.eq(one('a.txt', false), unstaged['a.txt'])
      h.eq(one('b.txt', false), unstaged['b.txt'])
      h.eq(nil, unstaged['u.txt'])
    end,
  },
}
