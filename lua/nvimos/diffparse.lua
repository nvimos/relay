-- Parse `git diff` output into files and hunks. Each line carries its old and new line numbers,
-- so a GUI can jump from any diff line to the file.
local M = {}

local function num(s, default)
  if s == nil or s == '' then
    return default
  end
  return tonumber(s)
end

-- Unquote a git C string. Returns the decoded bytes and the index just after
-- the closing quote, or nil if the quote does not close. Octal is a raw byte,
-- so a UTF-8 path stays a UTF-8 path.
local function unquote_c(s)
  if s:sub(1, 1) ~= '"' then
    return nil
  end
  local bytes = {}
  local i = 2
  local n = #s
  while i <= n do
    local c = s:sub(i, i)
    if c == '"' then
      return table.concat(bytes), i + 1
    end
    if c == '\\' and i < n then
      local e = s:sub(i + 1, i + 1)
      local named = {
        ['\\'] = '\\',
        ['"'] = '"',
        n = '\n',
        t = '\t',
        r = '\r',
        a = '\a',
        b = '\b',
        v = '\v',
        f = '\f',
      }
      local mapped = named[e]
      if mapped then
        bytes[#bytes + 1] = mapped
        i = i + 2
      elseif e:match('[0-7]') then
        local oct = s:sub(i + 1, i + 3):match('^[0-7][0-7]?[0-7]?')
        bytes[#bytes + 1] = string.char(tonumber(oct, 8))
        i = i + 1 + #oct
      else
        bytes[#bytes + 1] = e
        i = i + 2
      end
    else
      bytes[#bytes + 1] = c
      i = i + 1
    end
  end
  return nil
end

local function side_path(token, prefix)
  if token:sub(1, #prefix) == prefix then
    return token:sub(#prefix + 1)
  end
  return token
end

-- The two paths of a `diff --git` line. An unquoted line splits on the first
-- ` b/`, as the old match did. A quoted token is a C string around `a/path`.
local function header_paths(line)
  local rest = line:sub(12)
  if rest:sub(1, 1) == '"' then
    local first, first_end = unquote_c(rest)
    if not first or rest:sub(first_end, first_end) ~= ' ' then
      return nil
    end
    local second_rest = rest:sub(first_end + 1)
    local second
    if second_rest:sub(1, 1) == '"' then
      second = unquote_c(second_rest)
      if not second then
        return nil
      end
    else
      second = second_rest
    end
    return side_path(first, 'a/'), side_path(second, 'b/')
  end
  if rest:sub(1, 2) ~= 'a/' then
    return nil
  end
  local quoted_second = rest:find(' "', 1, true)
  local plain_second = rest:find(' b/', 1, true)
  if quoted_second and (not plain_second or quoted_second < plain_second) then
    local second = unquote_c(rest:sub(quoted_second + 1))
    if not second then
      return nil
    end
    return rest:sub(3, quoted_second - 1), side_path(second, 'b/')
  end
  if not plain_second then
    return nil
  end
  return rest:sub(3, plain_second - 1), rest:sub(plain_second + 3)
end

-- `rename from` / `rename to` have no a/ or b/ prefix. Nil if a quote does not
-- close, so a failed unquote does not wipe the header path.
local function plain_or_unquoted(rest)
  if rest:sub(1, 1) == '"' then
    return unquote_c(rest)
  end
  return rest
end

-- Path after `--- ` or `+++ `. Nil when it is not a path or the quote fails,
-- so it cannot replace a path already taken from the header.
local function minus_plus_path(rest)
  if rest:sub(1, 1) == '"' then
    local value = unquote_c(rest)
    if not value then
      return nil
    end
    if value:sub(1, 2) == 'a/' or value:sub(1, 2) == 'b/' then
      return value:sub(3)
    end
    return value
  end
  if rest:sub(1, 2) ~= 'a/' and rest:sub(1, 2) ~= 'b/' then
    return nil
  end
  local tab = rest:find('\t', 1, true)
  if tab then
    rest = rest:sub(1, tab - 1)
  end
  return rest:sub(3)
end

--- Parse unified diff text. keep_raw: keep each file's header lines and each hunk's raw lines
--- (`_header`, `_raw`), needed to build patches for git apply.
function M.parse(text, keep_raw)
  local files = {}
  local file, hunk
  local old_n, new_n = 0, 0
  for _, l in ipairs(vim.split(text, '\n', { plain = true })) do
    if l:sub(1, 11) == 'diff --git ' then
      local a, b = header_paths(l)
      file = {
        path = b,
        old_path = a,
        status = 'modified',
        binary = false,
        additions = 0,
        deletions = 0,
        hunks = {},
        _header = { l },
      }
      files[#files + 1] = file
      hunk = nil
    elseif file and l:sub(1, 3) == '@@ ' then
      local os_, oc, ns, nc, sec = l:match('^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@ ?(.*)$')
      hunk = {
        header = l,
        old_start = num(os_, 0),
        old_count = num(oc, 1),
        new_start = num(ns, 0),
        new_count = num(nc, 1),
        section = sec or '',
        lines = {},
        _raw = { l },
      }
      old_n, new_n = hunk.old_start, hunk.new_start
      file.hunks[#file.hunks + 1] = hunk
    elseif file and not hunk then
      file._header[#file._header + 1] = l
      if l:match('^new file mode') then
        file.status = 'added'
      elseif l:match('^deleted file mode') then
        file.status = 'deleted'
      elseif l:match('^rename from ') then
        local p = plain_or_unquoted(l:sub(13))
        if p then
          file.old_path = p
          file.status = 'renamed'
        end
      elseif l:match('^rename to ') then
        local p = plain_or_unquoted(l:sub(11))
        if p then
          file.path = p
        end
      elseif l:match('^Binary files ') or l:match('^GIT binary patch') then
        file.binary = true
      elseif l == '--- /dev/null' or l:sub(1, 14) == '--- /dev/null\t' then
        file.status = 'added'
      elseif l == '+++ /dev/null' or l:sub(1, 14) == '+++ /dev/null\t' then
        file.status = 'deleted'
      elseif l:sub(1, 4) == '--- ' then
        local p = minus_plus_path(l:sub(5))
        if p then
          file.old_path = p
        end
      elseif l:sub(1, 4) == '+++ ' then
        local p = minus_plus_path(l:sub(5))
        if p then
          file.path = p
        end
      end
    elseif hunk then
      local c = l:sub(1, 1)
      local t = l:sub(2)
      if c == ' ' then
        hunk.lines[#hunk.lines + 1] = { kind = 'context', text = t, old = old_n, new = new_n }
        old_n, new_n = old_n + 1, new_n + 1
      elseif c == '-' then
        hunk.lines[#hunk.lines + 1] = { kind = 'del', text = t, old = old_n }
        old_n = old_n + 1
        file.deletions = file.deletions + 1
      elseif c == '+' then
        hunk.lines[#hunk.lines + 1] = { kind = 'add', text = t, new = new_n }
        new_n = new_n + 1
        file.additions = file.additions + 1
      elseif c == '\\' then
        local last = hunk.lines[#hunk.lines]
        if last then
          last.no_eol = true
        end
      else
        goto continue
      end
      hunk._raw[#hunk._raw + 1] = l
    end
    ::continue::
  end
  if not keep_raw then
    for _, f in ipairs(files) do
      f._header = nil
      for _, hk in ipairs(f.hunks) do
        hk._raw = nil
      end
    end
  end
  return files
end

return M
