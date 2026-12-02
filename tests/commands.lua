-- Tests for the cell editing and run commands.
--
-- Usage:
--   nvim --headless --clean -l tests/commands.lua
--
-- The run tests need a python with jupyter_client and ipykernel: set
-- NEONOTEBOOK_PYTHON to it (default python3); they are skipped if it has none.
-- Results go to stderr; the exit code is the number of failures.

local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.rtp:prepend(root)
vim.o.swapfile = false
vim.o.shortmess = vim.o.shortmess .. 'F'
local python = os.getenv('NEONOTEBOOK_PYTHON') or 'python3'
local messages = {}
vim.notify = function(msg)
  messages[#messages + 1] = msg
end
local nn = require('neonotebook')
nn.setup({ kernel = { python = python } })

local json = require('neonotebook.json')
local failures = 0
local tmpdir = vim.fn.tempname()
vim.fn.mkdir(tmpdir, 'p')

local function log(msg)
  io.stderr:write(msg .. '\n')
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

local function lines()
  return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end

local function show()
  return '\n' .. table.concat(lines(), '\n')
end

local function goto_line(text)
  for i, l in ipairs(lines()) do
    if l == text then
      vim.api.nvim_win_set_cursor(0, { i, 0 })
      return
    end
  end
  error('line not found: ' .. text)
end

local function cursor()
  return vim.api.nvim_win_get_cursor(0)
end

local output_ns = require('neonotebook.outputs').namespace
local function output_rows()
  local rows = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, output_ns, 0, -1, { details = true })) do
    local first = m[4].virt_lines[1]
    rows[#rows + 1] = { m[2], first[2][1] }
  end
  return rows
end

local function wait_render()
  vim.wait(300, function() return false end)
end

-- Editing ---------------------------------------------------------------------

local nb = {
  cells = {
    { cell_type = 'markdown', id = 'md1', metadata = vim.empty_dict(), source = { '# Title' } },
    {
      cell_type = 'code', id = 'code1', execution_count = 1, metadata = vim.empty_dict(),
      outputs = { { output_type = 'stream', name = 'stdout', text = { 'one\n' } } },
      source = { 'print("one")' },
    },
    {
      cell_type = 'code', id = 'code2', execution_count = 2, metadata = vim.empty_dict(),
      outputs = { { output_type = 'stream', name = 'stdout', text = { 'two\n' } } },
      source = { 'print("two")' },
    },
  },
  metadata = { kernelspec = { display_name = 'Python 3', language = 'python', name = 'python3' } },
  nbformat = 4,
  nbformat_minor = 5,
}

local path = tmpdir .. '/edit.ipynb'
write(path, json.encode(nb) .. '\n')
open(path)
local original = lines()

goto_line('print("one")')
nn.add_cell_below('code')
check(vim.deep_equal(lines(), {
  '# %% [markdown]', '# # Title', '', '# %%', 'print("one")', '', '# %%', '', '', '# %%', 'print("two")',
}), 'add code below:' .. show())
check(vim.deep_equal(cursor(), { 8, 0 }), 'cursor in new code cell: ' .. vim.inspect(cursor()))

nn.add_cell_above('markdown')
check(vim.deep_equal(lines(), {
  '# %% [markdown]', '# # Title', '', '# %%', 'print("one")', '', '# %% [markdown]', '# ', '', '# %%', '', '',
  '# %%', 'print("two")',
}), 'add markdown above:' .. show())
check(vim.deep_equal(cursor(), { 8, 1 }), 'cursor in new markdown cell: ' .. vim.inspect(cursor()))

nn.delete_cell()
check(vim.deep_equal(lines(), {
  '# %% [markdown]', '# # Title', '', '# %%', 'print("one")', '', '# %%', '', '', '# %%', 'print("two")',
}), 'delete cell:' .. show())
check(vim.fn.getreg('"') == '# %% [markdown]\n# \n', 'deleted cell in register: ' .. vim.inspect(vim.fn.getreg('"')))
nn.delete_cell()
check(vim.deep_equal(lines(), original), 'delete second new cell:' .. show())

-- Deleting the last cell removes the separator above it.
goto_line('print("two")')
nn.delete_cell()
check(vim.deep_equal(lines(), { '# %% [markdown]', '# # Title', '', '# %%', 'print("one")' }), 'delete last:' .. show())
vim.cmd('silent undo')
check(vim.deep_equal(lines(), original), 'undo delete in one step:' .. show())

-- Moving keeps the outputs with their cells.
wait_render()
check(vim.deep_equal(output_rows(), { { 4, 'one' }, { 7, 'two' } }), 'outputs before move: ' .. vim.inspect(output_rows()))
goto_line('print("two")')
vim.api.nvim_win_set_cursor(0, { cursor()[1], 3 })
nn.move_cell_up()
check(vim.deep_equal(lines(), {
  '# %% [markdown]', '# # Title', '', '# %%', 'print("two")', '', '# %%', 'print("one")',
}), 'move up:' .. show())
check(vim.deep_equal(cursor(), { 5, 3 }), 'cursor follows moved cell: ' .. vim.inspect(cursor()))
wait_render()
local marks = vim.api.nvim_buf_get_extmarks(0, output_ns, 0, -1, { details = true })
local function mark_text(m)
  return m[4].virt_lines[1][2][1]
end
check(#marks == 2 and marks[1][2] == 4 and mark_text(marks[1]) == 'two'
  and marks[2][2] == 7 and mark_text(marks[2]) == 'one', 'outputs follow move: ' .. vim.inspect(marks))

nn.move_cell_up()
check(vim.deep_equal(lines(), {
  '# %%', 'print("two")', '', '# %% [markdown]', '# # Title', '', '# %%', 'print("one")',
}), 'move to top:' .. show())
nn.move_cell_up() -- no-op at the top
check(lines()[2] == 'print("two")', 'move up at top is a no-op')
nn.move_cell_down()
-- A script never closes an undo block by itself; a key press would.
vim.o.undolevels = vim.o.undolevels
nn.move_cell_down()
check(vim.deep_equal(lines(), {
  '# %% [markdown]', '# # Title', '', '# %%', 'print("one")', '', '# %%', 'print("two")',
}), 'move down twice:' .. show())
vim.cmd('silent undo')
check(lines()[5] == 'print("two")', 'undo a move in one step:' .. show())
vim.cmd('silent redo')

vim.cmd.write()
local saved = json.decode(read(path))
check(saved.cells[3].id == 'code2' and saved.cells[3].outputs[1].text[1] == 'two\n', 'moved cell saved with outputs')
check(read(path) == json.encode(nb) .. '\n', 'moving back and forth leaves the notebook unchanged')

-- Text above the first marker becomes its own cell when moved.
vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'x = 1', '' })
vim.api.nvim_win_set_cursor(0, { 1, 0 })
nn.move_cell_down()
check(vim.deep_equal(vim.list_slice(lines(), 1, 6), {
  '# %% [markdown]', '# # Title', '', '# %%', 'x = 1', '',
}), 'leading text moved as a cell:' .. show())

-- Empty buffer.
open(tmpdir .. '/empty.ipynb')
nn.add_cell_below('markdown')
check(vim.deep_equal(lines(), { '# %% [markdown]', '# ' }), 'add to empty buffer:' .. show())

log(failures == 0 and 'edit command tests: passed' or string.format('%d failure(s)', failures))

-- Running -------------------------------------------------------------------

local has_jupyter = vim.fn.executable(python) == 1
  and vim.system({ python, '-c', 'import jupyter_client, ipykernel' }):wait().code == 0
if not has_jupyter then
  log('run tests: skipped (' .. python .. ' has no jupyter_client/ipykernel; set NEONOTEBOOK_PYTHON)')
  vim.fn.delete(tmpdir, 'rf')
  os.exit(failures)
end

local kernel = require('neonotebook.kernel')
local run_path = tmpdir .. '/run.ipynb'
write(run_path, json.encode({
  cells = {
    { cell_type = 'code', id = 'a', execution_count = 9, metadata = vim.empty_dict(),
      outputs = { { output_type = 'stream', name = 'stdout', text = { 'stale\n' } } }, source = { 'x = 20' } },
    { cell_type = 'markdown', id = 'm', metadata = vim.empty_dict(), source = { 'text' } },
    { cell_type = 'code', id = 'b', execution_count = vim.NIL, metadata = vim.empty_dict(), outputs = {},
      source = { 'for i in range(3):\n', '    print(i)\n', 'x + 1' } },
    { cell_type = 'code', id = 'c', execution_count = vim.NIL, metadata = vim.empty_dict(), outputs = {},
      source = { 'raise ValueError("boom")' } },
    { cell_type = 'code', id = 'd', execution_count = vim.NIL, metadata = vim.empty_dict(), outputs = {},
      source = { 'print("not reached")' } },
  },
  metadata = { kernelspec = { display_name = 'Python 3', language = 'python', name = 'python3' } },
  nbformat = 4,
  nbformat_minor = 5,
}) .. '\n')
open(run_path)

local status_ns = vim.api.nvim_get_namespaces().neonotebook_status
local function busy()
  return #vim.api.nvim_buf_get_extmarks(0, status_ns, 0, -1, {}) > 0
end
local function wait_idle(ms)
  return vim.wait(ms or 30000, function() return not busy() end, 50)
end
local function saved_cells()
  vim.cmd.write()
  return json.decode(read(run_path)).cells
end

goto_line('# text')
nn.run_all()
check(busy(), 'cells are marked as queued/running')
check(wait_idle(60000), 'run all finished; messages: ' .. vim.inspect(messages))
local c = saved_cells()
check(c[1].execution_count == 1 and #c[1].outputs == 0, 'stale output cleared on run: ' .. vim.inspect(c[1]))
check(c[3].execution_count == 2, 'execution count of cell b: ' .. vim.inspect(c[3].execution_count))
check(vim.deep_equal(c[3].outputs[1], { output_type = 'stream', name = 'stdout', text = { '0\n', '1\n', '2\n' } }),
  'merged stream output: ' .. vim.inspect(c[3].outputs))
check(c[3].outputs[2] and c[3].outputs[2].output_type == 'execute_result'
  and c[3].outputs[2].data['text/plain'][1] == '21', 'execute result: ' .. vim.inspect(c[3].outputs[2]))
check(c[4].outputs[1] and c[4].outputs[1].output_type == 'error' and c[4].outputs[1].ename == 'ValueError',
  'error output: ' .. vim.inspect(c[4].outputs))
check(c[5].execution_count == vim.NIL and #c[5].outputs == 0, 'cells after an error are not run')
wait_render()
check(#output_rows() == 2, 'outputs rendered for b and c: ' .. vim.inspect(output_rows()))

-- Run above / run cell and below / run single new cell.
goto_line('raise ValueError("boom")')
nn.run_above()
wait_idle()
c = saved_cells()
check(c[1].execution_count == 4 and c[3].execution_count == 5 and c[4].execution_count == 3,
  'run above: ' .. vim.inspect({ c[1].execution_count, c[3].execution_count, c[4].execution_count }))

goto_line('print("not reached")')
vim.api.nvim_buf_set_lines(0, -1, -1, false, { '', '# %%', 'print("new", x)' })
nn.run_cell_and_below()
wait_idle()
c = saved_cells()
check(#c == 6 and c[5].outputs[1].text[1] == 'not reached\n', 'run cell and below: current cell')
check(c[6].outputs[1] and c[6].outputs[1].text[1] == 'new 20\n' and type(c[6].id) == 'string',
  'run cell and below: new cell gets outputs and an id: ' .. vim.inspect(c[6]))

goto_line('print("new", x)')
vim.api.nvim_set_current_line('print("edited", x)')
nn.run_cell()
wait_idle()
c = saved_cells()
check(c[6].source[1] == 'print("edited", x)' and c[6].outputs[1].text[1] == 'edited 20\n', 'run edited cell')

-- Interrupt.
vim.api.nvim_set_current_line('import time; time.sleep(60)')
nn.run_cell()
vim.wait(1000, function() return false end)
local t0 = vim.uv.now()
nn.interrupt_kernel()
check(wait_idle(10000) and vim.uv.now() - t0 < 10000, 'interrupt stops the cell')
c = saved_cells()
check(c[6].outputs[1] and c[6].outputs[1].ename == 'KeyboardInterrupt', 'interrupt output: ' .. vim.inspect(c[6].outputs))

-- Restart forgets state.
vim.api.nvim_set_current_line('print(x)')
nn.restart_kernel()
nn.run_cell()
wait_idle()
c = saved_cells()
check(c[6].outputs[1] and c[6].outputs[1].ename == 'NameError', 'restart clears state: ' .. vim.inspect(c[6].outputs))

nn.clear_all_outputs()
c = saved_cells()
local any = false
for _, cell in ipairs(c) do
  any = any or (cell.outputs and #cell.outputs > 0)
end
check(not any, 'clear all outputs')

nn.stop_kernel()
check(not kernel.is_running(vim.api.nvim_get_current_buf()), 'kernel stopped')

log(failures == 0 and 'run command tests: passed' or string.format('%d failure(s)', failures))
vim.fn.delete(tmpdir, 'rf')
os.exit(failures)
