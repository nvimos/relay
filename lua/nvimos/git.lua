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
    '%(refname:lstrip=2)',
    '%(objectname:short)',
    '%(upstream:lstrip=2)',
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
  return lines(repo.git({ 'for-each-ref', '--sort=-creatordate', '--format=%(refname:lstrip=2)', 'refs/tags' }))
end

--- The remotes and their branches, and each local branch's upstream:
--- { remotes = { { name, url } }, branches = { { remote, name, sha, date, subject } },
---   upstream = { local = 'origin/main' }, track = { local = '[behind 1]' } }.
--- A branch name is whatever follows refs/remotes/<remote>/ (`mac-run/main` stays whole); each
--- refs/remotes/<remote>/HEAD is skipped by its full ref name. track is git's raw %(upstream:track).
function M.remote_branches()
  local remotes, names = {}, {}
  local cfg = repo.git({ 'config', '--get-regexp', '^remote\\..*\\.url$' }, { ok_codes = { 0, 1 } })
  for _, l in ipairs(lines(cfg)) do
    local name, url = l:match('^remote%.(.+)%.url (.*)$')
    if name then
      remotes[#remotes + 1] = { name = name, url = url }
      names[#names + 1] = name
    end
  end
  table.sort(names, function(a, b)
    return #a > #b -- the longest remote name first, so `a/b` is not taken for a branch of `a`
  end)
  local fmt = table.concat({
    '%(refname)', '%(objectname:short)', '%(committerdate:unix)', '%(contents:subject)',
  }, '%1f')
  local branches = {}
  for _, l in ipairs(lines(repo.git({ 'for-each-ref', '--format=' .. fmt, 'refs/remotes' }))) do
    local f = vim.split(l, SEP, { plain = true })
    local rest = f[1]:match('^refs/remotes/(.+)$')
    local remote, name
    for _, r in ipairs(names) do
      if rest:sub(1, #r + 1) == r .. '/' then
        remote, name = r, rest:sub(#r + 2)
        break
      end
    end
    if not remote then
      remote, name = rest:match('^([^/]+)/(.+)$')
    end
    if remote and name ~= 'HEAD' then
      branches[#branches + 1] = {
        remote = remote, name = name, sha = f[2], date = tonumber(f[3]), subject = f[4] or '',
      }
    end
  end
  local upstream, track = vim.empty_dict(), vim.empty_dict()
  local lfmt = '%(refname:lstrip=2)%1f%(upstream:lstrip=2)%1f%(upstream:track)'
  for _, l in ipairs(lines(repo.git({ 'for-each-ref', '--format=' .. lfmt, 'refs/heads' }))) do
    local f = vim.split(l, SEP, { plain = true })
    if (f[2] or '') ~= '' then
      upstream[f[1]] = f[2]
      track[f[1]] = f[3] or ''
    end
  end
  return { remotes = remotes, branches = branches, upstream = upstream, track = track }
end

-- Fetch --------------------------------------------------------------------------------------

--- How long one remote may take, ms. A field so a test can shorten it.
M.fetch_timeout_ms = 30000

-- Local config keys that make git run a program on fetch; a repository that sets one is not fetched.
local HOSTILE = '^(core\\.sshcommand|credential\\.(.*\\.)?helper|remote\\..*\\.uploadpack|protocol\\..*\\.allow)$'

-- The first hostile key set by the repository's own config (local or worktree scope), and the last
-- global or system core.sshCommand (the user's own ssh, kept and put in batch mode).
local function fetch_preflight()
  local out = repo.git({ 'config', '--show-scope', '--get-regexp', HOSTILE }, { ok_codes = { 0, 1 } })
  local bad, user_ssh
  for _, l in ipairs(lines(out)) do
    local scope, key, value = l:match('^(%S+)%s+(%S+)%s*(.*)$')
    if scope == 'local' or scope == 'worktree' then
      bad = bad or key
    elseif key == 'core.sshcommand' and vim.trim(value) ~= '' then
      user_ssh = vim.trim(value)
    end
  end
  return bad, user_ssh
end

--- The ssh command a fetch runs, in batch mode: GIT_SSH_COMMAND, else the user's core.sshCommand,
--- else ssh. Nil when only GIT_SSH is set: a program (plink) that may not take ssh's options.
function M.batch_ssh(user_ssh, env)
  env = env or vim.env
  local own = env.GIT_SSH_COMMAND or ''
  if own == '' and (env.GIT_SSH or '') ~= '' then
    return nil
  end
  local base = own ~= '' and own or user_ssh or 'ssh'
  return base .. ' -o BatchMode=yes -o ConnectTimeout=10'
end

local function remote_refs(root)
  local out = vim.system({ 'git', '--no-optional-locks', 'for-each-ref', '--format=%(refname) %(objectname)', 'refs/remotes' },
    { cwd = root, text = true }):wait()
  return out.stdout or ''
end

local fetches, next_fetch = {}, 0

--- Start `git fetch --prune` of `remote` (nil: every remote) without blocking Neovim, and return
--- an id for fetch_poll. Each remote runs in its own process, in parallel, killed after
--- M.fetch_timeout_ms, non-interactive (no prompts; ssh in batch mode, the user's own ssh command
--- too: M.batch_ssh), with hooks off (the reference-transaction hook fires on fetch). A repository
--- whose own config sets core.sshCommand, a credential helper, remote.*.uploadpack or
--- protocol.*.allow is refused: each remote is then reported as failed, naming the key.
function M.fetch_start(remote)
  if remote == vim.NIL then
    remote = nil
  end
  local root = repo.root()
  local names = {}
  if remote then
    names[1] = remote
  else
    names = lines(repo.git({ 'remote' }))
  end
  next_fetch = next_fetch + 1
  local job = { failed = vim.empty_dict(), done = false, moved = false, total = #names }
  fetches[next_fetch] = job
  local id = next_fetch
  local function finish()
    vim.schedule(function()
      job.moved = job.before ~= remote_refs(root)
      job.done = true
    end)
  end
  local bad, user_ssh = fetch_preflight()
  job.before = remote_refs(root)
  if bad then
    for _, n in ipairs(names) do
      job.failed[n] = 'refused: the repository config sets ' .. bad
    end
    finish()
    return id
  end
  if #names == 0 then
    finish()
    return id
  end
  local env = { GIT_TERMINAL_PROMPT = '0', GCM_INTERACTIVE = 'never', GIT_SSH_COMMAND = M.batch_ssh(user_ssh) }
  local left = #names
  local nohooks = vim.fs.joinpath(vim.fn.stdpath('cache'), 'nvimos-no-hooks') -- never created
  for _, n in ipairs(names) do
    -- The limit is our own timer, not vim.system's `timeout`: that one reports only once the
    -- process's pipes close, and on Windows a child of git (the cmd\git.exe launcher's real git)
    -- can hold them open after the kill, so the fetch never ended (GitHub's Windows runner).
    local ended, proc = false, nil
    local function settle(reason)
      if ended then
        return
      end
      ended = true
      if reason then
        job.failed[n] = reason
      end
      left = left - 1
      if left == 0 then
        finish()
      end
    end
    local timer = vim.defer_fn(function()
      settle(('timed out after %d s'):format(M.fetch_timeout_ms / 1000))
      if proc then
        pcall(proc.kill, proc, 9)
      end
    end, M.fetch_timeout_ms)
    proc = vim.system({
      'git', '--no-optional-locks', '-c', 'core.hooksPath=' .. nohooks, '-c', 'core.fsmonitor=false',
      '-c', 'gc.auto=0', '-c', 'color.ui=false', 'fetch', '--prune', '--no-recurse-submodules', '--', n,
    }, { cwd = root, text = true, env = env }, function(r)
      vim.schedule(function()
        if not timer:is_closing() then
          timer:stop()
          timer:close()
        end
        if r.code == 0 then
          settle(nil)
        elseif r.signal ~= 0 then
          settle(('timed out after %d s'):format(M.fetch_timeout_ms / 1000))
        else
          local err = vim.trim(r.stderr or '')
          settle(err ~= '' and err or ('git fetch exited with ' .. r.code))
        end
      end)
    end)
  end
  return id
end

--- The state of a fetch_start: { done = false } while it runs, then once { done = true, failed =
--- { remote = reason }, moved = whether a refs/remotes ref changed }. An unknown id is done with
--- every remote failed.
function M.fetch_poll(id)
  local job = fetches[id]
  if not job then
    return { done = true, failed = { ['?'] = 'unknown fetch' }, moved = false, total = 1 }
  end
  if not job.done then
    return { done = false }
  end
  fetches[id] = nil
  return { done = true, failed = job.failed, moved = job.moved, total = job.total }
end

local reload, require_clean -- defined with the other writes below

--- Bring the local `branch` up to its upstream when that is a fast-forward (git refuses otherwise).
--- The checked-out branch: `git merge --ff-only @{upstream}` behind the same guard as checkout
--- (uncommitted changes refuse unless `how` is 'stash' or 'force'). Any other branch moves without
--- touching the folder: `git fetch . refs/remotes/<remote>/<name>:refs/heads/<branch>`.
--- Returns true, or with 'stash' a note when the changes clash with the fast-forward and stay stashed.
function M.fast_forward(branch, how)
  if how == vim.NIL then
    how = nil
  end
  local up = vim.trim(repo.git({ 'rev-parse', '--symbolic-full-name', branch .. '@{upstream}' }))
  if not up:match('^refs/remotes/') then
    error('nvimos: ' .. branch .. ' has no remote upstream', 0)
  end
  if vim.trim(repo.git({ 'branch', '--show-current' })) ~= branch then
    repo.git({ 'fetch', '--no-write-fetch-head', '.', up .. ':refs/heads/' .. branch })
    return true
  end
  require_clean('fast-forwarding', how ~= nil)
  if how == 'force' then
    local ok = pcall(repo.git, { 'merge-base', '--is-ancestor', 'HEAD', up })
    if not ok then
      error('nvimos: ' .. branch .. ' cannot be fast-forwarded: it has commits of its own', 0)
    end
    repo.git({ 'reset', '-q', '--hard', up })
  elseif how == 'stash' then
    local message = 'nvimos: before fast-forwarding ' .. branch
    local function stash_tip()
      local found, tip = pcall(repo.git, { 'rev-parse', '-q', '--verify', 'refs/stash' })
      return found and vim.trim(tip) or ''
    end
    local older = stash_tip()
    repo.git({ 'stash', 'push', '-q', '-m', message })
    -- a change stash cannot save (a submodule's own edits, or none at all) makes no entry: then
    -- stash@{0} is an older stash of the user's, never to be popped here (Ops' review, 2026-12-11)
    local stashed = stash_tip() ~= older
    local kept = ' Your changes are kept in the stash as stash@{0} "' .. message .. '".'
    local ok, err = pcall(repo.git, { 'merge', '--ff-only', '-q', up })
    if not ok then
      if stashed and not pcall(repo.git, { 'stash', 'pop', '-q' }) then
        -- the tree was HEAD before the pop and the stash is still there: nothing is lost
        repo.git({ 'reset', '--hard', '-q', 'HEAD' })
        err = err .. kept
      end
      reload()
      error(err, 0)
    end
    if not stashed then
      reload()
      return true
    end
    -- The changes come back only when they merge cleanly with what the fast-forward brought: a
    -- conflicting pop writes git's markers into the user's file (Ops' verify run, 2026-12-10). A
    -- three-way merge in memory decides, so edits to other lines of a changed file come back too;
    -- a clash stays in the stash and the caller gets a note (the fast-forward itself worked).
    -- Exit 0: clean, 1: conflicts (the files follow the tree id), else (a git before 2.40 has no
    -- --merge-base): try the pop.
    local r = vim.system({ 'git', '-c', 'core.quotepath=false', 'merge-tree', '--write-tree', '--name-only',
      '--merge-base=stash@{0}^1', 'HEAD', 'stash@{0}' }, { cwd = repo.root(), text = true }):wait()
    local clashed = {}
    if r.code == 1 then
      local seen = {}
      for i, l in ipairs(vim.split(r.stdout, '\n', { plain = true })) do
        if i > 1 and l == '' then
          break
        end
        if i > 1 and not seen[l] then
          seen[l] = true
          clashed[#clashed + 1] = l
        end
      end
    else
      if pcall(repo.git, { 'stash', 'pop', '-q' }) then
        reload()
        return true
      end
      repo.git({ 'reset', '--hard', '-q', 'HEAD' }) -- as above: the stash still has it all
    end
    reload()
    return ('Fast-forwarded %s. Your changes clash with it%s; they are kept in the stash as stash@{0} "%s" '
      .. '(git stash pop, after a commit or in a worktree).'):format(
      branch, #clashed > 0 and (' in ' .. table.concat(clashed, ', ')) or '', message)
  else
    repo.git({ 'merge', '--ff-only', '-q', up })
  end
  reload()
  return true
end

--- Local branches already merged into base: their names, without base itself and without
--- branches that point at base's tip (they have nothing of their own yet).
function M.merged(base)
  local tip = vim.trim(repo.git({ 'rev-parse', base }))
  local fmt = '%(refname:lstrip=2)%1f%(objectname)'
  local out = repo.git({ 'for-each-ref', '--merged=' .. base, '--format=' .. fmt, 'refs/heads' })
  local list = {}
  for _, l in ipairs(lines(out)) do
    local f = vim.split(l, SEP, { plain = true })
    if f[1] ~= base and f[2] ~= tip then list[#list + 1] = f[1] end
  end
  return list
end

--- Every worktree of the repository, the main checkout first:
--- { { path, head (short), branch (nil when detached), main } }.
function M.worktrees()
  local root = vim.fs.normalize(repo.root())
  local list, cur = {}, nil
  local function flush()
    if cur then
      cur.main = vim.fs.normalize(cur.path) == root
      list[#list + 1] = cur
    end
    cur = nil
  end
  for _, line in ipairs(vim.split(repo.git({ 'worktree', 'list', '--porcelain' }), '\n', { plain = true })) do
    local path = line:match('^worktree (.+)$')
    if path then
      flush()
      cur = { path = path, head = '' }
    elseif cur then
      local head = line:match('^HEAD (%x+)$')
      if head then cur.head = head:sub(1, 7) end
      cur.branch = line:match('^branch refs/heads/(.+)$') or cur.branch
    end
  end
  flush()
  table.sort(list, function(a, b) return a.main and not b.main end)
  return list
end

--- The linked worktree (not the main checkout) at `path`, or an error.
local function linked_worktree(path)
  for _, w in ipairs(M.worktrees()) do
    if not w.main and vim.fs.normalize(w.path) == vim.fs.normalize(path) then return w end
  end
  error(('nvimos: %s is not a linked worktree of this repository'):format(path), 0)
end

--- The uncommitted changes of the linked worktree at `path`, as `git status --porcelain` lines
--- (staged, unstaged and untracked): work that is on no branch. Only a worktree of this repository.
function M.worktree_changes(path)
  local w = linked_worktree(path)
  return lines(repo.git({ '-C', w.path, 'status', '--porcelain', '--untracked-files=all' }))
end

--- Detach HEAD in the linked worktree at `path`: its branch is free to be merged into or checked out
--- elsewhere; its files and uncommitted changes stay. Only a worktree of this repository.
function M.detach_worktree(path)
  local w = linked_worktree(path)
  repo.git({ '-C', w.path, 'checkout', '--detach' })
  return true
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
    '--decorate-refs=refs/heads', '--decorate-refs=refs/remotes', '--decorate-refs=refs/tags',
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

--- out without the sections of unmerged files (`diff --cc`), which diffparse does not read.
local function plain_sections(out)
  if not out:find('diff --cc ', 1, true) then
    return out
  end
  local kept, keep = {}, true
  for line in (out .. '\n'):gmatch('(.-)\n') do
    if line:sub(1, 5) == 'diff ' then
      keep = line:sub(1, 11) == 'diff --git '
    end
    if keep then
      kept[#kept + 1] = line
    end
  end
  return table.concat(kept, '\n')
end

--- Every changed tracked file's diff on one side in one git call, as diff_file gives each:
--- staged = index vs HEAD, otherwise work tree vs index. Untracked and unmerged files are not in it.
function M.diff_all(staged)
  local out = repo.git(diff_args(staged and { '--cached' } or {}))
  local files = {}
  for _, f in ipairs(diffparse.parse(plain_sections(out), true)) do
    f._header = nil
    for _, hk in ipairs(f.hunks) do
      hk._raw = nil
    end
    files[#files + 1] = f
  end
  return files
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
function reload(path)
  local buf = path and loaded_buf(path)
  if path and not buf then
    return
  end
  vim.cmd.checktime(buf)
end

local function same_lines(shown, now)
  if #shown ~= #now then
    return false
  end
  for i, l in ipairs(shown) do
    local n = now[i]
    if l.kind ~= n.kind or l.text ~= n.text or (l.no_eol == true) ~= (n.no_eol == true) then
      return false
    end
  end
  return true
end

-- Find the hunk with these start lines in a fresh diff, as a patch for git apply.
local function hunk_patch(path, staged, hunk)
  local f = M._diff_file_raw(path, staged)
  if not f then
    error('nvimos: no changes in ' .. path, 0)
  end
  for _, hk in ipairs(f.hunks) do
    if hk.old_start == hunk.old_start and hk.new_start == hunk.new_start then
      -- hunk.lines (optional): what the client showed; other lines under the same starts are not it
      if hunk.lines and not same_lines(hunk.lines, hk.lines) then
        break
      end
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
function require_clean(what, allow_changes)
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
local function switch(args, label, how)
  if how == vim.NIL then
    how = nil
  end
  require_clean('switching branches', how ~= nil)
  local cmd = { 'checkout', '-q' }
  if how == 'force' then
    table.insert(cmd, '-f')
  end
  vim.list_extend(cmd, args)
  if how == 'stash' then
    repo.git({ 'stash', 'push', '-q', '-m', 'nvimos: before switching to ' .. label })
    local ok, err = pcall(repo.git, cmd)
    if not ok then
      pcall(repo.git, { 'stash', 'pop', '-q' })
      reload()
      error(err, 0)
    end
  else
    repo.git(cmd)
  end
  reload()
  return true
end

--- The untracked files, ignored ones too, that a forced checkout of `ref` writes over or removes:
--- where `ref` has a path that the index lacks.
function M.checkout_overwrites(ref)
  local out = repo.git({ 'diff', '--cached', '--name-only', '--no-renames', '--diff-filter=D', '-z', ref, '--' })
  return require('nvimos.merge').in_the_way(vim.split(out, '\0', { plain = true, trimempty = true }))
end

--- The untracked files, ignored ones too, where M.rebase(base, head) writes or removes a file:
--- `base`'s files, those of every commit it replays (one added and removed again in between too),
--- and `head`'s when it is checked out first. Empty when there is nothing to rebase.
function M.rebase_overwrites(base, head)
  if base == head or vim.trim(repo.git({ 'rev-list', '--count', head .. '..' .. base })) == '0' then
    return {}
  end
  local paths = {}
  local function add(args)
    vim.list_extend(paths, vim.split(repo.git(args), '\0', { plain = true, trimempty = true }))
  end
  local function lacking(ref)
    add({ 'diff', '--cached', '--name-only', '--no-renames', '--diff-filter=D', '-z', ref, '--' })
  end
  lacking(base)
  if vim.trim(repo.git({ 'branch', '--show-current' })) ~= head then
    lacking(head)
  end
  add({
    'log', '--no-merges', '--right-only', '--cherry-pick', '--no-renames', '--no-show-signature',
    '--diff-filter=d', '--name-only', '--format=', '-z', base .. '...' .. head, '--',
  })
  return require('nvimos.merge').in_the_way(paths)
end

function M.checkout(branch, how)
  return switch({ branch }, branch, how)
end

--- Make the local branch `name` track the remote-tracking ref `remote_ref` (`origin/x`) and switch
--- to it, behind the same guard as checkout. Refused when `name` exists.
function M.checkout_tracking(remote_ref, name, how)
  if pcall(repo.git, { 'show-ref', '--verify', '-q', 'refs/heads/' .. name }) then
    error(('nvimos: a local branch %s exists already'):format(name), 0)
  end
  return switch({ '--track', '-b', name, remote_ref }, name, how)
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
  require('nvimos.merge').refuse_untracked(base, head)
  local mg = require('nvimos.merge')
  local args = mg.own_rerere()
  vim.list_extend(args, { 'merge', '--no-ff', '-m', ("Merge branch '%s' into %s"):format(head, base), head })
  local merged, err = pcall(repo.git, args)
  if not merged then
    local files = vim.trim(repo.git({ 'diff', '--name-only', '--diff-filter=U' }))
    local note = mg.replay_note()
    pcall(repo.git, { 'merge', '--abort' })
    reload()
    if files ~= '' then
      error('nvimos: merge conflict in ' .. table.concat(vim.split(files, '\n'), ', ') .. ' (merge undone)' .. note, 0)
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
  local mg = require('nvimos.merge')
  local args = mg.own_rerere()
  vim.list_extend(args, { 'rebase', base })
  local rebased, err = pcall(repo.git, args)
  if not rebased then
    local files = vim.trim(repo.git({ 'diff', '--name-only', '--diff-filter=U' }))
    local note = mg.replay_note()
    pcall(repo.git, { 'rebase', '--abort' })
    reload()
    if files ~= '' then
      error('nvimos: rebase conflict in ' .. table.concat(vim.split(files, '\n'), ', ') .. ' (rebase undone)' .. note, 0)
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
