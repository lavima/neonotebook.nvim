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
    local first = m[4].virt_lines[2] -- [1] is the header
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
  return m[4].virt_lines[2][2][1]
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

-- Header lines of the outputs, by 0-based row of the cell's last line.
local function headers()
  local result = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, output_ns, 0, -1, { details = true })) do
    local texts = {}
    for _, chunk in ipairs(m[4].virt_lines[1]) do
      texts[#texts + 1] = chunk[1]
    end
    result[#result + 1] = table.concat(texts)
  end
  return result
end
local function busy()
  return kernel.busy(vim.api.nvim_get_current_buf())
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
check(busy(), 'cells are queued')
wait_render()
check(headers()[1]:find('Queued', 1, true), 'cells are marked as queued: ' .. vim.inspect(headers()))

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
local h = headers()
check(#h == 3 and h[1]:match('^── ✓ %[1%] · %d+%.%ds · %d%d:%d%d:%d%d$')
  and h[2]:match('^╭─ ✓ %[2%] ') and h[3]:match('^╭─ ✗ %[3%] '),
  'headers after run all (a: no output, b: ok, c: error): ' .. vim.inspect(h))

-- Output window.
goto_line('x + 1')
local view_buf, view_win = nn.open_output()
check(view_buf and vim.api.nvim_get_current_win() == view_win, 'output window opened')
check(vim.deep_equal(vim.api.nvim_buf_get_lines(view_buf, 0, -1, false), { '0', '1', '2', '21' }),
  'output window content: ' .. vim.inspect(view_buf and vim.api.nvim_buf_get_lines(view_buf, 0, -1, false)))
check(vim.api.nvim_win_get_config(view_win).relative == 'editor', 'output window is a float')
vim.api.nvim_feedkeys('q', 'x', false)
check(not vim.api.nvim_win_is_valid(view_win) and not vim.api.nvim_buf_is_valid(view_buf), 'q closes the window')
view_buf = nn.open_output('split')
check(vim.api.nvim_win_get_config(0).relative == '' and vim.api.nvim_get_current_buf() == view_buf,
  'output window as a split')
vim.cmd.close()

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
local function running_header()
  for _, hd in ipairs(headers()) do
    if hd:find('Running', 1, true) then
      return hd
    end
  end
end
local before = running_header()
local mark_ids = vim.tbl_map(function(m) return m[1] end, vim.api.nvim_buf_get_extmarks(0, output_ns, 0, -1, {}))
vim.wait(300, function() return false end)
local after = running_header()
check(before and after and before ~= after, 'running header with a timer: ' .. tostring(before) .. ' / ' .. tostring(after))
check(vim.deep_equal(mark_ids, vim.tbl_map(function(m) return m[1] end,
  vim.api.nvim_buf_get_extmarks(0, output_ns, 0, -1, {}))), 'the timer updates the header in place')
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

-- Images: shown in the output window, saved with :NeonotebookSaveImage.
local png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='
vim.api.nvim_set_current_line(string.format(
  'from IPython.display import Image, display; import base64; print("before"); '
  .. 'display(Image(data=base64.b64decode("%s"))); print("after")', png))
nn.run_cell()
wait_idle()
view_buf = nn.open_output()
check(vim.deep_equal(vim.api.nvim_buf_get_lines(view_buf, 0, -1, false),
  { 'before', '[image/png]  s: save  o: open', 'after' }),
  'output window with image: ' .. vim.inspect(vim.api.nvim_buf_get_lines(view_buf, 0, -1, false)))
vim.cmd.close()
local image_file = tmpdir .. '/saved.png'
vim.cmd('NeonotebookSaveImage ' .. vim.fn.fnameescape(image_file))
check(vim.uv.fs_stat(image_file) and read(image_file) == vim.base64.decode(png), 'image saved')
local input_default
vim.ui.input = function(opts, on_confirm)
  input_default = opts.default
  on_confirm(tmpdir .. '/asked.png')
end
nn.save_image()
check(input_default and input_default:match('run%-.*%.png$') and vim.uv.fs_stat(tmpdir .. '/asked.png'),
  'save image asks for a path: ' .. tostring(input_default))

-- Timing in metadata.
nn.setup({ kernel = { python = python }, record_timing = true })
nn.run_cell()
wait_idle()
c = saved_cells()
local execution = c[6].metadata.execution
check(execution and execution['iopub.execute_input']:match('^%d+%-%d+%-%d+T%d+:%d+:%d+%.%d+Z$')
  and execution['shell.execute_reply'], 'timing recorded: ' .. vim.inspect(c[6].metadata))
nn.setup({ kernel = { python = python }, record_timing = false })

nn.clear_all_outputs()
c = saved_cells()
local any = false
for _, cell in ipairs(c) do
  any = any or (cell.outputs and #cell.outputs > 0)
end
check(not any, 'clear all outputs')
check(c[6].metadata.execution == nil, 'clearing outputs drops the timing')
wait_render()
check(#headers() == 0, 'no headers after clearing: ' .. vim.inspect(headers()))

nn.stop_kernel()
check(not kernel.is_running(vim.api.nvim_get_current_buf()), 'kernel stopped')

log(failures == 0 and 'run command tests: passed' or string.format('%d failure(s)', failures))
vim.fn.delete(tmpdir, 'rf')
os.exit(failures)
