local json = require('neonotebook.json')
local convert = require('neonotebook.convert')
local outputs = require('neonotebook.outputs')
local cells = require('neonotebook.cells')
local kernel = require('neonotebook.kernel')
local view = require('neonotebook.view')

local M = {}

local ns = vim.api.nvim_create_namespace('neonotebook')

M.config = {
  -- Store when each cell ran in its metadata ("execution" timestamps, as
  -- JupyterLab's recordTiming does), so the duration shows after reopening.
  record_timing = false,
}

-- Per-buffer state: { nb = <decoded notebook>, marks = { [extmark_id] = cell } }
-- A nil entry means the buffer is not a notebook we manage.
local state = {}

-- When a save replaces a cell object by an updated copy, outputs of a run that
-- is still going must go to the copy: successor[old] = new.
local successor = setmetatable({}, { __mode = 'k' })

local function live(cell)
  while successor[cell] do
    cell = successor[cell]
  end
  return cell
end

-- Run status of cells run in this session, shown in the output header:
-- run_info[cell] = { status, started, duration, finished } (see outputs.lua).
local run_info = setmetatable({}, { __mode = 'k' })

-- Timing stored in a cell's metadata.execution (JupyterLab's recordTiming),
-- as run info. Cached per metadata table.
local timing_cache = setmetatable({}, { __mode = 'k' })

local utc_offset = os.time() - os.time(os.date('!*t'))

-- Seconds since the epoch for an ISO 8601 UTC time ("2024-01-31T12:00:00.123Z").
local function parse_time(value)
  if type(value) ~= 'string' then
    return nil
  end
  local y, mo, d, h, mi, sec = value:match('^(%d+)-(%d+)-(%d+)T(%d+):(%d+):([%d.]+)')
  if not y then
    return nil
  end
  local whole = os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = 0, isdst = false })
  return whole + utc_offset + tonumber(sec)
end

local function format_time(t)
  local ms = math.floor((t % 1) * 1000)
  return os.date('!%Y-%m-%dT%H:%M:%S', math.floor(t)) .. string.format('.%03dZ', ms)
end

local function metadata_timing(cell)
  local metadata = cell.metadata
  if type(metadata) ~= 'table' or type(metadata.execution) ~= 'table' then
    return nil
  end
  local cached = timing_cache[metadata]
  if cached == nil then
    local execution = metadata.execution
    local started = parse_time(execution['iopub.execute_input'])
    local finished = parse_time(execution['shell.execute_reply'])
    cached = false
    if started and finished and finished >= started then
      cached = { duration = finished - started, finished = math.floor(finished) }
    end
    timing_cache[metadata] = cached
  end
  return cached or nil
end

local function cell_info(cell)
  return run_info[cell] or metadata_timing(cell)
end

local function notify(msg, level)
  vim.notify('neonotebook: ' .. msg, level or vim.log.levels.INFO)
end

local function new_notebook()
  return {
    cells = {},
    metadata = {
      kernelspec = { display_name = 'Python 3', language = 'python', name = 'python3' },
      language_info = { name = 'python' },
    },
    nbformat = 4,
    nbformat_minor = 5,
  }
end

local function notebook_language(nb)
  local metadata = nb.metadata or {}
  local language = (metadata.kernelspec and metadata.kernelspec.language)
    or (metadata.language_info and metadata.language_info.name)
  return type(language) == 'string' and language:lower() or 'python'
end

local function uses_ids(nb)
  return (nb.nbformat or 4) > 4 or (nb.nbformat_minor or 0) >= 5
end

-- Ids of all cells known for the buffer.
local function taken_ids(buf)
  local s = state[buf]
  local taken = {}
  local function add(cell)
    if type(cell.id) == 'string' then
      taken[cell.id] = true
    end
  end
  for _, cell in ipairs(s and s.nb and s.nb.cells or {}) do
    add(cell)
  end
  for _, cell in pairs(s and s.marks or {}) do
    add(cell)
  end
  return taken
end

local function random_id(taken)
  local id
  repeat
    id = string.format('%08x', math.random(0, 0xffffffff))
  until not taken[id]
  taken[id] = true
  return id
end

-- Place one extmark per cell on its marker line. Extmarks follow the text as it
-- is edited, which lets us map cells back to their original metadata/outputs.
local function place_marks(buf, nb, rows)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local marks = {}
  for i, cell in ipairs(nb.cells) do
    if rows[i] then
      local id = vim.api.nvim_buf_set_extmark(buf, ns, rows[i], 0, { invalidate = true })
      marks[id] = cell
    end
  end
  state[buf] = { nb = nb, marks = marks }
end

-- Find the original cell whose extmark sits on the given marker row.
local function cell_at_row(buf, row, used)
  local marks = state[buf] and state[buf].marks or {}
  local extmarks = vim.api.nvim_buf_get_extmarks(buf, ns, { row, 0 }, { row, -1 }, { details = true })
  for _, extmark in ipairs(extmarks) do
    local cell = marks[extmark[1]]
    if cell and not extmark[4].invalid and not used[cell] then
      return cell
    end
  end
end

-- Shape a cell to match its (possibly changed) type.
local function set_cell_type(cell, cell_type)
  cell.cell_type = cell_type
  if cell_type == 'code' then
    cell.attachments = nil
    if cell.outputs == nil then
      cell.outputs = {}
    end
    if cell.execution_count == nil then
      cell.execution_count = vim.NIL
    end
  else
    cell.outputs = nil
    cell.execution_count = nil
  end
end

-- Match parsed buffer cells to the original notebook cells. Returns a table
-- mapping parsed cell index -> original cell (or nothing for new cells).
local function match_cells(buf, parsed)
  local s = state[buf]
  local original = s and s.nb and s.nb.cells or {}
  local used = {}
  local matches = {}
  for i, p in ipairs(parsed) do
    if p.row then
      matches[i] = cell_at_row(buf, p.row, used)
      if matches[i] then
        used[matches[i]] = true
      end
    end
  end
  -- Cells without an extmark (e.g. a cell cut and pasted elsewhere) are matched
  -- to an unused original cell with identical content, to keep their outputs.
  for i, p in ipairs(parsed) do
    if not matches[i] then
      for _, cell in ipairs(original) do
        if not used[cell] and cell.cell_type == p.cell_type and convert.source_text(cell) == p.text then
          matches[i], used[cell] = cell, true
          break
        end
      end
    end
  end
  return matches
end

-- Build the notebook to save from the buffer contents. Cells whose type and
-- source are unchanged are kept exactly as they were. Also returns the list of
-- { original, copy } pairs for the cells that were changed.
local function buffer_to_notebook(buf)
  local s = state[buf]
  local nb = vim.tbl_extend('force', {}, s and s.nb or new_notebook())
  local original = s and s.nb.cells or {}
  local parsed = convert.lines_to_cells(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  local matches = match_cells(buf, parsed)

  local taken = taken_ids(buf)
  local use_ids = uses_ids(nb)

  local cells = {}
  local copies = {}
  for i, p in ipairs(parsed) do
    local orig = matches[i]
    local cell
    if orig and orig.cell_type == p.cell_type and convert.source_text(orig) == p.text then
      cell = orig
    else
      -- Shallow copy: only top-level fields are replaced, never mutated.
      cell = orig and vim.tbl_extend('force', {}, orig) or { metadata = vim.empty_dict() }
      if orig then
        copies[#copies + 1] = { orig, cell }
      end
      if use_ids and cell.id == nil then
        cell.id = random_id(taken)
      end
      cell.source = convert.source_list(p.text)
      set_cell_type(cell, p.cell_type)
    end
    cells[i] = cell
  end
  nb.cells = cells
  return nb, copies
end

-- Show the outputs of the original code cells below their (current) text.
local function render_outputs(buf, force)
  local s = state[buf]
  if not s or s.raw then
    return
  end
  local parsed = convert.lines_to_cells(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  local matches = match_cells(buf, parsed)
  local entries = {}
  for i, p in ipairs(parsed) do
    local cell = matches[i]
    if cell and p.cell_type == 'code' and cell.cell_type == 'code' then
      local info = cell_info(cell)
      if outputs.has_display(cell, info) then
        entries[#entries + 1] = { cell = cell, last_row = p.last_row, info = info }
      end
    end
  end
  outputs.render(buf, entries, force)
  view.refresh(buf)
end

local function attach_outputs(buf)
  local group = vim.api.nvim_create_augroup('neonotebook_buffer', { clear = false })
  vim.api.nvim_clear_autocmds({ group = group, buffer = buf })
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
    group = group,
    buffer = buf,
    callback = function()
      outputs.schedule(buf, function()
        render_outputs(buf)
      end)
    end,
  })
  vim.api.nvim_create_autocmd('CursorMoved', {
    group = group,
    buffer = buf,
    callback = function()
      -- Keep the outputs of the last cell in view when at the end of the buffer.
      outputs.reveal_end(buf, vim.api.nvim_get_current_win())
    end,
  })
  vim.api.nvim_create_autocmd('BufWinEnter', {
    group = group,
    buffer = buf,
    callback = function()
      -- Images belong to a window: redraw them for the new one.
      vim.schedule(function()
        render_outputs(buf, true)
      end)
    end,
  })
  render_outputs(buf, true)
end

local function write_file(path, content)
  local file, err = io.open(path, 'wb')
  if not file then
    error(err)
  end
  file:write(content)
  file:close()
end

local function read_notebook(buf, path)
  local nb
  local file = io.open(path, 'rb')
  if file then
    local text = file:read('*a')
    file:close()
    local ok, decoded = pcall(json.decode, text)
    if not ok or type(decoded) ~= 'table' or type(decoded.cells) ~= 'table' then
      -- Not a notebook we understand: show the raw text and save it untouched.
      notify('could not parse ' .. path .. ' as a notebook, opening as JSON', vim.log.levels.WARN)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, '\n', { plain = true }))
      outputs.detach(buf)
      state[buf] = { raw = true }
      vim.bo[buf].filetype = 'json'
      return
    end
    nb = decoded
  else
    nb = new_notebook()
  end

  local lines, rows = convert.cells_to_lines(nb.cells)

  -- Load the content without leaving it on the undo stack.
  local undolevels = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].undolevels = undolevels

  place_marks(buf, nb, rows)
  vim.bo[buf].modified = false
  vim.bo[buf].filetype = notebook_language(nb)
  attach_outputs(buf)
  -- Lets users set buffer-local keymaps for notebooks.
  vim.api.nvim_exec_autocmds('User', { pattern = 'NeonotebookAttach', data = { buf = buf } })
end

local function write_notebook(buf, path)
  local s = state[buf]
  local own_file = vim.fn.fnamemodify(path, ':p') == vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ':p')
  if s and s.raw then
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    write_file(path, table.concat(lines, '\n') .. (vim.bo[buf].eol and '\n' or ''))
  else
    local nb, copies = buffer_to_notebook(buf)
    write_file(path, json.encode(nb) .. '\n')
    if own_file then
      for _, pair in ipairs(copies) do
        successor[pair[1]] = pair[2]
        run_info[pair[2]] = run_info[pair[2]] or run_info[pair[1]]
      end
      -- The saved notebook is the new baseline: re-anchor the marks to its cells.
      local parsed = convert.lines_to_cells(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      local rows = {}
      for i, p in ipairs(parsed) do
        rows[i] = p.row
      end
      place_marks(buf, nb, rows)
      render_outputs(buf)
    end
  end
  if own_file then
    vim.bo[buf].modified = false
  end
  notify(string.format('"%s" written', vim.fn.fnamemodify(path, ':~:.')))
end

-- Running cells ---------------------------------------------------------------

local function notebook_buffer()
  local buf = vim.api.nvim_get_current_buf()
  local s = state[buf]
  if not s or s.raw then
    notify('not a notebook buffer', vim.log.levels.WARN)
    return nil
  end
  return buf, s
end

-- Redraw outputs at most every 50 ms while a cell produces output.
local function request_render(buf)
  local s = state[buf]
  if not s or s.render_pending then
    return
  end
  s.render_pending = true
  vim.defer_fn(function()
    if state[buf] == s then
      s.render_pending = false
      render_outputs(buf)
    end
  end, 50)
end

local function joined(value)
  return type(value) == 'table' and table.concat(value) or (value or '')
end

-- Consecutive stream outputs of the same name are merged, as Jupyter does;
-- text overwritten by a carriage return (progress bars) is dropped.
local function append_output(list, output)
  local last = list[#list]
  if output.output_type == 'stream' and last and last.output_type == 'stream' and last.name == output.name then
    local text = joined(last.text) .. joined(output.text)
    if text:find('\r', 1, true) then
      text = text:gsub('[^\n]*\r([^\r\n])', '%1')
    end
    local lines = {}
    for line in text:gmatch('[^\n]*\n?') do
      if line ~= '' then
        lines[#lines + 1] = line
      end
    end
    list[#list] = { output_type = 'stream', name = output.name, text = lines }
  else
    list[#list + 1] = output
  end
end

-- The notebook cell for a parsed code cell; a cell that is new since the
-- notebook was loaded or saved gets an object anchored to its marker now.
local function cell_for(buf, p, match)
  if match then
    if match.cell_type ~= 'code' then
      set_cell_type(match, 'code')
    end
    return match
  end
  local s = state[buf]
  local cell = {
    cell_type = 'code',
    execution_count = vim.NIL,
    metadata = vim.empty_dict(),
    outputs = {},
    source = convert.source_list(p.text),
  }
  if uses_ids(s.nb) then
    cell.id = random_id(taken_ids(buf))
  end
  local id = vim.api.nvim_buf_set_extmark(buf, ns, p.row, 0, { invalidate = true })
  s.marks[id] = cell
  return cell
end

local function queue_cell(buf, cell, p)
  local nb = state[buf].nb
  local previous = run_info[cell]
  local started_at, started
  run_info[cell] = { status = 'queued' }
  request_render(buf)
  local clear_on_output = false
  local function update(fn, modifies)
    if not vim.api.nvim_buf_is_valid(buf) or not state[buf] then
      return
    end
    fn(live(cell))
    if modifies ~= false then
      vim.bo[buf].modified = true
    end
    request_render(buf)
  end
  local path = vim.api.nvim_buf_get_name(buf)
  local ok = kernel.execute(buf, p.text, {
    kernel_name = nb.metadata and nb.metadata.kernelspec and nb.metadata.kernelspec.name or 'python3',
    cwd = path ~= '' and vim.fn.fnamemodify(path, ':p:h') or nil,
    on_start = function()
      started = vim.uv.hrtime()
      local sec, usec = vim.uv.gettimeofday()
      started_at = sec + usec / 1e6
      update(function(c)
        c.outputs = {}
        c.execution_count = vim.NIL
        run_info[c] = { status = 'running', started = started }
      end)
    end,
    on_output = function(output)
      update(function(c)
        local list = clear_on_output and {} or vim.list_extend({}, c.outputs or {})
        clear_on_output = false
        append_output(list, output)
        c.outputs = list
      end)
    end,
    on_clear = function(wait)
      if wait then
        clear_on_output = true
      else
        update(function(c)
          c.outputs = {}
        end)
      end
    end,
    on_done = function(status, count)
      if not started then
        -- Never ran (the queue was aborted): back to how it was.
        update(function(c)
          run_info[c] = previous
        end, false)
        return
      end
      local duration = (vim.uv.hrtime() - started) / 1e9
      update(function(c)
        if count then
          c.execution_count = count
        end
        run_info[c] = { status = status, duration = duration, finished = os.time() }
        if M.config.record_timing and status ~= 'dead' then
          local start_time = started_at
          local execution = type(c.metadata) == 'table' and type(c.metadata.execution) == 'table'
            and c.metadata.execution or {}
          execution = vim.tbl_extend('force', {}, execution, {
            ['iopub.execute_input'] = format_time(start_time),
            ['shell.execute_reply'] = format_time(start_time + duration),
          })
          c.metadata = vim.tbl_extend('force', {}, type(c.metadata) == 'table' and c.metadata or {},
            { execution = execution })
        end
      end, count ~= nil or M.config.record_timing)
    end,
  })
  if not ok then
    run_info[cell] = previous
    request_render(buf)
  end
  return ok
end

-- which: 'cell' (the current cell), 'above' (all cells before the current
-- one), 'below' (the current cell and all after it) or 'all'.
local function run(which)
  local buf = notebook_buffer()
  if not buf then
    return
  end
  local parsed = cells.ensure_leading_marker(cells.parse(buf))
  local current = cells.index_at(parsed, vim.api.nvim_win_get_cursor(0)[1] - 1)
  if not current then
    return
  end
  local from, to = 1, #parsed
  if which == 'cell' then
    from, to = current, current
  elseif which == 'above' then
    to = current - 1
  elseif which == 'below' then
    from = current
  end
  local matches = match_cells(buf, parsed)
  for i = from, to do
    local p = parsed[i]
    if p.cell_type == 'code' and vim.trim(p.text) ~= '' then
      if not queue_cell(buf, cell_for(buf, p, matches[i]), p) then
        return
      end
    end
  end
end

M.run_cell = function()
  run('cell')
end
M.run_above = function()
  run('above')
end
M.run_cell_and_below = function()
  run('below')
end
M.run_all = function()
  run('all')
end

M.interrupt_kernel = function()
  local buf = notebook_buffer()
  if buf and not kernel.interrupt(buf) then
    notify('no kernel running')
  end
end

M.restart_kernel = function()
  local buf = notebook_buffer()
  if buf and not kernel.restart(buf) then
    notify('no kernel running')
  end
end

M.stop_kernel = function()
  local buf = notebook_buffer()
  if buf and kernel.stop(buf) then
    notify('kernel stopped')
  end
end

-- The notebook cell under the cursor (nil if it is not a code cell that is
-- part of the notebook yet).
local function current_cell()
  local buf = notebook_buffer()
  if not buf then
    return nil
  end
  local parsed = cells.parse(buf)
  local current = cells.index_at(parsed, vim.api.nvim_win_get_cursor(0)[1] - 1)
  local cell = current and match_cells(buf, parsed)[current]
  if not cell or cell.cell_type ~= 'code' or parsed[current].cell_type ~= 'code' then
    notify('no output for this cell')
    return nil
  end
  return buf, cell
end

-- Open the current cell's output in a window of its own. how: 'float',
-- 'split', 'vsplit' or 'tab' (default: the view.win option).
M.open_output = function(how)
  local buf, cell = current_cell()
  if not buf then
    return
  end
  local info = run_info[cell]
  local active = info and (info.status == 'running' or info.status == 'queued')
  if #(cell.outputs or {}) == 0 and not active then
    notify('no output for this cell')
    return
  end
  return view.open(buf, cell, live, how ~= '' and how or nil)
end

-- Save an image of the current cell's output. path and index are optional:
-- without them, the user is asked.
M.save_image = function(path, index)
  local buf, cell = current_cell()
  if buf then
    view.save_image(buf, cell, index, path)
  end
end

-- Open an image of the current cell's output in the system image viewer.
M.open_image = function(index)
  local _, cell = current_cell()
  if cell then
    view.open_image(cell, index)
  end
end

local function clear_outputs(all)
  local buf = notebook_buffer()
  if not buf then
    return
  end
  local parsed = cells.parse(buf)
  local current = cells.index_at(parsed, vim.api.nvim_win_get_cursor(0)[1] - 1)
  local matches = match_cells(buf, parsed)
  for i, p in ipairs(parsed) do
    local cell = matches[i]
    if (all or i == current) and cell and cell.cell_type == 'code' then
      if #(cell.outputs or {}) > 0 or cell.execution_count ~= vim.NIL then
        cell.outputs = {}
        cell.execution_count = vim.NIL
        vim.bo[buf].modified = true
      end
      local info = run_info[cell]
      if not info or (info.status ~= 'running' and info.status ~= 'queued') then
        run_info[cell] = nil
      end
      if type(cell.metadata) == 'table' and cell.metadata.execution ~= nil then
        cell.metadata = vim.tbl_extend('force', {}, cell.metadata)
        cell.metadata.execution = nil
        if next(cell.metadata) == nil then
          cell.metadata = vim.empty_dict()
        end
        vim.bo[buf].modified = true
      end
    end
  end
  render_outputs(buf)
end

M.clear_output = function()
  clear_outputs(false)
end
M.clear_all_outputs = function()
  clear_outputs(true)
end

-- Editing cells -----------------------------------------------------------------

M.add_cell_above = function(cell_type)
  cells.add(cell_type or 'code', 'above')
end
M.add_cell_below = function(cell_type)
  cells.add(cell_type or 'code', 'below')
end
M.delete_cell = cells.delete
M.move_cell_up = function()
  cells.move('up')
end
M.move_cell_down = function()
  cells.move('down')
end

local commands = {
  NeonotebookAddCodeAbove = { function() M.add_cell_above('code') end, 'Add a code cell above the current cell' },
  NeonotebookAddCodeBelow = { function() M.add_cell_below('code') end, 'Add a code cell below the current cell' },
  NeonotebookAddMarkdownAbove = { function() M.add_cell_above('markdown') end, 'Add a markdown cell above the current cell' },
  NeonotebookAddMarkdownBelow = { function() M.add_cell_below('markdown') end, 'Add a markdown cell below the current cell' },
  NeonotebookDeleteCell = { M.delete_cell, 'Delete the current cell' },
  NeonotebookMoveCellUp = { M.move_cell_up, 'Move the current cell up' },
  NeonotebookMoveCellDown = { M.move_cell_down, 'Move the current cell down' },
  NeonotebookRunCell = { M.run_cell, 'Run the current cell' },
  NeonotebookRunAbove = { M.run_above, 'Run all cells above the current cell' },
  NeonotebookRunCellAndBelow = { M.run_cell_and_below, 'Run the current cell and all cells below it' },
  NeonotebookRunAll = { M.run_all, 'Run all cells' },
  NeonotebookInterruptKernel = { M.interrupt_kernel, 'Interrupt the kernel' },
  NeonotebookRestartKernel = { M.restart_kernel, 'Restart the kernel' },
  NeonotebookStopKernel = { M.stop_kernel, 'Shut the kernel down' },
  NeonotebookClearOutput = { M.clear_output, 'Clear the output of the current cell' },
  NeonotebookClearAllOutputs = { M.clear_all_outputs, 'Clear the outputs of all cells' },
  NeonotebookOpenImage = { function() M.open_image() end, 'Open an image of the current cell in the system viewer' },
}

M.setup = function(opts)
  opts = opts or {}
  outputs.setup(opts.outputs)
  view.setup(opts.output_window)
  kernel.config = vim.tbl_extend('force', kernel.config, opts.kernel or {})
  if opts.record_timing ~= nil then
    M.config.record_timing = opts.record_timing
  end
  for name, command in pairs(commands) do
    vim.api.nvim_create_user_command(name, command[1], { desc = command[2] })
  end
  vim.api.nvim_create_user_command('NeonotebookOpenOutput', function(cmd)
    M.open_output(cmd.args)
  end, {
    nargs = '?',
    complete = function() return { 'float', 'split', 'vsplit', 'tab' } end,
    desc = 'Open the output of the current cell in a window',
  })
  vim.api.nvim_create_user_command('NeonotebookSaveImage', function(cmd)
    M.save_image(cmd.args ~= '' and cmd.args or nil)
  end, { nargs = '?', complete = 'file', desc = 'Save an image of the current cell\'s output' })
  math.randomseed(vim.uv.hrtime())

  local group = vim.api.nvim_create_augroup('neonotebook', { clear = true })

  vim.api.nvim_create_autocmd('BufReadCmd', {
    pattern = '*.ipynb',
    group = group,
    callback = function(ev)
      read_notebook(ev.buf, ev.match)
    end,
  })

  vim.api.nvim_create_autocmd('BufWriteCmd', {
    pattern = '*.ipynb',
    group = group,
    callback = function(ev)
      local ok, err = pcall(write_notebook, ev.buf, ev.match)
      if not ok then
        notify('failed to write ' .. ev.match .. ': ' .. tostring(err), vim.log.levels.ERROR)
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufWipeout', {
    pattern = '*',
    group = group,
    callback = function(ev)
      if state[ev.buf] then
        outputs.detach(ev.buf)
        view.close_all(ev.buf)
      end
      kernel.stop(ev.buf)
      state[ev.buf] = nil
    end,
  })

  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = group,
    callback = function()
      kernel.stop_all(2000)
    end,
  })

  vim.api.nvim_create_user_command('NeonotebookToggleOutputs', function()
    outputs.config.enabled = not outputs.config.enabled
    for buf in pairs(state) do
      render_outputs(buf, true)
    end
  end, { desc = 'Show or hide notebook cell outputs' })
end

return M
