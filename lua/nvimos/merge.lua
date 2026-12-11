-- A merge with conflicts, finished in a worktree of Ops's own (TASK-146, TASK-151 to TASK-153): the
-- main checkout never sees a conflict marker. A pre-flight with `git merge-tree` tells whether a
-- merge would conflict before anything changes. Each function reads or writes one worktree or
-- one of its files; the Ops state keeps the path.
local repo = require('nvimos.repo')

local M = {}

-- `|||||||` starts the base section of merge.conflictStyle diff3 and zdiff3.
local MARKERS = { '^<<<<<<<', '^|||||||$', '^||||||| ', '^=======$', '^>>>>>>>' }

local function is_base(line)
  line = line:gsub('\r$', '')
  return line == '|||||||' or line:match('^||||||| ') ~= nil
end

local function lines(text)
  return vim.split(text, '\n', { plain = true, trimempty = true })
end

-- Windows files end their lines in CRLF: the marker patterns match without the carriage return.
local function bare(line)
  return (line:gsub('\r$', ''))
end

local function is_marker(line)
  for _, pat in ipairs(MARKERS) do
    if bare(line):match(pat) then
      return true
    end
  end
  return false
end

--- The files a merge of `head` into `base` would conflict on, read only: nothing in the repo changes.
--- Returns an empty list when the merge is clean.
function M.preflight(base, head)
  local r = vim.system({ 'git', '-c', 'core.quotepath=false', 'merge-tree', '--write-tree', '--name-only', base, head },
    { cwd = repo.root(), text = true }):wait()
  if r.code == 0 then
    return {}
  end
  if r.code ~= 1 then
    error('nvimos: git merge-tree: ' .. vim.trim(r.stderr ~= '' and r.stderr or r.stdout), 0)
  end
  local out = lines(r.stdout)
  local files = {}
  for i = 2, #out do
    if out[i] == '' then
      break
    end
    table.insert(files, out[i])
  end
  return files
end

--- Files still unmerged in the worktree at `path`.
function M.unmerged(path)
  local out = vim.trim(repo.git({ 'diff', '--name-only', '--diff-filter=U' }, { cwd = path }))
  return out == '' and {} or lines(out)
end

--- For a merge or rebase that stops at the first conflict and undoes itself: the user's own
--- rerere config (`rerere.enabled`, or unset with an `rr-cache` folder, as git decides) fills in
--- fixes it recorded before, and with `rerere.autoUpdate` stages them, so git stops with nothing
--- unmerged and the stop read as an unknown failure (Ops' review, 2026-12-11). With rerere on this
--- returns the git options that keep such files unmerged, so they count as the conflicts they are.
function M.own_rerere(cwd)
  local ok, on = pcall(repo.git, { 'config', '--type=bool', '--get', 'rerere.enabled' }, { cwd = cwd, ok_codes = { 0, 1 } })
  on = ok and vim.trim(on) or ''
  if on == 'false' then
    return {}
  end
  if on ~= 'true' then
    local dir = vim.trim(repo.git({ 'rev-parse', '--git-common-dir' }, { cwd = cwd }))
    if not (dir:match('^%a:') or dir:match('^/')) then
      dir = vim.fs.joinpath(cwd or repo.root(), dir)
    end
    if not vim.uv.fs_stat(vim.fs.joinpath(dir, 'rr-cache')) then
      return {}
    end
  end
  return { '-c', 'rerere.autoUpdate=false' }
end

--- The note for unmerged files in `cwd` that rerere filled in (both sides staged, no markers in the
--- file), or ''.
function M.replay_note(cwd)
  local root = cwd or repo.root()
  local sides = {}
  for _, l in ipairs(lines(repo.git({ 'ls-files', '-u' }, { cwd = cwd }))) do
    local meta, f = l:match('^(.-)\t(.*)$')
    if f then
      sides[f] = sides[f] or {}
      sides[f][meta:match('(%d)$')] = true
    end
  end
  local names = {}
  for f, st in pairs(sides) do
    if st['2'] and st['3'] then
      local fh = io.open(vim.fs.joinpath(root, f), 'rb')
      local text = fh and fh:read('*a') or nil
      if fh then
        fh:close()
      end
      if text and not text:find('\0', 1, true) and not text:find('\n<<<<<<< ') and not text:find('^<<<<<<< ') then
        names[#names + 1] = f
      end
    end
  end
  table.sort(names)
  if #names == 0 then
    return ''
  end
  return '; your git (rerere) had earlier fixes for ' .. table.concat(names, ', ') .. ': Merge beside shows them to check'
end

--- Where the merge worktree for `head` lives: %TEMP%\nvimos-ops\merge.<repo>.<branch>, `/` in the
--- branch name becomes `-`. Without TEMP (Linux), the system's temp folder: a relative path would
--- be taken from two different folders by Neovim and git.
function M.path_for(head)
  local dir = vim.fs.joinpath(vim.env.TEMP or vim.uv.os_tmpdir(), 'nvimos-ops')
  return vim.fs.joinpath(dir, ('merge.%s.%s'):format(vim.fs.basename(repo.root()), (head:gsub('/', '-'))))
end

local function remove_worktree(path)
  pcall(repo.git, { 'worktree', 'remove', '--force', path })
  repo.git({ 'worktree', 'prune' })
  if vim.uv.fs_stat(path) then
    vim.fn.delete(path, 'rf')
  end
end

-- What `start` left in the merge worktree, one line per path: `C` for a conflicted one (`-` else),
-- the hash of its bytes (`-`: no file) and the path. Kept in the worktree's git dir, so it goes with it.
local function record_path(path)
  return vim.trim(repo.git({ 'rev-parse', '--absolute-git-dir' }, { cwd = path })) .. '/ops-start'
end

local function names(out)
  return vim.split(out, '\0', { plain = true, trimempty = true })
end

local function hashes(path, files)
  local out, there = {}, {}
  for _, f in ipairs(files) do
    local st = vim.uv.fs_stat(vim.fs.joinpath(path, f))
    out[f] = '-'
    if st and st.type == 'file' then
      table.insert(there, f)
    end
  end
  if #there > 0 then
    local sums = lines(repo.git({ 'hash-object', '--no-filters', '--stdin-paths' },
      { cwd = path, stdin = table.concat(there, '\n') .. '\n' }))
    for i, f in ipairs(there) do
      out[f] = vim.trim(sums[i])
    end
  end
  return out
end

local function record(path, conflicted)
  local files = names(repo.git({ 'diff', '--name-only', '--no-renames', '-z', 'HEAD' }, { cwd = path }))
  for _, f in ipairs(conflicted) do
    if not vim.tbl_contains(files, f) then
      table.insert(files, f)
    end
  end
  local sums, text = hashes(path, files), {}
  for _, f in ipairs(files) do
    table.insert(text, ('%s %s %s\n'):format(vim.tbl_contains(conflicted, f) and 'C' or '-', sums[f], f))
  end
  local out = assert(io.open(record_path(path), 'wb'))
  out:write(table.concat(text))
  out:close()
end

--- The files of the merge in the worktree at `path` that hold work of mine (resolved, or changed
--- since the merge was started): what throwing it away loses. nil when it cannot be told (a merge
--- started without a record).
function M.work(path)
  local file = io.open(record_path(path), 'rb')
  if not file then
    return nil
  end
  local was, files = {}, {}
  for line in file:read('*a'):gmatch('[^\n]+') do
    local mark, sum, name = line:match('^(%S) (%S+) (.*)$')
    was[name] = { conflicted = mark == 'C', sum = sum }
    table.insert(files, name)
  end
  file:close()
  local status = repo.git({ 'status', '--porcelain=v1', '-z', '--no-renames', '--untracked-files=all' }, { cwd = path })
  for _, entry in ipairs(names(status)) do
    local name = entry:sub(4)
    if not was[name] then
      table.insert(files, name)
    end
  end
  local sums, unresolved, out = hashes(path, files), M.unmerged(path), {}
  for _, f in ipairs(files) do
    local w = was[f]
    if not w or sums[f] ~= w.sum or (w.conflicted and not vim.tbl_contains(unresolved, f)) then
      table.insert(out, f)
    end
  end
  table.sort(out)
  return out
end

--- Start the merge of `head` into `base` in its worktree, detached at base's commit, and leave it
--- in progress (`merge --no-commit`). Returns { path, files } with the conflicted files (empty when
--- the merge is clean; it is still in progress, finish commits it). A worktree left from before is
--- removed first.
function M.start(base, head)
  local path = M.path_for(head)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  remove_worktree(path)
  repo.git({ 'worktree', 'add', '--detach', path, base })
  local r = vim.system({ 'git', 'merge', '--no-commit', '--no-ff', head }, { cwd = path, text = true }):wait()
  local files = M.unmerged(path)
  if r.code ~= 0 and #files == 0 then
    remove_worktree(path)
    error('nvimos: git merge: ' .. vim.trim(r.stderr ~= '' and r.stderr or r.stdout), 0)
  end
  record(path, files)
  return { path = path, files = files }
end

--- The merge that waits in `head`'s folder, which `start` would delete: { path, files, unresolved,
--- can_go_on }, nil when there is none. `files` are its conflicted files; `can_go_on` is whether it
--- was made from the commits base and head have now. A folder git cannot read is an error, so
--- nothing is deleted then.
function M.waiting(base, head)
  local path = M.path_for(head)
  if not vim.uv.fs_stat(vim.fs.joinpath(path, '.git')) then
    return nil
  end
  local at = vim.trim(repo.git({ 'rev-parse', 'HEAD' }, { cwd = path }))
  local function ok(args, cwd)
    return (pcall(repo.git, args, { cwd = cwd }))
  end
  local sides = { 'HEAD', 'MERGE_HEAD' }
  if not ok({ 'rev-parse', '-q', '--verify', 'MERGE_HEAD' }, path) then
    -- committed already (a refused finish keeps it): it waits while base lacks it
    if not ok({ 'rev-parse', '-q', '--verify', 'HEAD^2' }, path)
      or ok({ 'merge-base', '--is-ancestor', at, 'refs/heads/' .. base }) then
      return nil
    end
    sides = { 'HEAD^1', 'HEAD^2' }
  end
  local made = lines(repo.git({ 'rev-parse', sides[1], sides[2] }, { cwd = path }))
  local unresolved = M.unmerged(path)
  local files = M.preflight(made[1], made[2])
  for _, f in ipairs(unresolved) do
    if not vim.tbl_contains(files, f) then
      table.insert(files, f)
    end
  end
  local now = lines(repo.git({ 'rev-parse', 'refs/heads/' .. base, head }))
  return {
    path = path,
    files = files,
    unresolved = unresolved,
    can_go_on = #files > 0 and vim.deep_equal(now, made),
  }
end

--- The conflict hunks of a file in the worktree, in order. Each hunk: { ours = {...}, theirs = {...} }
--- with the lines of each side, as they stand between the markers.
function M.hunks(path, file)
  local text = vim.fn.readfile(vim.fs.joinpath(path, file))
  local out, cur, side = {}, nil, nil
  for _, line in ipairs(text) do
    if bare(line):match('^<<<<<<<') then
      cur = { ours = {}, theirs = {} }
      side = 'ours'
    elseif cur and is_base(line) then
      side = 'base'
    elseif cur and bare(line):match('^=======$') then
      side = 'theirs'
    elseif cur and bare(line):match('^>>>>>>>') then
      table.insert(out, cur)
      cur, side = nil, nil
    elseif cur and side ~= 'base' then
      table.insert(cur[side], line)
    end
  end
  return out
end

--- Replace conflict hunk number `index` of `file` with one side, `ours` or `theirs`. The other
--- hunks keep their markers.
function M.pick(path, file, index, side)
  if side ~= 'ours' and side ~= 'theirs' then
    error('nvimos: side must be ours or theirs', 0)
  end
  local full = vim.fs.joinpath(path, file)
  -- the bytes, not readfile: every line keeps its own ending, and the file its byte order mark
  local f = assert(io.open(full, 'rb'))
  local data = f:read('*a')
  f:close()
  local bom = data:sub(1, 3) == '\239\187\191' and data:sub(1, 3) or ''
  local out, n, cur, mode, keep = {}, 0, nil, nil, nil
  for chunk in data:sub(#bom + 1):gmatch('[^\n]*\n?') do
    local line = chunk:gsub('\r?\n$', '')
    if chunk == '' then
      break
    elseif bare(line):match('^<<<<<<<') then
      n = n + 1
      cur = { raw = { chunk }, ours = {}, theirs = {}, base = {} }
      mode = 'ours'
    elseif cur and is_base(line) then
      table.insert(cur.raw, chunk)
      mode = 'base'
    elseif cur and bare(line):match('^=======$') then
      table.insert(cur.raw, chunk)
      mode = 'theirs'
    elseif cur and bare(line):match('^>>>>>>>') then
      table.insert(cur.raw, chunk)
      keep = n == index and cur[side] or cur.raw
      for _, l in ipairs(keep) do
        table.insert(out, l)
      end
      cur, mode = nil, nil
    elseif cur then
      table.insert(cur.raw, chunk)
      table.insert(cur[mode], chunk)
    else
      table.insert(out, chunk)
    end
  end
  if n < index then
    error(('nvimos: %s has no conflict hunk %d'):format(file, index), 0)
  end
  -- a hunk whose end marker is missing stays as it was
  vim.list_extend(out, cur and cur.raw or {})
  local ok, err = require('nvimos.safe_write').write(full, bom .. table.concat(out))
  if not ok then
    error(('nvimos: cannot write %s: %s'):format(file, tostring(err)), 0)
  end
end

--- Mark a file resolved (`git add`), refused while it still has a conflict marker at the start of a line.
function M.add(path, file)
  local text = vim.fn.readfile(vim.fs.joinpath(path, file))
  for i, line in ipairs(text) do
    if is_marker(line) then
      error(('nvimos: %s still has a conflict marker at line %d (%s)'):format(file, i, vim.trim(line)), 0)
    end
  end
  repo.git({ 'add', '--', file }, { cwd = path })
end

-- Move the branch `base` from `old` to `new`, guarded by `old` (update-ref): refused when it moved
-- meanwhile. The error text starts with `nvimos: base moved during the merge`: Ops offers a rebase on it.
local function move_base(base, new, old, head)
  local moved = pcall(repo.git, { 'update-ref', '-m', ('nvimos: merge %s into %s'):format(head, base), 'refs/heads/' .. base, new, old })
  if not moved then
    error(('nvimos: base moved during the merge: %s is at a new commit; nothing was saved'):format(base), 0)
  end
end

local function is_here(base)
  return vim.trim(repo.git({ 'branch', '--show-current' })) == base
end

-- Of the files a merge changes (`paths`, relative to the root): the ones with uncommitted changes to
-- tracked files, and the loaded buffers with unsaved changes on them ({ path, buf }).
local function overlap(paths)
  local out = { files = {}, unsaved = {} }
  if #paths == 0 then
    return out
  end
  local wanted = {}
  for _, p in ipairs(paths) do
    wanted[vim.fs.normalize(vim.fs.joinpath(repo.root(), p)):lower()] = p
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.fs.normalize(vim.api.nvim_buf_get_name(buf)):lower()
    if vim.bo[buf].modified and wanted[name] then
      table.insert(out.unsaved, { path = wanted[name], buf = buf })
    end
  end
  local args = { 'status', '--porcelain=v1', '-z', '--untracked-files=no', '--' }
  vim.list_extend(args, paths)
  local entries = vim.split(repo.git(args), '\0', { plain = true, trimempty = true })
  local i = 1
  while i <= #entries do
    local e = entries[i]
    table.insert(out.files, e:sub(4))
    -- a rename or copy has its old path as the next entry
    i = i + ((e:sub(1, 1) == 'R' or e:sub(1, 1) == 'C') and 2 or 1)
  end
  return out
end

-- Both names of a rename: the old one is a file of mine the merge takes away.
local function changed(old, new)
  return lines(repo.git({ 'diff', '--name-only', '--no-renames', old, new }))
end

--- The commit base would move to if `head` were merged into it without a work tree, and base's
--- commit now: `old`, `new`. A head that already has all of base is a fast-forward (`new` is head);
--- otherwise `git merge-tree` makes the tree. `commit` true also writes the merge commit
--- (`commit-tree`), else `new` is just the merged tree. A conflict is an error that names the files.
function M.tree_merge(base, head, commit)
  local old = vim.trim(repo.git({ 'rev-parse', '--verify', 'refs/heads/' .. base }))
  local head_sha = vim.trim(repo.git({ 'rev-parse', '--verify', head }))
  if vim.trim(repo.git({ 'merge-base', old, head_sha })) == old then
    return old, head_sha
  end
  local r = vim.system({ 'git', '-c', 'core.quotepath=false', 'merge-tree', '--write-tree', '--name-only', base, head },
    { cwd = repo.root(), text = true }):wait()
  if r.code ~= 0 and r.code ~= 1 then
    error('nvimos: git merge-tree: ' .. vim.trim(r.stderr ~= '' and r.stderr or r.stdout), 0)
  end
  local out = lines(r.stdout)
  if r.code == 1 then
    local files = {}
    for i = 2, #out do
      if out[i] == '' then
        break
      end
      table.insert(files, out[i])
    end
    error('nvimos: merge conflict in ' .. table.concat(files, ', ') .. ' (nothing changed)', 0)
  end
  if not commit then
    return old, vim.trim(out[1])
  end
  return old, vim.trim(repo.git({
    'commit-tree', vim.trim(out[1]), '-p', old, '-p', head_sha,
    '-m', ("Merge branch '%s' into %s"):format(head, base),
  }))
end

--- What finishing the merge of `head` into `base` would run into in the main checkout, read only:
--- { here, files, unsaved }. `here` is whether base is checked out here (only then does the folder
--- move); `files` the files the merge changes that have uncommitted changes; `unsaved` the buffers
--- with unsaved changes on such files, { path, buf }. With `path` the merge is the one in that merge
--- worktree, else the one without a work tree. Ops asks before Merge or Finish, to show the choices.
function M.check(base, head, path)
  if path == vim.NIL then
    path = nil
  end
  if not is_here(base) then
    return { here = false, files = {}, unsaved = {} }
  end
  local paths
  if path then
    local in_progress = pcall(repo.git, { 'rev-parse', '-q', '--verify', 'MERGE_HEAD' }, { cwd = path })
    paths = in_progress and lines(repo.git({ 'diff', '--cached', '--name-only', '--no-renames', 'HEAD' }, { cwd = path }))
      or lines(repo.git({ 'diff', '--name-only', '--no-renames', 'HEAD^1', 'HEAD' }, { cwd = path }))
  else
    local old, new = M.tree_merge(base, head, false)
    paths = changed(old, new)
  end
  local o = overlap(paths)
  return { here = true, files = o.files, unsaved = o.unsaved }
end

local HOWS = { refuse = true, stash = true, discard = true, behind = true }

-- Put back the committed text of `files` as of `old`: a file `old` lacks is removed.
local function discard(files, old)
  for _, f in ipairs(files) do
    if pcall(repo.git, { 'cat-file', '-e', old .. ':' .. f }) then
      repo.git({ 'restore', '--source=' .. old, '--staged', '--worktree', '--', f })
    else
      repo.git({ 'rm', '-q', '-f', '--', f })
    end
  end
end

--- Untracked files, ignored ones too, where a merge or checkout writes or removes `paths`, or a
--- folder of them.
function M.in_the_way(paths)
  if #paths == 0 then
    return {}
  end
  local specs = {}
  for _, f in ipairs(paths) do
    specs[f] = true
    local at = f:find('/', 1, true)
    while at do
      local dir = f:sub(1, at - 1)
      local st = vim.uv.fs_stat(vim.fs.joinpath(repo.root(), dir))
      if st and st.type == 'file' then
        specs[dir] = true
      end
      at = f:find('/', at + 1, true)
    end
  end
  -- Where the file system ignores case, my Notes.txt is the merge's notes.txt.
  local ignorecase = vim.trim(repo.git({ 'config', '--type=bool', '--default', 'false', '--get', 'core.ignorecase' }))
  local magic = ignorecase == 'true' and ':(icase,literal)' or ':(literal)'
  -- in batches: Windows limits a command line to 32,767 characters
  local out, args, length = {}, {}, 0
  local function list()
    if #args > 0 then
      local found = repo.git(vim.list_extend({ 'ls-files', '--others', '-z', '--' }, args))
      vim.list_extend(out, vim.split(found, '\0', { plain = true, trimempty = true }))
      args, length = {}, 0
    end
  end
  for _, spec in ipairs(vim.tbl_keys(specs)) do
    if length + #spec > 20000 then
      list()
    end
    table.insert(args, magic .. spec)
    length = length + #spec + #magic + 3
  end
  list()
  return out
end

--- Refuse a merge of `head` into `base` (checked out here, folder clean) that would write over an
--- untracked file: `git merge` does that to ignored files without a word.
function M.refuse_untracked(base, head)
  local out = repo.git({ 'merge-tree', '--write-tree', '--name-only', base, head }, { ok_codes = { 0, 1 } })
  local untracked = M.in_the_way(changed('refs/heads/' .. base, vim.trim(lines(out)[1])))
  if #untracked > 0 then
    error('nvimos: untracked files in the way of the merge: ' .. table.concat(untracked, ', '), 0)
  end
end

local function stash_top()
  return vim.trim(repo.git({ 'rev-parse', '-q', '--verify', 'refs/stash' }, { ok_codes = { 0, 1 } }))
end

-- Stash `files`; nil when there was nothing git could save (the top is then not ours).
local function stash_push(head, files)
  local before = stash_top()
  local args = { 'stash', 'push', '-q', '-m', 'ops: merge ' .. head, '--' }
  vim.list_extend(args, files)
  repo.git(args)
  local after = stash_top()
  return after ~= before and after or nil
end

-- A stash entry of everything uncommitted, with the folder left as it is.
local function snapshot(head)
  local sha = vim.trim(repo.git({ 'stash', 'create', 'ops: merge ' .. head }))
  if sha == '' then
    return nil
  end
  repo.git({ 'stash', 'store', '-q', '-m', 'ops: merge ' .. head, sha })
  return sha
end

local function drop(sha)
  if stash_top() == sha then
    repo.git({ 'stash', 'drop', '-q' })
  end
end

-- My edits back from the stash entry `sha`: popped, or, after a discard, the discarded files only.
-- False leaves the entry; a pop never writes over what is in the folder.
local function give_back(sha, discarded)
  if #discarded == 0 then
    return stash_top() == sha and (pcall(repo.git, { 'stash', 'pop', '-q', '--index' }))
  end
  return (pcall(function()
    for _, f in ipairs(discarded) do
      local mode, blob = repo.git({ 'ls-tree', sha .. '^2', '--', f }):match('^(%d+) %a+ (%x+)\t')
      if mode then
        repo.git({ 'update-index', '--add', '--cacheinfo', ('%s,%s,%s'):format(mode, blob, f) })
      else
        repo.git({ 'update-index', '--force-remove', '--', f })
      end
      if pcall(repo.git, { 'cat-file', '-e', sha .. ':' .. f }) then
        repo.git({ 'restore', '--source=' .. sha, '--worktree', '--', f })
      else
        vim.fn.delete(vim.fs.joinpath(repo.root(), f))
      end
    end
    drop(sha)
  end))
end

-- Move base, then the folder (`discard` names the files thrown away in between). A folder that
-- cannot follow puts base back (left moved, the old index would show as staged changes that undo
-- the merge) and gives my edits back from the stash entry `saved`, or says where they are.
local function follow(base, head, old, commit, thrown, saved)
  local moved = false
  local ok, err = pcall(function()
    move_base(base, commit, old, head)
    moved = true
    discard(thrown, old)
    repo.git({ 'read-tree', '-m', '-u', old, commit })
  end)
  if ok then
    return
  end
  local notes = { tostring(err) }
  if moved then
    local back = pcall(repo.git, { 'update-ref', '-m', ('nvimos: merge %s undone'):format(head), 'refs/heads/' .. base, old, commit })
    table.insert(notes, base .. (back and ' was put back' or ' could not be put back: it moved again'))
  end
  if saved and not give_back(saved, thrown) then
    table.insert(notes, ("your edits are in git stash ('ops: merge %s', %s); merged files may remain in the folder")
      :format(head, saved:sub(1, 9)))
  end
  error(table.concat(notes, '\n'), 0)
end

-- Reload the loaded buffers on `paths` from disk.
local function reload(paths)
  for _, p in ipairs(paths) do
    local buf = vim.fn.bufnr(vim.fs.joinpath(repo.root(), p))
    if buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
      vim.cmd.checktime(buf)
    end
  end
end

--- Move `base` (checked out here) from `old` to `commit` and bring the folder forward with it
--- (`read-tree -m -u`): only the files the merge changes are written, then their buffers reload.
--- A buffer with unsaved changes on such a file always refuses, naming the path and the buffer number.
--- Uncommitted changes in such files follow `how`:
--- - 'refuse' (or nil): nothing moves, the error names the files
--- - 'stash': they go into a stash (`ops: merge <head>`), the folder moves, the stash is applied on
---   top and dropped; when it does not apply cleanly the files get markers and the stash is kept
--- - 'discard': they are thrown away, then the folder moves
--- - 'behind': base moves, the folder stays where it was
--- `kept` names the merge worktree the commit waits in, for the refusals. Returns { commit, stash,
--- behind }: stash is nil, 'dropped' or 'kept'.
function M.forward(base, head, old, commit, how, kept)
  if how == nil or how == vim.NIL then
    how = 'refuse'
  end
  if not HOWS[how] then
    error('nvimos: unknown choice for the changed files: ' .. tostring(how), 0)
  end
  local where = kept and (' (the merge commit is kept in ' .. kept .. ')') or ''
  local paths = changed(old, commit)
  local o = overlap(paths)
  if #o.unsaved > 0 then
    local u = o.unsaved[1]
    error(('nvimos: %s (buffer %d) has unsaved changes, and the merge changes it; save or drop them first%s')
      :format(u.path, u.buf, where), 0)
  end
  local result = { commit = commit, behind = false }
  if #o.files > 0 and how == 'behind' then
    move_base(base, commit, old, head)
    result.behind = true
    return result
  end
  local untracked = M.in_the_way(paths)
  if #untracked > 0 then
    error('nvimos: untracked files in the way of the merge: ' .. table.concat(untracked, ', ') .. where, 0)
  end
  if #o.files > 0 and how == 'refuse' then
    error('nvimos: uncommitted changes in ' .. table.concat(o.files, ', ') .. where, 0)
  end
  local thrown = how == 'discard' and o.files or {}
  -- what I discard is kept in the stash too, until the folder has followed
  local saved
  if #o.files > 0 and how == 'stash' then
    saved = stash_push(head, o.files)
  elseif #thrown > 0 then
    saved = snapshot(head)
  end
  follow(base, head, old, commit, thrown, saved)
  if saved and #thrown > 0 then
    drop(saved)
  elseif saved then
    -- --index refuses a stash that conflicts; without it the files get markers and the stash stays
    if pcall(repo.git, { 'stash', 'apply', '-q', '--index' }) then
      repo.git({ 'stash', 'drop', '-q' })
      result.stash = 'dropped'
    else
      pcall(repo.git, { 'stash', 'apply', '-q' })
      result.stash = 'kept'
    end
  end
  reload(paths)
  return result
end

--- Complete the merge in the worktree: verify (no unmerged path, no marker in a staged file), commit,
--- then move `base` to the merge commit with update-ref, guarded by the commit the merge started
--- from. With base checked out here, the folder is brought forward (M.forward, `how` says what
--- happens to uncommitted changes in the merged files). The worktree is removed afterwards; a
--- refusal keeps it, and a retry reuses the merge commit. Returns the merge commit's sha when `how`
--- is not given, else M.forward's { commit, stash, behind }.
function M.finish(base, head, path, how)
  if how == vim.NIL then
    how = nil
  end
  local left = M.unmerged(path)
  if #left > 0 then
    error('nvimos: still unresolved: ' .. table.concat(left, ', '), 0)
  end
  for _, file in ipairs(vim.split(vim.trim(repo.git({ 'diff', '--cached', '--name-only' }, { cwd = path })), '\n', { plain = true, trimempty = true })) do
    for i, line in ipairs(vim.fn.readfile(vim.fs.joinpath(path, file))) do
      if is_marker(line) then
        error(('nvimos: %s has a conflict marker at line %d; nothing was committed'):format(file, i), 0)
      end
    end
  end
  -- a retry after a refused finish has the merge commit already: only commit a merge in progress.
  -- `old` is the commit the merge started from (the worktree's HEAD, or the merge commit's first
  -- parent), not where base is now: a base that moved meanwhile must refuse, not be overwritten.
  local old
  if pcall(repo.git, { 'rev-parse', '-q', '--verify', 'MERGE_HEAD' }, { cwd = path }) then
    old = vim.trim(repo.git({ 'rev-parse', 'HEAD' }, { cwd = path }))
    repo.git({ 'commit', '-q', '-m', ("Merge branch '%s' into %s"):format(head, base) }, { cwd = path })
  else
    old = vim.trim(repo.git({ 'rev-parse', 'HEAD^1' }, { cwd = path }))
  end
  local commit = vim.trim(repo.git({ 'rev-parse', 'HEAD' }, { cwd = path }))
  local result = { commit = commit, behind = false }
  if is_here(base) then
    result = M.forward(base, head, old, commit, how, path)
  else
    move_base(base, commit, old, head)
  end
  remove_worktree(path)
  if how == nil then
    return commit
  end
  return result
end

--- Rebase `head` onto `base` for a merge whose base moved meanwhile (TASK-143), without touching the
--- main checkout: in a worktree of its own (merge.<repo>.<branch>.rebase), detached at head, then
--- head moves with update-ref guarded by its old commit. A head checked out in the main checkout
--- is rebased there (git.rebase, which wants it clean); one checked out in another worktree refuses.
--- A conflict is undone and names the files. Returns the new head's sha, or 'up-to-date'.
function M.rebase(base, head)
  local current = vim.trim(repo.git({ 'branch', '--show-current' }))
  if current == head then
    return require('nvimos.git').rebase(base, head)
  end
  for _, line in ipairs(lines(repo.git({ 'worktree', 'list', '--porcelain' }))) do
    if line == 'branch refs/heads/' .. head then
      error(('nvimos: %s is checked out in another worktree; rebase it there'):format(head), 0)
    end
  end
  local old = vim.trim(repo.git({ 'rev-parse', '--verify', 'refs/heads/' .. head }))
  if vim.trim(repo.git({ 'rev-list', '--count', old .. '..' .. base })) == '0' then
    return 'up-to-date'
  end
  local path = M.path_for(head) .. '.rebase'
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  remove_worktree(path)
  repo.git({ 'worktree', 'add', '--detach', path, old })
  local cmd = { 'git' }
  vim.list_extend(cmd, M.own_rerere(path))
  vim.list_extend(cmd, { 'rebase', base })
  local r = vim.system(cmd, { cwd = path, text = true }):wait()
  if r.code ~= 0 then
    local files = M.unmerged(path)
    local note = M.replay_note(path)
    pcall(repo.git, { 'rebase', '--abort' }, { cwd = path })
    remove_worktree(path)
    if #files > 0 then
      error('nvimos: rebase conflict in ' .. table.concat(files, ', ') .. ' (rebase undone)' .. note, 0)
    end
    error('nvimos: git rebase: ' .. vim.trim(r.stderr ~= '' and r.stderr or r.stdout), 0)
  end
  local new = vim.trim(repo.git({ 'rev-parse', 'HEAD' }, { cwd = path }))
  remove_worktree(path)
  local moved = pcall(repo.git, { 'update-ref', '-m', ('nvimos: rebase %s onto %s'):format(head, base), 'refs/heads/' .. head, new, old })
  if not moved then
    error(('nvimos: %s moved during the rebase; nothing was saved'):format(head), 0)
  end
  return new
end

--- Show buffer `buf` in a new tab (`:tab sbuffer`): the unsaved buffer a merge refused on, so I can
--- save or drop its changes.
function M.open_buffer(buf)
  vim.cmd(('tab sbuffer %d'):format(buf))
end

--- Throw the merge away: `merge --abort` and remove the worktree.
function M.abort(path)
  pcall(repo.git, { 'merge', '--abort' }, { cwd = path })
  remove_worktree(path)
end

return M
