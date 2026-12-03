-- Round-trip tests for neonotebook.nvim.
--
-- Usage:
--   nvim --headless --clean -l tests/roundtrip.lua [notebook.ipynb ...]
--
-- 1. Every given notebook is opened and saved unmodified; the saved file must be
--    byte-for-byte identical to the original.
-- 2. A synthetic notebook is edited (change, insert, move, retype, delete cells)
--    and the saved result is checked for preserved metadata and outputs.
--
-- Results go to stderr; the exit code is the number of failures.

local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
vim.o.swapfile = false
vim.o.shortmess = vim.o.shortmess .. 'F'
vim.notify = function() end
require('neonotebook').setup()

local json = require('neonotebook.json')
local failures = 0
local tmpdir = vim.fn.tempname()
vim.fn.mkdir(tmpdir, 'p')

-- Set NEONOTEBOOK_TEST_LOG=<file> to also write results to a file.
local logfile = os.getenv('NEONOTEBOOK_TEST_LOG') and io.open(os.getenv('NEONOTEBOOK_TEST_LOG'), 'w')
local function log(msg)
  io.stderr:write(msg .. '\n')
  if logfile then
    logfile:write(msg .. '\n')
    logfile:flush()
  end
end

local function check(cond, msg)
  if not cond then
    failures = failures + 1
    log('FAIL: ' .. msg)
  end
  return cond
end

local function read(path)
  local f = assert(io.open(path, 'rb'))
  local s = f:read('*a')
  f:close()
  return s
end

local function write(path, s)
  local f = assert(io.open(path, 'wb'))
  f:write(s)
  f:close()
end

local function open(path)
  vim.cmd('silent! %bwipeout!')
  vim.cmd.edit(vim.fn.fnameescape(path))
end

-- 1. Unmodified round trip --------------------------------------------------

local passed = 0
for i, src in ipairs(_G.arg) do
  local copy = string.format('%s/%d.ipynb', tmpdir, i)
  write(copy, read(src))
  open(copy)
  vim.cmd.write()
  if check(read(copy) == read(src), 'round trip changed ' .. src) then
    passed = passed + 1
  end
end
log(string.format('round trip: %d/%d notebooks unchanged', passed, #_G.arg))

-- 2. Edits ------------------------------------------------------------------

local nb = {
  cells = {
    { cell_type = 'markdown', id = 'md1', metadata = vim.empty_dict(), source = { '# Title\n', '\n', 'Text' } },
    {
      cell_type = 'code', id = 'code1', execution_count = 1, metadata = { tags = { 'keep' } },
      outputs = { { output_type = 'stream', name = 'stdout', text = { 'one\n' } } },
      source = { 'print("one")' },
    },
    {
      cell_type = 'code', id = 'code2', execution_count = 2, metadata = vim.empty_dict(),
      outputs = { { output_type = 'stream', name = 'stdout', text = { 'two\n' } } },
      source = 'print("two")\n',
    },
    { cell_type = 'code', id = 'code3', execution_count = vim.NIL, metadata = vim.empty_dict(), outputs = {}, source = {} },
    { cell_type = 'raw', id = 'raw1', metadata = vim.empty_dict(), source = { 'raw text' } },
  },
  metadata = { kernelspec = { display_name = 'Python 3', language = 'python', name = 'python3' } },
  nbformat = 4,
  nbformat_minor = 5,
}

local path = tmpdir .. '/edit.ipynb'
write(path, json.encode(nb) .. '\n')
open(path)
check(vim.bo.filetype == 'python', 'filetype should be python, got ' .. vim.bo.filetype)

local expected_lines = {
  '# %% [markdown]', '# # Title', '#', '# Text',
  '',
  '# %%', 'print("one")',
  '',
  '# %%', 'print("two")', '',
  '',
  '# %%',
  '',
  '# %% [raw]', '# raw text',
}
check(vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), expected_lines),
  'rendered buffer differs:\n' .. table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'))
check(not vim.bo.modified, 'buffer should not be modified after opening')

-- Outputs are virtual lines below the last line of their code cell.
local output_ns = require('neonotebook.outputs').namespace
local function output_marks()
  local result = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, output_ns, 0, -1, { details = true })) do
    local texts = {}
    for _, vl in ipairs(m[4].virt_lines) do
      local s = ''
      for _, chunk in ipairs(vl) do
        s = s .. chunk[1]
      end
      texts[#texts + 1] = s
    end
    result[#result + 1] = { row = m[2], lines = texts }
  end
  return result
end
check(vim.deep_equal(output_marks(), {
  { row = 6, lines = { '╭─ [1]', '│ one' } },
  { row = 10, lines = { '╭─ [2]', '│ two' } },
}), 'outputs after opening: ' .. vim.inspect(output_marks()))
check(vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), expected_lines), 'outputs must not change the text')
vim.cmd('silent! undo')
check(vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), expected_lines), 'undo should not remove content')

local function find(line)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if l == line then
      return i
    end
  end
  error('line not found: ' .. line)
end

-- Edit code1's source.
local r = find('print("one")')
vim.api.nvim_buf_set_lines(0, r - 1, r, false, { 'print("ONE")' })
-- Move code2 (marker + body + separator) to the end by deleting and re-adding it.
r = find('print("two")')
vim.api.nvim_buf_set_lines(0, r - 2, r + 2, false, {})
vim.api.nvim_buf_set_lines(0, -1, -1, false, { '', '# %%', 'print("two")', '' })
-- Turn the empty code cell into markdown.
r = find('# %%')
local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
for i = r + 1, #lines do
  if lines[i] == '# %%' then
    r = i
    break
  end
end
-- Edit in place, as a user would (`A [markdown]<CR># new *markdown*`).
vim.api.nvim_buf_set_text(0, r - 1, 4, r - 1, 4, { ' [markdown]', '# new *markdown*' })
-- Delete the raw cell.
r = find('# %% [raw]')
vim.api.nvim_buf_set_lines(0, r - 2, r + 1, false, {})
-- Insert a brand new cell at the top.
vim.api.nvim_buf_set_lines(0, 0, 0, false, { '# %%', 'import os', '' })

-- Outputs follow their cells after the edits (code1 is now at row 9, the moved
-- code2 cell at the end).
vim.wait(500, function() return false end)
local marks = output_marks()
local last = vim.api.nvim_buf_line_count(0) - 1
check(#marks == 2 and marks[1].row == 9 and marks[1].lines[2] == '│ one'
  and marks[2].row == last and marks[2].lines[2] == '│ two',
  'outputs after edits: ' .. vim.inspect(marks) .. '\n' .. table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'))

vim.cmd.write()
check(not vim.bo.modified, 'buffer should not be modified after writing')

local saved = json.decode(read(path))
local cells = saved.cells
check(#cells == 5, 'expected 5 cells, got ' .. #cells)
local by_id = {}
for _, cell in ipairs(cells) do
  by_id[cell.id or ''] = cell
end

check(cells[1].cell_type == 'code' and type(cells[1].id) == 'string' and #cells[1].id == 8, 'new cell should get an id')
check(vim.deep_equal(cells[1].source, { 'import os' }), 'new cell source')
check(cells[1].execution_count == vim.NIL and #cells[1].outputs == 0, 'new cell has no outputs')

check(cells[2].id == 'md1' and vim.deep_equal(cells[2].source, { '# Title\n', '\n', 'Text' }), 'markdown cell kept')

local c1 = by_id.code1
check(c1 and vim.deep_equal(c1.source, { 'print("ONE")' }), 'code1 source updated')
check(c1 and c1.outputs[1].text[1] == 'one\n' and c1.execution_count == 1, 'code1 outputs kept after edit')
check(c1 and c1.metadata.tags[1] == 'keep', 'code1 metadata kept')

local c3 = by_id.code3
check(c3 and c3.cell_type == 'markdown' and c3.outputs == nil and c3.execution_count == nil, 'code3 became markdown')
check(c3 and vim.deep_equal(c3.source, { 'new *markdown*' }), 'code3 markdown source')

local c2 = cells[5]
check(c2.id == 'code2' and c2.source == 'print("two")\n', 'moved cell matched by content, source form kept')
check(c2.outputs[1].text[1] == 'two\n', 'moved cell kept outputs')
check(by_id.raw1 == nil, 'deleted cell removed')

-- Saving again without changes must not change the file.
local before = read(path)
vim.cmd.write()
check(read(path) == before, 'second save changed the file')

-- A new, non-existent notebook.
local fresh = tmpdir .. '/new.ipynb'
open(fresh)
vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'x = 1' })
vim.cmd.write()
local created = json.decode(read(fresh))
check(#created.cells == 1 and created.cells[1].source[1] == 'x = 1', 'text without a marker becomes a code cell')
check(created.nbformat == 4 and created.metadata.kernelspec.name == 'python3', 'new notebook metadata')

log(failures == 0 and 'edit tests: passed' or string.format('%d failure(s)', failures))
vim.fn.delete(tmpdir, 'rf')
os.exit(failures)
