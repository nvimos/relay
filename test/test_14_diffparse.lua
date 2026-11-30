local h = require('helpers')

package.path = h.root .. '/lua/?.lua;' .. package.path
local diffparse = require('nvimos.diffparse')

local function cafe()
  return 'caf' .. string.char(0xc3, 0xa9) .. '.txt'
end

return {
  {
    'diffparse: a quoted header with a space keeps the real path',
    function()
      local text = table.concat({
        'diff --git "a/notes/Q3 plan.md" "b/notes/Q3 plan.md"',
        '--- "a/notes/Q3 plan.md"',
        '+++ "b/notes/Q3 plan.md"',
        '@@ -1 +1 @@',
        '-a',
        '+b',
      }, '\n')
      local f = diffparse.parse(text)[1]
      h.eq('notes/Q3 plan.md', f.path)
      h.eq('notes/Q3 plan.md', f.old_path)
      h.eq(1, f.additions)
    end,
  },
  {
    'diffparse: a quoted octal escape is the real utf-8 path',
    function()
      local text = 'diff --git "a/caf\\303\\251.txt" "b/caf\\303\\251.txt"\n'
        .. '--- "a/caf\\303\\251.txt"\n'
        .. '+++ "b/caf\\303\\251.txt"\n'
        .. '@@ -1 +1 @@\n'
        .. '-a\n'
        .. '+b\n'
      local f = diffparse.parse(text)[1]
      h.eq(cafe(), f.path)
      h.eq(cafe(), f.old_path)
    end,
  },
  {
    'diffparse: an unquoted header with a space parses as before',
    function()
      local text = table.concat({
        'diff --git a/dir/my file.txt b/dir/my file.txt',
        '--- a/dir/my file.txt',
        '+++ b/dir/my file.txt',
        '@@ -1 +1 @@',
        '-a',
        '+b',
      }, '\n')
      local f = diffparse.parse(text)[1]
      h.eq('dir/my file.txt', f.path)
      h.eq('dir/my file.txt', f.old_path)
    end,
  },
  {
    'diffparse: keep_raw keeps the quoted header bytes',
    function()
      local header = 'diff --git "a/notes/Q3 plan.md" "b/notes/Q3 plan.md"'
      local f = diffparse.parse(header .. '\n', true)[1]
      h.eq(header, f._header[1])
      h.eq('notes/Q3 plan.md', f.path)
    end,
  },
}
