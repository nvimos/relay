-- Git commands for the GUI, run inside Neovim in the repo of its cwd. Read functions return
-- parsed data; write functions change the repo and reload affected buffers.
local repo = require('nvimos.repo')
local diffparse = require('nvimos.diffparse')

local M = {}

local SEP = '\31' -- unit separator: safe inside subjects, and git's format accepts %x1f

local DIFF = { 'diff', '--no-ext-diff', '--no-color', '-M', '--src-prefix=a/', '--dst-prefix=b/' }

local function diff_args(extra)
  local args = vim.deepcopy(DIFF)
  vim.list_extend(args, extra)
  return args
end

local function lines(text)
  local out = vim.split(text, '\n', { plain = true, trimempty = true })
  return out
end

--- Local branches: { current, branches = { { name, sha, upstream, current, date, subject } } }.
function M.branches()
  local fmt = table.concat({
    '%(refname:short)',
    '%(objectname:short)',
    '%(upstream:short)',
    '%(HEAD)',
    '%(committerdate:unix)',
    '%(contents:subject)',
  }, '%1f')
  local out = repo.git({ 'for-each-ref', '--format=' .. fmt, 'refs/heads' })
  local list = {}
  for _, l in ipairs(lines(out)) do
    local f = vim.split(l, SEP, { plain = true })
    list[#list + 1] = {
      name = f[1],
      sha = f[2],
      upstream = f[3],
      current = f[4] == '*',
      date = tonumber(f[5]),
      subject = f[6] or '',
    }
  end
  local info = repo.info()
  return { current = info and repo.head(info.git_dir) or vim.NIL, branches = list }
end

--- The tag names, newest first. A tag named like a branch comes as `tags/<name>`.
function M.tags()
  return lines(repo.git({ 'for-each-ref', '--sort=-creatordate', '--format=%(refname:short)', 'refs/tags' }))
end

--- Local branches already merged into base: their names, without base itself and without
--- branches that point at base's tip (they have nothing of their own yet).
function M.merged(base)
  local tip = vim.trim(repo.git({ 'rev-parse', base }))
  local fmt = '%(refname:short)%1f%(objectname)'
  local out = repo.git({ 'for-each-ref', '--merged=' .. base, '--format=' .. fmt, 'refs/heads' })
  local list = {}
  for _, l in ipairs(lines(out)) do
    local f = vim.split(l, SEP, { plain = true })
    if f[1] ~= base and f[2] ~= tip then list[#list + 1] = f[1] end
  end
  return list
end

local REC = '\30' -- record separator, %x1e: a commit message may hold newlines, never this

--- Commits in base..head, newest first: { { sha, short, author, date, subject, message } },
--- message in full, the subject included.
function M.log(base, head, max)
  local fmt = table.concat({ '%H', '%h', '%an', '%at', '%s', '%B' }, '%x1f') .. '%x1e'
  local out = repo.git({ 'log', '--format=' .. fmt, '-n', tostring(max or 500), base .. '..' .. head, '--' })
  local list = {}
  for _, rec in ipairs(vim.split(out, REC, { plain = true })) do
    local f = vim.split(vim.trim(rec), SEP, { plain = true })
    if #f >= 6 then
      list[#list + 1] = {
        sha = f[1],
        short = f[2],
        author = f[3],
        date = tonumber(f[4]),
        subject = f[5],
        message = vim.trim(f[6]),
      }
    end
  end
  return list
end

--- The commits the local branches have and base has not, with their full messages (Ops reads the
--- task and proposal marks from them), in topological order, at most limit (5000):
--- { { sha, parents = { sha... }, branches = { 'PR-a' }, message } }, branches: those whose tip it is.
function M.branch_messages(base, limit)
  local fmt = table.concat({ '%H', '%P', '%D', '%B' }, '%x1f') .. '%x1e'
  local out = repo.git({
    'log', '--no-color', '--topo-order', '-n', tostring(limit or 5000), '--format=' .. fmt,
    '--decorate=full', '--decorate-refs=refs/heads', '--branches', '^' .. base, '--',
  })
  local list = {}
  for _, rec in ipairs(vim.split(out, REC, { plain = true })) do
    local f = vim.split(vim.trim(rec), SEP, { plain = true })
    if #f >= 4 then
      local branches = {}
      for _, ref in ipairs(vim.split(f[3], ', ', { plain = true, trimempty = true })) do
        branches[#branches + 1] = ref:gsub('^HEAD %-> ', ''):match('^refs/heads/(.+)$')
      end
      list[#list + 1] = {
        sha = f[1],
        parents = vim.split(f[2], ' ', { plain = true, trimempty = true }),
        branches = branches,
        message = vim.trim(f[4]),
      }
    end
  end
  return list
end

local EMPTY_TREE = '4b825dc642cb6eb9a060e54bf8d69288fbee4904'

--- Which of the commits in list have more than one parent, as a set of hashes; in batches, to stay
--- below Windows' command length.
local function merges_among(list)
  local batch, merges = 400, {}
  for i = 1, #list, batch do
    local args = { 'rev-list', '--no-walk=unsorted', '--min-parents=2' }
    for j = i, math.min(i + batch - 1, #list) do
      args[#args + 1] = list[j].sha
    end
    for _, sha in ipairs(lines(repo.git(args))) do
      merges[vim.trim(sha)] = true
    end
  end
  return merges
end

--- The History graph: the commits of the local branches and of origin's main / master (when
--- there), newest first in topological order, at most limit (500):
--- { { sha, parents = { sha... }, author, date, cdate, subject, refs = { 'main', 'origin/main', 'tag: v1' } } }.
--- opts (all optional): skip (pages), since (git's --since, '30.days.ago'), path (only commits
--- that touched it, parents rewritten; each also has merge = whether it really is one), revs
--- (these revisions instead of the branches: '^main', 'PR-a').
function M.graph(limit, opts)
  opts = opts or {}
  local fmt = table.concat({ '%H', '%P', '%an', '%at', '%s', '%D', '%ct' }, '%x1f') .. '%x1e'
  local args = { 'log', '--topo-order', '-n', tostring(limit or 500), '--format=' .. fmt }
  if (opts.skip or 0) > 0 then args[#args + 1] = '--skip=' .. opts.skip end
  if (opts.since or '') ~= '' then args[#args + 1] = '--since=' .. opts.since end
  local path = opts.path or ''
  if path ~= '' then args[#args + 1] = '--parents' end
  vim.list_extend(args, {
    '--decorate-refs=refs/heads', '--decorate-refs=refs/remotes/origin', '--decorate-refs=refs/tags',
  })
  if opts.revs and #opts.revs > 0 then
    vim.list_extend(args, opts.revs)
  else
    args[#args + 1] = '--branches'
    for _, name in ipairs({ 'main', 'master' }) do
      local ref = 'refs/remotes/origin/' .. name
      if vim.trim(repo.git({ 'rev-parse', '--verify', '-q', ref }, { ok_codes = { 0, 1 } })) ~= '' then
        args[#args + 1] = ref
      end
    end
  end
  args[#args + 1] = '--'
  if path ~= '' then args[#args + 1] = path end
  local list = {}
  for _, rec in ipairs(vim.split(repo.git(args), REC, { plain = true })) do
    local f = vim.split(vim.trim(rec), SEP, { plain = true })
    if #f >= 7 then
      list[#list + 1] = {
        sha = f[1],
        parents = vim.split(f[2], ' ', { plain = true, trimempty = true }),
        author = f[3],
        date = tonumber(f[4]),
        subject = f[5],
        refs = vim.split(f[6], ', ', { plain = true, trimempty = true }),
        cdate = tonumber(f[7]),
      }
    end
  end
  if path ~= '' then
    local merges = merges_among(list)
    for _, c in ipairs(list) do
      c.merge = merges[c.sha] == true
    end
  end
  return list
end

--- One commit for the History detail: { sha, parents, author, email, date, committer,
--- committer_date, message, files }, files from diffparse against the first parent (what a merge
--- brought in), or against the empty tree for a root commit. combined on a merge: no files, but
--- raw = `git show --cc` (what the merge itself did), which the GUI parses.
function M.commit_info(sha, combined)
  local fmt = table.concat({ '%H', '%P', '%an', '%ae', '%at', '%cn', '%ct', '%B' }, '%x1f')
  local f = vim.split(repo.git({ 'show', '-s', '--format=' .. fmt, sha, '--' }), SEP, { plain = true })
  local parents = vim.split(f[2] or '', ' ', { plain = true, trimempty = true })
  local info = {
    sha = f[1],
    parents = parents,
    author = f[3],
    email = f[4],
    date = tonumber(f[5]),
    committer = f[6],
    committer_date = tonumber(f[7]),
    message = vim.trim(table.concat(vim.list_slice(f, 8), SEP)),
  }
  if combined and #parents > 1 then
    info.combined = true
    info.files = {}
    info.raw = repo.git({ 'show', '--no-ext-diff', '--cc', '--format=', f[1], '--' })
  else
    info.files = diffparse.parse(repo.git(diff_args({ parents[1] or EMPTY_TREE, f[1], '--' })))
  end
  return info
end

--- What head changed since it left base (base...head), like a pull request.
--- { base, head, merge_base, files } with files from diffparse.
function M.diff(base, head)
  local mb = vim.trim(repo.git({ 'merge-base', base, head }))
  return {
    base = base,
    head = head,
    merge_base = mb,
    files = diffparse.parse(repo.git(diff_args({ base .. '...' .. head, '--' }))),
  }
end

local CONFLICT = { DD = true, AU = true, UD = true, UA = true, DU = true, AA = true, UU = true }

--- Working tree vs HEAD: { branch, files = { { path, orig, index, worktree, staged, unstaged,
--- untracked, conflicted } } }. index/worktree are git's X and Y status letters.
function M.status()
  local out = repo.git({ 'status', '--porcelain=v1', '-z', '--untracked-files=all' })
  local parts = vim.split(out, '\0', { plain = true })
  local files = {}
  local i = 1
  while i <= #parts do
    local e = parts[i]
    if #e >= 4 then
      local x, y, path = e:sub(1, 1), e:sub(2, 2), e:sub(4)
      local f = {
        path = path,
        index = x,
        worktree = y,
        untracked = x == '?',
        conflicted = CONFLICT[x .. y] == true,
      }
      f.staged = x ~= ' ' and x ~= '?' and not f.conflicted
      f.unstaged = y ~= ' ' and y ~= '?' and not f.conflicted
      if x == 'R' or x == 'C' then
        i = i + 1
        f.orig = parts[i]
      end
      files[#files + 1] = f
    end
    i = i + 1
  end
  local info = repo.info()
  return { branch = info and repo.head(info.git_dir) or vim.NIL, files = files }
end

local function untracked(path)
  local out = repo.git({ 'status', '--porcelain=v1', '--untracked-files=all', '--', path })
  return out:sub(1, 2) == '??'
end

-- Raw diff of one file: staged (index vs HEAD) or unstaged (work tree vs index; an untracked file
-- shows as all added).
function M._diff_file_raw(path, staged)
  if staged then
    return diffparse.parse(repo.git(diff_args({ '--cached', '--', path })), true)[1]
  end
  if untracked(path) then
    local out = repo.git(diff_args({ '--no-index', '--', '/dev/null', path }), { ok_codes = { 0, 1 } })
    local f = diffparse.parse(out, true)[1]
    if f then
      f.status, f.path, f.untracked = 'added', path, true
    end
    return f
  end
  return diffparse.parse(repo.git(diff_args({ '--', path })), true)[1]
end

--- Hunks of one file: staged = index vs HEAD, otherwise work tree vs index. nil if no changes.
function M.diff_file(path, staged)
  local f = M._diff_file_raw(path, staged)
  if not f then
    return vim.NIL
  end
  f._header = nil
  for _, hk in ipairs(f.hunks) do
    hk._raw = nil
  end
  return f
end

-- Writes ---------------------------------------------------------------------------------------

local api = vim.api

local function loaded_buf(path)
  local full = vim.fs.normalize(repo.path(path)):lower()
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.fs.normalize(api.nvim_buf_get_name(buf)):lower() == full then
      return buf
    end
  end
end

-- Refuse to touch a file whose buffer has unsaved changes.
local function guard(path)
  local buf = loaded_buf(path)
  if buf and vim.bo[buf].modified then
    error('nvimos: ' .. path .. ' has unsaved changes in Neovim', 0)
  end
end

-- Reload buffers whose files changed on disk ('autoread' is on by default).
local function reload(path)
  local buf = path and loaded_buf(path)
  if path and not buf then
    return
  end
  vim.cmd.checktime(buf)
end

-- Find the hunk with these start lines in a fresh diff, as a patch for git apply.
local function hunk_patch(path, staged, hunk)
  local f = M._diff_file_raw(path, staged)
  if not f then
    error('nvimos: no changes in ' .. path, 0)
  end
  for _, hk in ipairs(f.hunks) do
    if hk.old_start == hunk.old_start and hk.new_start == hunk.new_start then
      local patch = vim.list_extend(vim.deepcopy(f._header), hk._raw)
      return table.concat(patch, '\n') .. '\n', f
    end
  end
  error('nvimos: that hunk of ' .. path .. ' changed; refresh and try again', 0)
end

--- Stage a whole file (also deletions).
function M.stage(path)
  repo.git({ 'add', '-A', '--', path })
  return true
end

--- Unstage a whole file.
function M.unstage(path)
  local ok = pcall(repo.git, { 'restore', '--staged', '--', path })
  if not ok then -- no commit yet
    repo.git({ 'rm', '--cached', '-q', '--', path })
  end
  return true
end

--- Throw away the unstaged changes of a file (work tree back to the index). An untracked file is
--- deleted.
function M.discard(path)
  guard(path)
  local st = M.status()
  for _, f in ipairs(st.files) do
    if f.path == path and f.untracked then
      os.remove(repo.path(path))
      reload(path)
      return true
    end
  end
  repo.git({ 'restore', '--', path })
  reload(path)
  return true
end

--- Stage one hunk of the unstaged diff. hunk = { old_start, new_start } as diff_file returned it.
--- For an untracked file the whole file is staged.
function M.stage_hunk(path, hunk)
  local patch, f = hunk_patch(path, false, hunk)
  if f.untracked then
    return M.stage(path)
  end
  repo.git({ 'apply', '--cached', '--whitespace=nowarn', '-' }, { stdin = patch })
  return true
end

--- Unstage one hunk of the staged diff.
function M.unstage_hunk(path, hunk)
  local patch = hunk_patch(path, true, hunk)
  repo.git({ 'apply', '--cached', '--reverse', '--whitespace=nowarn', '-' }, { stdin = patch })
  return true
end

--- Throw away one hunk of the unstaged diff in the work tree.
function M.discard_hunk(path, hunk)
  guard(path)
  local patch, f = hunk_patch(path, false, hunk)
  if f.untracked then
    return M.discard(path)
  end
  repo.git({ 'apply', '--reverse', '--whitespace=nowarn', '-' }, { stdin = patch })
  reload(path)
  return true
end

--- Refuse to switch branches or merge over unsaved buffers or uncommitted changes to tracked files.
local function require_clean(what, allow_changes)
  local root = repo.root():lower()
  for _, buf in ipairs(api.nvim_list_bufs()) do
    local name = vim.fs.normalize(api.nvim_buf_get_name(buf)):lower()
    if vim.bo[buf].modified and name:sub(1, #root) == root then
      error('nvimos: unsaved changes in ' .. api.nvim_buf_get_name(buf), 0)
    end
  end
  if not allow_changes and vim.trim(repo.git({ 'status', '--porcelain', '--untracked-files=no' })) ~= '' then
    error('nvimos: commit or discard your changes before ' .. what, 0)
  end
end

--- Switch to a branch. Refuses with uncommitted changes to tracked files or unsaved buffers, unless
--- `how` says what to do with the changes: 'stash' stashes them first (put back when the checkout
--- fails), 'force' throws them away. Unsaved buffers always refuse.
function M.checkout(branch, how)
  if how == vim.NIL then
    how = nil
  end
  require_clean('switching branches', how ~= nil)
  if how == 'stash' then
    local msg = 'nvimos: before switching to ' .. branch
    repo.git({ 'stash', 'push', '-q', '-m', msg })
    local ok, err = pcall(repo.git, { 'checkout', '-q', branch })
    if not ok then
      pcall(repo.git, { 'stash', 'pop', '-q' })
      reload()
      error(err, 0)
    end
  elseif how == 'force' then
    repo.git({ 'checkout', '-q', '-f', branch })
  else
    repo.git({ 'checkout', '-q', branch })
  end
  reload()
  return true
end

-- Move the branch `base` from `old` to `new` with update-ref: refused when it moved meanwhile, and
-- the error says so, so nothing is overwritten.
local function move_base(base, new, old, head)
  local moved = pcall(repo.git, { 'update-ref', '-m', ('nvimos: merge %s into %s'):format(head, base), 'refs/heads/' .. base, new, old })
  if not moved then
    error(('nvimos: base moved during the merge: %s is at a new commit; nothing was saved'):format(base), 0)
  end
end

-- Merge `head` into `base` without a work tree, for a base that is not checked out here: the merge
-- commit is made in git's object store (merge-tree, commit-tree), and base moves with update-ref
-- guarded by its old value, so a base that moved meanwhile is not overwritten. The checkout, its
-- files and its buffers are not touched. A conflict changes nothing and names the files.
local function clean_merge(base, head)
  require_clean('merging', true)
  local root = repo.root()
  -- base checked out in another worktree (an agent's, say): update-ref would leave that folder stale
  local where = nil
  local path = nil
  for _, line in ipairs(lines(repo.git({ 'worktree', 'list', '--porcelain' }))) do
    path = line:match('^worktree (.+)$') or path
    if line == 'branch refs/heads/' .. base then
      where = path
    end
  end
  if where and vim.fs.normalize(where) ~= vim.fs.normalize(root) then
    error(('nvimos: %s is checked out in %s; merge it there or detach that worktree'):format(base, where), 0)
  end
  -- head already has all of base (it was rebased onto it): base moves forward, with no merge commit,
  -- so the history stays one straight line; otherwise merge-tree and commit-tree make the merge
  local old, commit = require('nvimos.merge').tree_merge(base, head, true)
  move_base(base, commit, old, head)
  return commit
end

-- Whether the main checkout is clean: no unsaved buffer under the root, no uncommitted change to a
-- tracked file. Then a merge onto the checked-out base runs as a plain `git merge`.
local function is_clean()
  return (pcall(require_clean, 'merging'))
end

--- Merge `head` into the local branch `base` with a merge commit (`--no-ff`). When `base` is not the
--- branch checked out here, the merge is made without a work tree (see clean_merge). When it is and
--- the checkout is clean, it is a plain `git merge`; a conflict there is undone (`merge --abort`) and
--- reported with the files. When it is and the checkout has changes, the merge is made without a work
--- tree too and the folder is brought forward (nvimos.merge.forward; `how` says what happens to
--- uncommitted changes in the files the merge changes: refuse, stash, discard, behind). Local only:
--- nothing is pushed. Returns the new base's sha when `how` is not given, else { commit, stash, behind }.
function M.merge(base, head, how)
  if how == vim.NIL then
    how = nil
  end
  if base == head then
    error('nvimos: base and head are the same', 0)
  end
  local ok = pcall(repo.git, { 'show-ref', '--verify', '-q', 'refs/heads/' .. base })
  if not ok then
    error('nvimos: the base must be a local branch: ' .. base, 0)
  end
  if vim.trim(repo.git({ 'rev-list', '--count', base .. '..' .. head })) == '0' then
    error(('nvimos: %s has nothing that %s lacks'):format(head, base), 0)
  end
  local current = vim.trim(repo.git({ 'branch', '--show-current' }))
  local function result(commit)
    return how and { commit = commit, behind = false } or commit
  end
  if current ~= base then
    return result(clean_merge(base, head))
  end
  if not is_clean() then
    local mg = require('nvimos.merge')
    local old, commit = mg.tree_merge(base, head, true)
    local r = mg.forward(base, head, old, commit, how)
    return how and r or r.commit
  end
  local merged, err = pcall(repo.git, { 'merge', '--no-ff', '-m', ("Merge branch '%s' into %s"):format(head, base), head })
  if not merged then
    local files = vim.trim(repo.git({ 'diff', '--name-only', '--diff-filter=U' }))
    pcall(repo.git, { 'merge', '--abort' })
    reload()
    if files ~= '' then
      error('nvimos: merge conflict in ' .. table.concat(vim.split(files, '\n'), ', ') .. ' (merge undone)', 0)
    end
    error(err, 0)
  end
  reload()
  return result(vim.trim(repo.git({ 'rev-parse', 'HEAD' })))
end

--- Rebase the local branch `head` onto `base`, checking `head` out first when it is not the current
--- branch. Local only: nothing is pushed. A conflict is undone (`rebase --abort`) and reported with
--- the files. Returns 'up-to-date' when `head` already has all of `base`, else the new HEAD's sha.
function M.rebase(base, head)
  if base == head then
    error('nvimos: base and head are the same', 0)
  end
  local ok = pcall(repo.git, { 'show-ref', '--verify', '-q', 'refs/heads/' .. head })
  if not ok then
    error('nvimos: the head must be a local branch: ' .. head, 0)
  end
  if vim.trim(repo.git({ 'rev-list', '--count', head .. '..' .. base })) == '0' then
    return 'up-to-date'
  end
  require_clean('rebasing')
  local current = vim.trim(repo.git({ 'branch', '--show-current' }))
  if current ~= head then
    repo.git({ 'checkout', '-q', head })
  end
  local rebased, err = pcall(repo.git, { 'rebase', base })
  if not rebased then
    local files = vim.trim(repo.git({ 'diff', '--name-only', '--diff-filter=U' }))
    pcall(repo.git, { 'rebase', '--abort' })
    reload()
    if files ~= '' then
      error('nvimos: rebase conflict in ' .. table.concat(vim.split(files, '\n'), ', ') .. ' (rebase undone)', 0)
    end
    error(err, 0)
  end
  reload()
  return vim.trim(repo.git({ 'rev-parse', 'HEAD' }))
end

--- Commit the index with `message`. Returns the new commit's sha.
function M.commit(message)
  if vim.trim(message or '') == '' then
    error('nvimos: empty commit message', 0)
  end
  repo.git({ 'commit', '-q', '-F', '-' }, { stdin = message })
  return vim.trim(repo.git({ 'rev-parse', 'HEAD' }))
end

return M
