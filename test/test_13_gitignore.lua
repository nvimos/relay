local h = require('helpers')

local function G(n, fn, ...)
  return n:lua("return require('nvimos.gitignore')." .. fn .. '(...)', ...)
end

local function ref(path)
  return { path = path, exclude = false }
end

local function excluded()
  return { path = '', exclude = true }
end

-- Write exact bytes (helpers.write adds a final newline through writefile).
local function put(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local fd = assert(vim.uv.fs_open(path, 'w', 438))
  assert(vim.uv.fs_write(fd, text, 0))
  vim.uv.fs_close(fd)
end

local function is_nil(v)
  return v == nil or v == vim.NIL
end

local function paths(files)
  local out = {}
  for _, f in ipairs(files) do
    out[#out + 1] = f.exclude and '<exclude>' or f.path
  end
  return out
end

return {
  {
    'gitignore: discovery puts the project file first, tracked nested files after it',
    function()
      local d = h.repo()
      h.write(d .. '/.gitignore', { 'build/' })
      h.write(d .. '/lib/.gitignore', { '/gen/' })
      h.write(d .. '/web/.gitignore', { 'dist/' })
      h.git(d, 'add', 'lib/.gitignore', 'web/.gitignore')
      local n = h.nvim({ cwd = d })
      local r = G(n, 'load')
      h.eq({ '.gitignore', 'lib/.gitignore', 'web/.gitignore' }, paths(r.files))
      h.eq('.gitignore', r.selected.path)
      h.eq('build/\n', r.text)
    end,
  },
  {
    'gitignore: a selected file is read, and added when discovery missed it',
    function()
      local d = h.repo()
      h.write(d .. '/.gitignore', { 'build/' })
      h.write(d .. '/lib/.gitignore', { '/gen/' })
      h.git(d, 'add', 'lib/.gitignore')
      local n = h.nvim({ cwd = d })
      local r = G(n, 'load', ref('lib/.gitignore'))
      h.eq('lib/.gitignore', r.selected.path)
      h.eq('/gen/\n', r.text)
      -- untracked and outside the tracked/project list: still offered and read
      h.write(d .. '/vendor/.gitignore', { 'cache/' })
      r = G(n, 'load', ref('vendor/.gitignore'))
      h.eq({ '.gitignore', 'lib/.gitignore', 'vendor/.gitignore' }, paths(r.files))
      h.eq('cache/\n', r.text)
    end,
  },
  {
    'gitignore: no file at all gives an empty list and no selection',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      local r = G(n, 'load')
      h.eq({}, paths(r.files))
      h.ok(is_nil(r.selected), vim.inspect(r.selected))
      h.ok(is_nil(r.text), vim.inspect(r.text))
    end,
  },
  {
    'gitignore: untracked returns the nested files only, not the project one',
    function()
      local d = h.repo()
      h.write(d .. '/.gitignore', { 'build/' })
      h.write(d .. '/lib/.gitignore', { '/gen/' })
      h.write(d .. '/web/.gitignore', { 'dist/' })
      h.git(d, 'add', 'lib/.gitignore')
      local n = h.nvim({ cwd = d })
      h.eq({ 'web/.gitignore' }, paths(G(n, 'untracked')))
    end,
  },
  {
    'gitignore: read returns the exact bytes, CRLF and a missing final newline included',
    function()
      local d = h.repo()
      put(d .. '/.gitignore', 'build/\r\n*.log')
      local n = h.nvim({ cwd = d })
      h.eq('build/\r\n*.log', G(n, 'read', ref('.gitignore')))
      h.eq('', G(n, 'read', ref('nope/.gitignore')))
    end,
  },
  {
    'gitignore: append grows the # Purrage section once, duplicates reported',
    function()
      local d = h.repo()
      put(d .. '/.gitignore', 'build/\r\n*.log')
      local n = h.nvim({ cwd = d })
      local answers = G(n, 'append', ref('.gitignore'), { '/a.md', '*.log', '/b.md', '/a.md' })
      h.eq({ 'added', 'duplicate', 'added', 'duplicate' }, answers)
      h.eq('build/\r\n*.log\r\n# Purrage\r\n/a.md\r\n/b.md', G(n, 'read', ref('.gitignore')))
    end,
  },
  {
    'gitignore: append creates a file with the header when it is not there',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      h.eq({ 'added' }, G(n, 'append', ref('lib/.gitignore'), { '/gen/' }))
      h.eq('# Purrage\n/gen/\n', G(n, 'read', ref('lib/.gitignore')))
    end,
  },
  {
    'gitignore: replace refuses a changed line and can remove one',
    function()
      local d = h.repo()
      put(d .. '/.gitignore', '/a\n/b\n/c\n')
      local n = h.nvim({ cwd = d })
      h.eq(false, G(n, 'replace', ref('.gitignore'), 2, '/gone', '/x'))
      h.eq('/a\n/b\n/c\n', G(n, 'read', ref('.gitignore')))
      h.eq(true, G(n, 'replace', ref('.gitignore'), 2, '/b', '/b2'))
      h.eq('/a\n/b2\n/c\n', G(n, 'read', ref('.gitignore')))
      h.eq(true, n:lua("local a = ...; return require('nvimos.gitignore').replace(a, 1, '/a', vim.NIL)", ref('.gitignore')))
      h.eq('/b2\n/c\n', G(n, 'read', ref('.gitignore')))
    end,
  },
  {
    'gitignore: insert keeps CRLF and a missing final newline, and validates the number',
    function()
      local d = h.repo()
      put(d .. '/.gitignore', '/a\r\n/b')
      local n = h.nvim({ cwd = d })
      h.eq(true, G(n, 'insert', ref('.gitignore'), 2, '/mid'))
      h.eq('/a\r\n/mid\r\n/b', G(n, 'read', ref('.gitignore')))
      -- at the end of a file without a final newline: still without one
      h.eq(true, G(n, 'insert', ref('.gitignore'), 4, '/last'))
      h.eq('/a\r\n/mid\r\n/b\r\n/last', G(n, 'read', ref('.gitignore')))
      -- in front of everything
      h.eq(true, G(n, 'insert', ref('.gitignore'), 1, '/first'))
      h.eq('/first\r\n/a\r\n/mid\r\n/b\r\n/last', G(n, 'read', ref('.gitignore')))
      local ok, err = pcall(G, n, 'insert', ref('.gitignore'), 99, 'x')
      h.ok(not ok and tostring(err):find('no line'), tostring(err))
      h.eq(true, G(n, 'insert', ref('new/.gitignore'), 1, '/x'))
      h.eq('/x\n', G(n, 'read', ref('new/.gitignore')))
    end,
  },
  {
    'gitignore: create makes a file with the header and never overwrites',
    function()
      local d = h.repo()
      put(d .. '/.gitignore', 'mine\n')
      local n = h.nvim({ cwd = d })
      h.eq(true, G(n, 'create', ref('lib/.gitignore')))
      h.eq('# Purrage\n', G(n, 'read', ref('lib/.gitignore')))
      h.eq(true, G(n, 'create', ref('.gitignore')))
      h.eq('mine\n', G(n, 'read', ref('.gitignore')))
    end,
  },
  {
    'gitignore: the exclude target is resolved by git and is not a repo path',
    function()
      local d = h.repo()
      h.write(d .. '/a.log', { 'x' })
      local n = h.nvim({ cwd = d })
      h.eq(true, G(n, 'create', excluded()))
      h.eq({ 'added' }, G(n, 'append', excluded(), { '*.log' }))
      local text = G(n, 'read', excluded())
      h.ok(text:find('*.log', 1, true) ~= nil, text)
      local exclude = vim.fn.readfile(d .. '/.git/info/exclude')
      local found = false
      for _, line in ipairs(exclude) do
        found = found or line == '*.log'
      end
      h.ok(found, vim.inspect(exclude))
      -- and no .gitignore was created for it
      h.eq(0, vim.fn.filereadable(d .. '/.gitignore'))
      -- git honours the rule
      local match = h.git(d, 'check-ignore', '-v', '--no-index', 'a.log')
      h.ok(match:find('*.log', 1, true) ~= nil, match)
    end,
  },
  {
    'gitignore: absolute and climbing paths are refused',
    function()
      local d = h.repo()
      local n = h.nvim({ cwd = d })
      local ok, err = pcall(G, n, 'read', ref('C:/elsewhere/.gitignore'))
      h.ok(not ok and tostring(err):find('repo%-relative'), tostring(err))
      ok, err = pcall(G, n, 'read', ref('../outside/.gitignore'))
      h.ok(not ok and tostring(err):find('leave the repo'), tostring(err))
    end,
  },
  {
    'gitignore: a write reloads an open unmodified buffer and leaves a modified one alone',
    function()
      local d = h.repo()
      h.write(d .. '/.gitignore', { '/a' })
      local n = h.nvim({ cwd = d })
      n:request('nvim_command', 'edit .gitignore')
      G(n, 'append', ref('.gitignore'), { '/b' })
      local lines = n:request('nvim_buf_get_lines', 0, 0, -1, false)
      h.eq({ '/a', '# Purrage', '/b' }, lines)

      n:request('nvim_buf_set_lines', 0, 0, 0, false, { '/unsaved' })
      G(n, 'append', ref('.gitignore'), { '/c' })
      lines = n:request('nvim_buf_get_lines', 0, 0, -1, false)
      h.eq('/unsaved', lines[1])
      h.ok(vim.fn.readfile(d .. '/.gitignore')[4] == '/c', vim.inspect(vim.fn.readfile(d .. '/.gitignore')))
    end,
  },
}
