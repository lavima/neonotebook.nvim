-- A cell's output in a window of its own, and saving / opening its images.
--
-- The output window shows all of the output, without the max_lines limit,
-- and every image (image.nvim permitting), each below a line naming it. It
-- follows the cell: output that arrives while the cell runs is added to it.
--
-- Keys in the output window:
--   q, <Esc>  close
--   s         save the image under (or above) the cursor
--   o         open that image in the system viewer
--   r         redraw

local outputs = require('neonotebook.outputs')

local M = {}

local ns = vim.api.nvim_create_namespace('neonotebook_view')

M.config = {
  -- How the output window opens: 'float', 'split', 'vsplit' or 'tab'.
  win = 'float',
  -- Size of the floating window, as a fraction of the editor.
  float_width = 0.8,
  float_height = 0.8,
}

-- [view buf] = { cell, resolve(cell) -> live cell, outputs, win, images = { Image },
--   placements = { { row, index } }, notebook = buf }
local views = {}

local function notify(msg, level)
  vim.notify('neonotebook: ' .. msg, level or vim.log.levels.INFO)
end

-- Saving images ------------------------------------------------------------------

local function default_path(notebook, cell, image, index, total)
  local path = notebook and vim.api.nvim_buf_get_name(notebook) or ''
  local dir = path ~= '' and vim.fn.fnamemodify(path, ':p:h') or vim.fn.getcwd()
  local stem = path ~= '' and vim.fn.fnamemodify(path, ':t:r') or 'output'
  local name = stem .. '-' .. (type(cell.id) == 'string' and cell.id or ('out' .. (outputs.count(cell) or '')))
  if total > 1 then
    name = name .. '-' .. index
  end
  return vim.fs.joinpath(dir, name .. '.' .. image.ext)
end

local function write_image(image, path)
  path = vim.fs.normalize(vim.fn.expand(path))
  if vim.uv.fs_stat(path) and vim.fn.confirm('Overwrite ' .. path .. '?', '&Yes\n&No', 2) ~= 1 then
    return
  end
  local bytes = image.bytes()
  if not bytes then
    notify('could not decode the image', vim.log.levels.ERROR)
    return
  end
  local file, err = io.open(path, 'wb')
  if not file then
    notify('could not write ' .. path .. ': ' .. tostring(err), vim.log.levels.ERROR)
    return
  end
  file:write(bytes)
  file:close()
  notify('image saved to ' .. vim.fn.fnamemodify(path, ':~:.'))
end

local function label(image, i)
  local alt = image.alt and vim.split(image.alt, '\n', { plain = true })[1] or ''
  return string.format('%d: %s%s', i, image.mime, alt ~= '' and ('  ' .. alt) or '')
end

-- Calls fn(image, index, images) with one image of the cell: the one at index,
-- the only one, or the one the user picks.
local function with_image(cell, index, fn)
  local images = outputs.images(cell)
  if #images == 0 then
    notify('no image in this cell\'s output')
    return
  end
  if index then
    if not images[index] then
      notify(string.format('the cell has %d image%s', #images, #images == 1 and '' or 's'), vim.log.levels.WARN)
      return
    end
    return fn(images[index], index, images)
  end
  if #images == 1 then
    return fn(images[1], 1, images)
  end
  local choices = {}
  for i = 1, #images do
    choices[i] = i
  end
  vim.ui.select(choices, {
    prompt = 'Image:',
    format_item = function(i)
      return label(images[i], i)
    end,
  }, function(i)
    if i then
      fn(images[i], i, images)
    end
  end)
end

-- Save an image of the cell. index: which image (asks when there are several);
-- path: where (asks, with a name next to the notebook as default).
M.save_image = function(notebook, cell, index, path)
  with_image(cell, index, function(image, i, images)
    if path and path ~= '' then
      return write_image(image, path)
    end
    vim.ui.input({
      prompt = 'Save image as: ',
      default = vim.fn.fnamemodify(default_path(notebook, cell, image, i, #images), ':~:.'),
      completion = 'file',
    }, function(input)
      if input and input ~= '' then
        write_image(image, input)
      end
    end)
  end)
end

-- Open an image of the cell in the system's image viewer.
M.open_image = function(cell, index)
  with_image(cell, index, function(image)
    local bytes = image.bytes()
    if not bytes then
      notify('could not decode the image', vim.log.levels.ERROR)
      return
    end
    local dir = vim.fn.stdpath('cache') .. '/neonotebook'
    vim.fn.mkdir(dir, 'p')
    local path = string.format('%s/%s.%s', dir, vim.fn.sha256(bytes):sub(1, 32), image.ext)
    if not vim.uv.fs_stat(path) then
      local file = assert(io.open(path, 'wb'))
      file:write(bytes)
      file:close()
    end
    local ok, err = pcall(vim.ui.open, path)
    if not ok then
      notify('could not open ' .. path .. ': ' .. tostring(err), vim.log.levels.ERROR)
    end
  end)
end

-- Output window ------------------------------------------------------------------

local function clear_images(view)
  for _, img in ipairs(view.images or {}) do
    pcall(img.clear, img)
  end
  view.images = {}
end

local function title(cell)
  local count = outputs.count(cell)
  return count and string.format(' Out[%d] ', count) or ' Output '
end

-- (Re)fill the window's buffer with the cell's output.
local function draw(buf)
  local view = views[buf]
  local cell = view.resolve(view.cell)
  view.cell = cell
  view.outputs = cell.outputs
  local win = view.win

  local follow = false
  if vim.api.nvim_win_is_valid(win) then
    follow = vim.api.nvim_win_get_cursor(win)[1] >= vim.api.nvim_buf_line_count(buf)
  end

  local lines, hls, placements = {}, {}, {}
  local image_line = {} -- [output index] = row of the line naming its image
  local function add(line, hl)
    lines[#lines + 1] = line
    hls[#lines] = hl
  end
  for _, block in ipairs(outputs.blocks(cell)) do
    if block.kind == 'text' then
      for _, line in ipairs((outputs.text_lines(block.text))) do
        add(line, block.hl)
      end
    elseif block.kind == 'image' then
      add(string.format('[%s]  s: save  o: open', block.mime), 'NeonotebookOutputInfo')
      placements[#placements + 1] = { row = #lines - 1, path = block.path }
      image_line[block.output] = #lines - 1
    else
      add(block.text, 'NeonotebookOutputInfo')
    end
  end
  -- Rows of the image lines, in the order of outputs.images(), for s and o.
  -- Images that are only saved, not shown (SVG), get a line at the end.
  local image_rows = {}
  for i, image in ipairs(outputs.images(cell)) do
    if not image_line[image.output] then
      add(string.format('[%s]  s: save  o: open', image.mime), 'NeonotebookOutputInfo')
      image_line[image.output] = #lines - 1
    end
    image_rows[i] = image_line[image.output]
  end
  if #lines == 0 then
    lines = { '(no output)' }
    hls[1] = 'NeonotebookOutputInfo'
  end

  clear_images(view)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for row, hl in pairs(hls) do
    if hl ~= 'NeonotebookOutput' then
      vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { line_hl_group = hl })
    end
  end

  view.image_rows = image_rows

  if not vim.api.nvim_win_is_valid(win) then
    return
  end
  if vim.api.nvim_win_get_config(win).relative ~= '' then
    pcall(vim.api.nvim_win_set_config, win, { title = title(cell), title_pos = 'center' })
  end
  if follow then
    vim.api.nvim_win_set_cursor(win, { #lines, 0 })
  end

  local api = outputs.image_api()
  for _, p in ipairs(api and placements or {}) do
    local ok, img = pcall(api.from_file, p.path, {
      window = win,
      buffer = buf,
      x = 0,
      y = p.row + 1,
      with_virtual_padding = true,
    })
    if ok and img then
      view.images[#view.images + 1] = img
      pcall(img.render, img)
    end
  end
end

-- Index (into outputs.images()) of the image under or above the cursor.
local function image_at_cursor(buf)
  local view = views[buf]
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local best, first
  for i, r in ipairs(view.image_rows) do
    if r <= row and (not best or r > view.image_rows[best]) then
      best = i
    end
    if not first or r < view.image_rows[first] then
      first = i
    end
  end
  return best or first
end

local function border()
  local ok, value = pcall(function() return vim.o.winborder end)
  return ok and value ~= '' and value or 'rounded'
end

local function open_window(buf, how, cell)
  how = how or M.config.win
  if how == 'float' then
    local width = math.max(20, math.floor(vim.o.columns * M.config.float_width))
    local height = math.max(5, math.floor((vim.o.lines - vim.o.cmdheight) * M.config.float_height))
    return vim.api.nvim_open_win(buf, true, {
      relative = 'editor',
      width = width,
      height = height,
      row = math.floor((vim.o.lines - height) / 2) - 1,
      col = math.floor((vim.o.columns - width) / 2),
      border = border(),
      title = title(cell),
      title_pos = 'center',
      style = 'minimal',
    })
  end
  local commands = { split = 'botright split', vsplit = 'botright vsplit', tab = 'tabnew' }
  if not commands[how] then
    error(string.format("invalid window '%s' (float, split, vsplit or tab)", how))
  end
  vim.cmd(commands[how])
  local scratch = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_buf(0, buf)
  if how == 'tab' and scratch ~= buf and vim.api.nvim_buf_is_valid(scratch) then
    pcall(vim.api.nvim_buf_delete, scratch, { force = true })
  end
  local win = vim.api.nvim_get_current_win()
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = 'no'
  vim.wo[win].wrap = false
  return win
end

-- Open the output of a cell in a window. notebook: the notebook buffer;
-- resolve(cell): the cell object that currently holds the cell's outputs;
-- how: 'float', 'split', 'vsplit' or 'tab' (default: config.win).
M.open = function(notebook, cell, resolve, how)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'neonotebook-output'
  local name = vim.api.nvim_buf_get_name(notebook)
  pcall(vim.api.nvim_buf_set_name, buf, string.format('neonotebook://%s/%s%s',
    vim.fn.fnamemodify(name ~= '' and name or 'notebook', ':t'),
    type(cell.id) == 'string' and cell.id or 'output', buf))
  views[buf] = { cell = cell, resolve = resolve, notebook = notebook, images = {}, image_rows = {} }

  local ok, win = pcall(open_window, buf, how, cell)
  if not ok then
    views[buf] = nil
    vim.api.nvim_buf_delete(buf, { force = true })
    notify(tostring(win), vim.log.levels.ERROR)
    return
  end
  views[buf].win = win

  local function map(lhs, fn, desc)
    vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true, desc = desc })
  end
  local function close()
    if vim.api.nvim_win_is_valid(win) and #vim.api.nvim_list_wins() > 1 then
      vim.api.nvim_win_close(win, true)
    else
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end
  map('q', close, 'Close output')
  map('<Esc>', close, 'Close output')
  map('r', function() draw(buf) end, 'Redraw output')
  map('s', function()
    local view = views[buf]
    M.save_image(view.notebook, view.cell, image_at_cursor(buf))
  end, 'Save image')
  map('o', function()
    M.open_image(views[buf].cell, image_at_cursor(buf))
  end, 'Open image in the system viewer')

  vim.api.nvim_create_autocmd({ 'BufWipeout' }, {
    buffer = buf,
    once = true,
    callback = function()
      local view = views[buf]
      if view then
        clear_images(view)
      end
      views[buf] = nil
    end,
  })
  vim.api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(win),
    once = true,
    callback = function()
      local view = views[buf]
      if view then
        clear_images(view)
      end
    end,
  })

  draw(buf)
  return buf, win
end

-- Redraw the output windows whose cells got new output.
M.refresh = function(notebook)
  for buf, view in pairs(views) do
    if (not notebook or view.notebook == notebook) and vim.api.nvim_buf_is_valid(buf) then
      local cell = view.resolve(view.cell)
      if cell ~= view.cell or cell.outputs ~= view.outputs then
        draw(buf)
      end
    end
  end
end

-- Close the output windows of a notebook (when it is wiped out).
M.close_all = function(notebook)
  for buf, view in pairs(views) do
    if view.notebook == notebook and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
end

M.setup = function(opts)
  M.config = vim.tbl_extend('force', M.config, opts or {})
end

return M
