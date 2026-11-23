-- Ignore files for the GUI's Ignore panes: list, read, append, replace, insert and create.
--
-- The client names a file with a reference: { path = 'dir/.gitignore', exclude = false } for a
-- repo-relative .gitignore, or { exclude = true } for the repository's own info/exclude (which git
-- resolves, so a worktree or submodule lands on the right file). No absolute path crosses the wire.
-- Text is returned and written exactly, line endings and a missing final newline included. After a
-- write, an open buffer of the file without unsaved changes is reloaded, like :checktime for it.
local repo = require('nvimos.repo')
local api = vim.api

local M = {}

local HEADER = '# Purrage'

local function split_lines(text)
  local lines = {}
  local start = 1
  while start <= #text do
    local nl = text:find('\n', start, true)
    if not nl then
      lines[#lines + 1] = { text = text:sub(start), eol = '' }
      break
    end
    local crlf = nl > start and text:sub(nl - 1, nl - 1) == '\r'
    lines[#lines + 1] = {
      text = text:sub(start, crlf and nl - 2 or nl - 1),
      eol = crlf and '\r\n' or '\n',
    }
    start = nl + 1
  end
  return lines
end

local function join_lines(lines)
  local out = {}
  for _, l in ipairs(lines) do
    out[#out + 1] = l.text .. l.eol
  end
  return table.concat(out)
end

local function is_rule(text)
  local t = vim.trim(text)
  return t ~= '' and not t:match('^#')
end

local function keep_final_newline(lines, existing, eol)
  for i = 1, #lines - 1 do
    if lines[i].eol == '' then
      lines[i] = { text = lines[i].text, eol = eol }
    end
  end
  local last = lines[#lines]
  local had_newline = existing:sub(-1) == '\n'
  if had_newline and last.eol == '' then
    lines[#lines] = { text = last.text, eol = eol }
  end
  if not had_newline and last.eol ~= '' then
    lines[#lines] = { text = last.text, eol = '' }
  end
end

-- Add one rule to the `# Purrage` section; nil when the rule is already anywhere in the file.
local function append_to_section(existing, pattern)
  local lines = split_lines(existing)
  for _, l in ipairs(lines) do
    if vim.trim(l.text) == pattern then
      return nil
    end
  end
  local eol = existing:find('\r\n', 1, true) and '\r\n' or '\n'
  if existing == '' then
    return HEADER .. eol .. pattern .. eol
  end

  local header
  for i, l in ipairs(lines) do
    if vim.trim(l.text) == HEADER then
      header = i
      break
    end
  end
  if not header then
    lines[#lines + 1] = { text = HEADER, eol = eol }
    lines[#lines + 1] = { text = pattern, eol = eol }
  else
    local at = header + 1
    while at <= #lines and is_rule(lines[at].text) do
      at = at + 1
    end
    table.insert(lines, at, { text = pattern, eol = eol })
  end
  keep_final_newline(lines, existing, eol)
  return join_lines(lines)
end

-- Replace line `number` (1-based), or remove it when `replacement` is nil; nil when it is no
-- longer `expected`.
local function replace_line(text, number, expected, replacement)
  local lines = split_lines(text)
  if number < 1 or number > #lines or lines[number].text ~= expected then
    return nil
  end
  if replacement == nil then
    table.remove(lines, number)
  else
    lines[number] = { text = replacement, eol = lines[number].eol }
  end
  return join_lines(lines)
end

-- Insert a line at `number` (1-based), keeping line endings and the final newline.
local function insert_line(text, number, line)
  local lines = split_lines(text)
  if number < 1 or number > #lines + 1 then
    return nil
  end
  local eol = text:find('\r\n', 1, true) and '\r\n' or '\n'
  if #lines == 0 then
    return line .. eol
  end
  if number == #lines + 1 and lines[#lines].eol == '' then
    lines[#lines] = { text = lines[#lines].text, eol = eol }
    lines[#lines + 1] = { text = line, eol = '' }
  else
    table.insert(lines, number, { text = line, eol = eol })
  end
  return join_lines(lines)
end

-- A repo-relative path, refused when it is absolute or climbs out of the repo.
local function rel_path(p)
  if type(p) ~= 'string' or p == '' then
    error('nvimos: empty ignore file path', 0)
  end
  if p:match('^%a:') or p:sub(1, 1) == '/' or p:sub(1, 1) == '\\' then
    error('nvimos: ignore paths are repo-relative: ' .. p, 0)
  end
  p = p:gsub('\\', '/')
  for part in p:gmatch('[^/]+') do
    if part == '..' then
      error('nvimos: ignore paths cannot leave the repo: ' .. p, 0)
    end
  end
  return p
end

-- The absolute info/exclude path of this repo.
local function exclude_path()
  local out = vim.trim(repo.git({ 'rev-parse', '--git-path', 'info/exclude' }))
  if out == '' then
    out = '.git/info/exclude'
  end
  if out:match('^%a:/') or out:sub(1, 1) == '/' then
    return vim.fs.normalize(out)
  end
  return vim.fs.normalize(vim.fs.joinpath(repo.root(), out))
end

-- The absolute path a reference names.
local function resolve(ref)
  if type(ref) ~= 'table' then
    error('nvimos: bad ignore file reference', 0)
  end
  if ref.exclude then
    return exclude_path()
  end
  local root = repo.root()
  local rel = rel_path(ref.path)
  local full = vim.fs.normalize(vim.fs.joinpath(root, rel))
  local prefix = root:lower() .. '/'
  if full:lower():sub(1, #prefix) ~= prefix then
    error('nvimos: ignore path is outside the repo: ' .. rel, 0)
  end
  return full
end

-- The exact bytes of a file; '' when it does not exist.
local function read_text(full)
  local st = vim.uv.fs_stat(full)
  if not st then
    return ''
  end
  if st.type ~= 'file' then
    error('nvimos: not a file: ' .. full, 0)
  end
  if st.size == 0 then
    return ''
  end
  local fd = vim.uv.fs_open(full, 'r', 438)
  if not fd then
    error('nvimos: cannot read ' .. full, 0)
  end
  local data = vim.uv.fs_read(fd, st.size, 0)
  vim.uv.fs_close(fd)
  if not data then
    error('nvimos: cannot read ' .. full, 0)
  end
  return data
end

local function write_text(full, text)
  vim.fn.mkdir(vim.fs.dirname(full), 'p')
  local fd = vim.uv.fs_open(full, 'w', 438)
  if not fd then
    error('nvimos: cannot write ' .. full, 0)
  end
  local ok, res, err = pcall(vim.uv.fs_write, fd, text, 0)
  vim.uv.fs_close(fd)
  if not ok or res == nil then
    error('nvimos: cannot write ' .. full .. ': ' .. tostring(ok and err or res), 0)
  end
end

-- Reload an open buffer of the file when it has no unsaved changes; leave a modified one alone.
local function reload(full)
  local want = vim.fs.normalize(full):lower()
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and not vim.bo[buf].modified then
      if vim.fs.normalize(api.nvim_buf_get_name(buf)):lower() == want then
        api.nvim_buf_call(buf, function()
          vim.cmd('silent edit!')
        end)
      end
    end
  end
end

local function split_paths(text)
  return vim.split(text, '\n', { plain = true, trimempty = true })
end

-- The listed paths that still exist, sorted.
local function existing(paths)
  local root = repo.root()
  local found = {}
  for _, p in ipairs(paths) do
    if p ~= '' and vim.fn.filereadable(vim.fs.joinpath(root, p)) == 1 then
      found[#found + 1] = p
    end
  end
  table.sort(found)
  return found
end

--- The first Ignore-panes load: tracked .gitignore files plus the project .gitignore when it
--- exists (project first, then path order), and the text of `selected` (else the project file,
--- else the first). Returns { files, selected, text }.
function M.load(selected)
  if selected == vim.NIL then
    selected = nil
  end
  local root = repo.root()
  local tracked = existing(split_paths(repo.git({ 'ls-files', '--cached', '--', ':(glob)**/.gitignore' })))

  local files = {}
  local seen = {}
  if vim.fn.filereadable(vim.fs.joinpath(root, '.gitignore')) == 1 then
    files[#files + 1] = { path = '.gitignore', exclude = false }
    seen['.gitignore'] = true
  end

  local rest = {}
  local rest_seen = {}
  for _, p in ipairs(tracked) do
    if not seen[p] and not rest_seen[p] then
      rest[#rest + 1] = { path = p, exclude = false }
      rest_seen[p] = true
    end
  end

  local chosen
  if selected then
    if selected.exclude then
      chosen = { path = '', exclude = true }
    else
      local p = rel_path(selected.path)
      chosen = { path = p, exclude = false }
      if not seen[p] and not rest_seen[p] then
        rest[#rest + 1] = chosen
        rest_seen[p] = true
      end
    end
  end

  table.sort(rest, function(a, b)
    return a.path < b.path
  end)
  vim.list_extend(files, rest)
  if chosen and chosen.exclude then
    files[#files + 1] = chosen
  end
  chosen = chosen or files[1]

  local text = vim.NIL
  if chosen then
    text = read_text(resolve(chosen))
  end
  return { files = files, selected = chosen or vim.NIL, text = text }
end

--- The untracked, not-ignored nested .gitignore files; the project file is not here.
function M.untracked()
  local listed = split_paths(repo.git({ 'ls-files', '--others', '--exclude-standard', '--', ':(glob)**/.gitignore' }))
  local refs = {}
  for _, p in ipairs(existing(listed)) do
    if p ~= '.gitignore' then
      refs[#refs + 1] = { path = p, exclude = false }
    end
  end
  return refs
end

--- A file's exact text; '' when it does not exist.
function M.read(ref)
  return read_text(resolve(ref))
end

--- Add rules to the `# Purrage` section, one read and one write. Returns one answer per pattern:
--- 'added' or 'duplicate'.
function M.append(ref, patterns)
  local full = resolve(ref)
  local existing_text = read_text(full)
  local text = existing_text
  local answers = {}
  for _, pattern in ipairs(patterns or {}) do
    local next_text = append_to_section(text, pattern)
    answers[#answers + 1] = next_text and 'added' or 'duplicate'
    if next_text then
      text = next_text
    end
  end
  if text ~= existing_text then
    write_text(full, text)
    reload(full)
  end
  return answers
end

--- Replace line `number` (1-based), or remove it when `replacement` is nil. False, and nothing
--- written, when the line is no longer `expected`.
function M.replace(ref, number, expected, replacement)
  if replacement == vim.NIL then
    replacement = nil
  end
  local full = resolve(ref)
  local next_text = replace_line(read_text(full), number, expected, replacement)
  if next_text == nil then
    return false
  end
  write_text(full, next_text)
  reload(full)
  return true
end

--- Insert `text` as line `number` (1-based), keeping line endings and the final newline.
function M.insert(ref, number, text)
  local full = resolve(ref)
  local next_text = insert_line(read_text(full), number, text)
  if next_text == nil then
    error(('nvimos: no line %d in %s'):format(number, ref.path or 'the exclude file'), 0)
  end
  write_text(full, next_text)
  reload(full)
  return true
end

--- Create the file with the `# Purrage` section when it is not there.
function M.create(ref)
  local full = resolve(ref)
  if vim.uv.fs_stat(full) then
    return true
  end
  write_text(full, HEADER .. '\n')
  return true
end

return M
