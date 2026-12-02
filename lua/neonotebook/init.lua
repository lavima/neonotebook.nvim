local json = require('neonotebook.json')
local convert = require('neonotebook.convert')
local outputs = require('neonotebook.outputs')

local M = {}

local ns = vim.api.nvim_create_namespace('neonotebook')

-- Per-buffer state: { nb = <decoded notebook>, marks = { [extmark_id] = cell } }
-- A nil entry means the buffer is not a notebook we manage.
local state = {}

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
-- source are unchanged are kept exactly as they were.
local function buffer_to_notebook(buf)
  local s = state[buf]
  local nb = vim.tbl_extend('force', {}, s and s.nb or new_notebook())
  local original = s and s.nb.cells or {}
  local parsed = convert.lines_to_cells(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  local matches = match_cells(buf, parsed)

  local taken = {}
  for _, cell in ipairs(original) do
    if type(cell.id) == 'string' then
      taken[cell.id] = true
    end
  end
  local use_ids = (nb.nbformat or 4) > 4 or (nb.nbformat_minor or 0) >= 5

  local cells = {}
  for i, p in ipairs(parsed) do
    local orig = matches[i]
    local cell
    if orig and orig.cell_type == p.cell_type and convert.source_text(orig) == p.text then
      cell = orig
    else
      -- Shallow copy: only top-level fields are replaced, never mutated.
      cell = orig and vim.tbl_extend('force', {}, orig) or { metadata = vim.empty_dict() }
      if use_ids and cell.id == nil then
        cell.id = random_id(taken)
      end
      cell.source = convert.source_list(p.text)
      set_cell_type(cell, p.cell_type)
    end
    cells[i] = cell
  end
  nb.cells = cells
  return nb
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
    if cell and p.cell_type == 'code' and cell.cell_type == 'code'
      and type(cell.outputs) == 'table' and #cell.outputs > 0 then
      entries[#entries + 1] = { cell = cell, last_row = p.last_row }
    end
  end
  outputs.render(buf, entries, force)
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
end

local function write_notebook(buf, path)
  local s = state[buf]
  local own_file = vim.fn.fnamemodify(path, ':p') == vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ':p')
  if s and s.raw then
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    write_file(path, table.concat(lines, '\n') .. (vim.bo[buf].eol and '\n' or ''))
  else
    local nb = buffer_to_notebook(buf)
    write_file(path, json.encode(nb) .. '\n')
    if own_file then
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

M.setup = function(opts)
  opts = opts or {}
  outputs.setup(opts.outputs)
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
      end
      state[ev.buf] = nil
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
