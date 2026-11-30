local h = require('helpers')

-- A repo with a tiny planning layout.
local function plan_repo()
  local d = h.repo()
  h.write(d .. '/backlog/tasks/task-1 - first.md', { '---', 'id: TASK-1', 'status: To Do', '---', '', '- [ ] step' })
  h.write(d .. '/openspec/changes/1-first/proposal.md', { '# 1. first', '', 'Status: To Do (backlog TASK-1)' })
  h.write(d .. '/openspec/changes/1-first/tasks.md', { '# Tasks', '', '## 1. Build', '', '- [ ] 1.1 do it' })
  return d
end

local function F(n, fn, ...)
  return n:lua("return require('nvimos.files')." .. fn .. '(...)', ...)
end

return {
  {
    'files: list walks the given dirs, sorted, relative paths',
    function()
      local d = plan_repo()
      local n = h.nvim({ cwd = d })
      local paths = {}
      for _, f in ipairs(F(n, 'list', { 'backlog', 'openspec', 'legacy' })) do
        paths[#paths + 1] = f.path
      end
      h.eq({
        'backlog/tasks/task-1 - first.md',
        'openspec/changes/1-first/proposal.md',
        'openspec/changes/1-first/tasks.md',
      }, paths)
    end,
  },
  {
    'files: read prefers an open buffer with unsaved edits',
    function()
      local d = plan_repo()
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'edit openspec/changes/1-first/tasks.md')
      n:request('nvim_buf_set_lines', 0, 4, 5, false, { '- [x] 1.1 do it' })
      local r = F(n, 'read', { 'openspec/changes/1-first/tasks.md', 'backlog/tasks/task-1 - first.md', 'nope.md' })
      h.eq({ true, '- [x] 1.1 do it' }, { r[1].buffer, r[1].lines[5] })
      h.eq({ false, 'id: TASK-1' }, { r[2].buffer, r[2].lines[2] })
      h.eq(false, r[3].exists)
    end,
  },
  {
    'files: set_lines edits through a buffer and writes; expect guards stale edits',
    function()
      local d = plan_repo()
      local n = h.nvim({ cwd = d })
      local p = 'backlog/tasks/task-1 - first.md'
      F(n, 'set_lines', p, {
        { first = 2, last = 3, lines = { 'status: In Progress' }, expect = { 'status: To Do' } },
        { first = 5, last = 6, lines = { '- [x] step' } },
      })
      h.eq({ '---', 'id: TASK-1', 'status: In Progress', '---', '', '- [x] step' }, vim.fn.readfile(d .. '/' .. p))
      local ok, err = pcall(F, n, 'set_lines', p, { { first = 2, last = 3, lines = { 'status: Done' }, expect = { 'status: To Do' } } })
      h.ok(not ok and tostring(err):find('changed since'), tostring(err))
      h.eq('status: In Progress', vim.fn.readfile(d .. '/' .. p)[3])
      h.eq(0, #vim.tbl_filter(function(b)
        return b ~= ''
      end, vim.tbl_map(function(b)
        return n:request('nvim_buf_get_name', b):find('task%-1') and 'x' or ''
      end, n:request('nvim_list_bufs'))))
    end,
  },
  {
    'files: set_lines refuses a buffer with unsaved changes',
    function()
      local d = plan_repo()
      local n = h.nvim({ cwd = d })
      local p = 'backlog/tasks/task-1 - first.md'
      n:request('nvim_command', 'edit ' .. vim.fn.fnameescape(p))
      n:request('nvim_buf_set_lines', 0, 0, 0, false, { 'unsaved' })
      local ok, err = pcall(F, n, 'set_lines', p, { { first = 0, last = 0, lines = { 'x' } } })
      h.ok(not ok and tostring(err):find('unsaved'), tostring(err))
    end,
  },
  {
    'files: move archives a change folder; create refuses to overwrite',
    function()
      local d = plan_repo()
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'edit openspec/changes/1-first/proposal.md')
      F(n, 'move', 'openspec/changes/1-first', 'openspec/changes/archive/2026-11-10-1-first')
      h.eq(1, vim.fn.filereadable(d .. '/openspec/changes/archive/2026-11-10-1-first/proposal.md'))
      h.eq(0, vim.fn.isdirectory(d .. '/openspec/changes/1-first'))
      F(n, 'create', 'backlog/tasks/task-2 - new.md', { '---', 'id: TASK-2', '---' })
      h.eq('id: TASK-2', vim.fn.readfile(d .. '/backlog/tasks/task-2 - new.md')[2])
      h.eq(false, (pcall(F, n, 'create', 'backlog/tasks/task-2 - new.md', { 'x' })))
    end,
  },
  {
    'files: cli runs only openspec and backlog, and reports a missing tool',
    function()
      local d = plan_repo()
      local n = h.nvim({ cwd = d })
      h.eq(false, (pcall(F, n, 'cli', 'git', { 'status' })))
      local r = F(n, 'cli', 'openspec', { 'list', '--json' })
      h.ok(type(r.code) == 'number', vim.inspect(r))
    end,
  },
  {
    'files: an edit under openspec/ outside Neovim sends a git hint with why=files',
    function()
      local d = plan_repo()
      local n = h.nvim({ cwd = d })
      n:attach({ 'git' })
      h.write(d .. '/openspec/changes/1-first/design.md', { '# design' })
      local ev = n:wait_for(function(e)
        return e.reason == 'changed' and vim.tbl_contains(e.why, 'files')
      end, 4000)
      h.ok(ev, vim.inspect(n:events('git')))
      h.ok(vim.tbl_contains(ev.paths, 'openspec/changes/1-first/design.md'), vim.inspect(ev.paths))
    end,
  },
  {
    'files: reading 300 files is quick (no git call per file)',
    function()
      local d = h.repo()
      local paths = {}
      for i = 1, 300 do
        local p = ('backlog/tasks/task-%d - t.md'):format(i)
        h.write(d .. '/' .. p, { '---', 'id: TASK-' .. i, '---' })
        paths[#paths + 1] = p
      end
      local n = h.nvim({ cwd = d })
      local t0 = vim.uv.hrtime()
      local r = F(n, 'read', paths)
      local ms = (vim.uv.hrtime() - t0) / 1e6
      h.eq(300, #r)
      h.ok(ms < 2000, ('took %d ms'):format(ms))
    end,
  },
  {
    'files: read_bytes returns exact bytes, including CR, and nil when missing',
    function()
      local d = h.repo()
      local text = 'keep\r\n'
      local fd = assert(vim.uv.fs_open(d .. '/a.txt', 'w', 438))
      assert(vim.uv.fs_write(fd, text, 0))
      vim.uv.fs_close(fd)
      local n = h.nvim({ cwd = d })
      local bytes = F(n, 'read_bytes', 'a.txt')
      local want = {}
      for i = 1, #text do
        want[i] = text:byte(i)
      end
      h.eq(want, bytes)
      local missing = F(n, 'read_bytes', 'no-such-file')
      h.ok(missing == nil or missing == vim.NIL, vim.inspect(missing))
    end,
  },
  {
    'files: write_bytes writes exact bytes and reloads an unmodified buffer',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'edit a.txt')
      local text = 'new\r\n'
      local bytes = {}
      for i = 1, #text do
        bytes[i] = text:byte(i)
      end
      F(n, 'write_bytes', 'a.txt', bytes)
      local fd = assert(vim.uv.fs_open(d .. '/a.txt', 'r', 438))
      local got = assert(vim.uv.fs_read(fd, #text, 0))
      vim.uv.fs_close(fd)
      h.eq(text, got)
      local line = n:lua("return vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]:gsub('\\r', '')")
      h.eq('new', line)
      h.eq(false, n:lua('return vim.bo[0].modified'))
    end,
  },
  {
    'files: write_bytes refuses a buffer with unsaved changes and does not write',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'edit a.txt')
      n:request('nvim_buf_set_lines', 0, 0, 0, false, { 'unsaved' })
      local ok, err = pcall(F, n, 'write_bytes', 'a.txt', { string.byte('x') })
      h.ok(not ok and tostring(err):find('unsaved'), tostring(err))
      h.eq('one', vim.fn.readfile(d .. '/a.txt')[1])
    end,
  },
  {
    'files: delete_file removes the file and wipes its buffer; missing is fine',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'edit a.txt')
      local buf = n:request('nvim_get_current_buf')
      h.eq(true, F(n, 'delete_file', 'a.txt'))
      h.eq(nil, vim.uv.fs_stat(d .. '/a.txt'))
      h.eq(false, n:request('nvim_buf_is_loaded', buf))
      h.eq(true, F(n, 'delete_file', 'no-such-file'))
    end,
  },
  {
    'files: path_exists is true for a file or a directory, false when missing',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      h.eq(true, F(n, 'path_exists', 'a.txt'))
      h.eq(false, F(n, 'path_exists', 'missing.txt'))
      vim.fn.mkdir(d .. '/openspec/changes/archive/already', 'p')
      h.eq(true, F(n, 'path_exists', 'openspec/changes/archive/already'))
    end,
  },
  {
    'files: write_bytes lands in the .nvimos planning folder, not the repo root',
    function()
      local plan = h.tmpdir()
      local code = h.repo()
      h.write(code .. '/.nvimos', { 'tracking = ' .. plan, 'project = frontend' })
      local decoy = code .. '/openspec/specs/sidebar/spec.md'
      h.write(decoy, { 'decoy' })
      local n = h.nvim({ cwd = code })
      F(n, 'write_bytes', 'openspec/specs/sidebar/spec.md', { string.byte('p'), string.byte('l'), string.byte('a'), string.byte('n') })
      h.eq('plan', vim.fn.readfile(plan .. '/openspec/specs/sidebar/spec.md')[1])
      h.eq('decoy', vim.fn.readfile(decoy)[1])
    end,
  },
}
