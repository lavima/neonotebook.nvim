-- Display of cell outputs below each code cell.
--
-- Text outputs (streams, results, errors) are drawn as virtual lines attached
-- to the last line of the cell, so they never become part of the buffer text.
-- Images are drawn with image.nvim (if it is installed and set up) directly
-- below those virtual lines.
--
-- Layout note: Neovim stacks the virtual lines of several extmarks on the same
-- row in the order the extmarks were created. image.nvim reserves the space for
-- an image with its own virt_lines extmark on that same row, so the text mark
-- must always be created first; that is why images are recreated whenever the
-- text marks are.

local M = {}

local ns = vim.api.nvim_create_namespace('neonotebook_outputs')

M.config = {
  enabled = true,
  -- Maximum number of text lines shown per cell (0 or nil for no limit).
  max_lines = 30,
  -- Show images with image.nvim when it is available.
  images = true,
}

local image_mimes = { 'image/png', 'image/jpeg', 'image/gif' }
local text_mimes = { 'text/plain' }

-- Per-buffer state: { signature = string, images = { Image }, timer = uv_timer }
local buffers = {}

-- Rendered items per output cell. Weak keys: entries vanish with their cells.
local item_cache = setmetatable({}, { __mode = 'k' })

local warned = false

local function warn_once(msg)
  if not warned then
    warned = true
    vim.notify('neonotebook: ' .. msg, vim.log.levels.WARN)
  end
end

local function joined(value)
  if type(value) == 'table' then
    return table.concat(value)
  end
  return type(value) == 'string' and value or ''
end

-- Split output text into displayable lines: ANSI escapes removed, carriage
-- returns resolved the way a terminal would (progress bars), tabs expanded.
-- Outputs can be megabytes long, so only the first `limit` lines are
-- processed; returns those lines and the total number of lines.
local function text_lines(text, limit)
  if text:sub(-1) == '\n' then
    text = text:sub(1, -2)
  end
  if text == '' then
    return {}, 0
  end
  local lines = {}
  local pos = 1
  while pos do
    if limit and #lines >= limit then
      local _, rest = text:sub(pos):gsub('\n', '')
      return lines, #lines + rest + 1
    end
    local nl = text:find('\n', pos, true)
    local line = text:sub(pos, nl and nl - 1 or nil)
    pos = nl and nl + 1
    -- Note: unanchored patterns that scan to the end of the line are quadratic,
    -- and outputs can have very long lines; hence the find() guards and anchors.
    if line:find('\27', 1, true) then
      line = line:gsub('\27%[[0-9;?]*[A-Za-z]', '')
    end
    line = line:gsub('\r+$', '')
    if line:find('\r', 1, true) then
      line = line:match('^.*\r(.*)$') -- text after the last carriage return
    end
    line = line:gsub('[%z\1-\8\11-\31\127]', '')
    if line:find('\t', 1, true) then
      local parts = vim.split(line, '\t', { plain = true })
      local expanded = parts[1]
      for i = 2, #parts do
        expanded = expanded .. string.rep(' ', 8 - (vim.fn.strdisplaywidth(expanded) % 8)) .. parts[i]
      end
      line = expanded
    end
    lines[#lines + 1] = line
  end
  return lines, #lines
end

local function image_path(data, mime)
  data = joined(data):gsub('%s', '')
  local dir = vim.fn.stdpath('cache') .. '/neonotebook'
  local path = string.format('%s/%s.%s', dir, vim.fn.sha256(data):sub(1, 32), mime:match('/(%w+)$'))
  if not vim.uv.fs_stat(path) then
    local ok, bytes = pcall(vim.base64.decode, data)
    if not ok then
      return nil
    end
    vim.fn.mkdir(dir, 'p')
    local file = io.open(path, 'wb')
    if not file then
      return nil
    end
    file:write(bytes)
    file:close()
  end
  return path
end

-- Turn a cell's outputs into { lines = { {text, hl} }, images = { path } }.
local function cell_items(cell)
  local cached = item_cache[cell]
  if cached and cached.outputs == cell.outputs then
    return cached
  end

  local lines, images = {}, {}
  local limit = M.config.max_lines
  limit = limit and limit > 0 and limit or nil
  local hidden = 0
  local function add(text, hl)
    local shown, total = text_lines(text, limit and math.max(limit - #lines, 0))
    for _, line in ipairs(shown) do
      lines[#lines + 1] = { line, hl }
    end
    hidden = hidden + total - #shown
  end

  for _, output in ipairs(cell.outputs or {}) do
    local kind = output.output_type
    if kind == 'stream' then
      add(joined(output.text), output.name == 'stderr' and 'NeonotebookOutputError' or 'NeonotebookOutput')
    elseif kind == 'error' then
      local traceback = output.traceback
      if type(traceback) == 'table' and #traceback > 0 then
        add(table.concat(traceback, '\n'), 'NeonotebookOutputError')
      else
        add(joined(output.ename) .. ': ' .. joined(output.evalue), 'NeonotebookOutputError')
      end
    elseif kind == 'execute_result' or kind == 'display_data' then
      local data = type(output.data) == 'table' and output.data or {}
      local shown = false
      for _, mime in ipairs(image_mimes) do
        if data[mime] ~= nil then
          local path = image_path(data[mime], mime)
          if path then
            images[#images + 1] = { path = path, mime = mime, alt = data['text/plain'] }
            shown = true
            break
          end
        end
      end
      for _, mime in ipairs(text_mimes) do
        if not shown and data[mime] ~= nil then
          add(joined(data[mime]), 'NeonotebookOutput')
          shown = true
        end
      end
      if not shown then
        local mimes = vim.tbl_keys(data)
        table.sort(mimes)
        if #mimes > 0 then
          lines[#lines + 1] = { '[' .. table.concat(mimes, ', ') .. ' output]', 'NeonotebookOutputInfo' }
        end
      end
    end
  end

  cached = { outputs = cell.outputs, lines = lines, images = images, hidden = hidden }
  item_cache[cell] = cached
  return cached
end

local function image_api()
  if not M.config.images then
    return nil
  end
  local ok, api = pcall(require, 'image')
  return ok and type(api) == 'table' and api.from_file and api or nil
end

local function clear_images(state)
  for _, img in ipairs(state.images or {}) do
    pcall(img.clear, img)
  end
  state.images = {}
end

-- Builds the virtual lines for one cell and returns them with the image to
-- show below them (only one image fits per cell, see the layout note above).
local function build(cell, api, can_show_image)
  local items = cell_items(cell)
  local lines = vim.list_extend({}, items.lines)
  local image = can_show_image and api and items.images[1] or nil

  for i, img in ipairs(items.images) do
    if img ~= image then
      local label = i == 1 and img.mime or (img.mime .. ', not shown: one image per cell')
      lines[#lines + 1] = { '[' .. label .. ']', 'NeonotebookOutputInfo' }
    end
  end

  local max = M.config.max_lines
  local hidden = items.hidden
  if max and max > 0 and #lines > max then
    hidden = hidden + #lines - max
    lines = vim.list_slice(lines, 1, max)
  end
  if hidden > 0 then
    lines[#lines + 1] = { string.format('… %d more line%s', hidden, hidden == 1 and '' or 's'), 'NeonotebookOutputInfo' }
  end

  local virt = {}
  for i, line in ipairs(lines) do
    virt[i] = { { '│ ', 'NeonotebookOutputBorder' }, line }
  end
  if image then
    -- An empty bordered line between text and image keeps them apart.
    virt[#virt + 1] = { { '│', 'NeonotebookOutputBorder' } }
  end
  return virt, image
end

-- entries: list of { cell = <notebook cell>, last_row = <0-based row> } for
-- the code cells in the buffer, in buffer order.
M.render = function(buf, entries, force)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local state = buffers[buf] or { images = {} }
  buffers[buf] = state

  local win = vim.fn.bufwinid(buf)
  local enabled = M.config.enabled

  local parts = { tostring(enabled), tostring(win) }
  for _, entry in ipairs(entries) do
    -- Outputs are replaced, never mutated, when a cell runs.
    parts[#parts + 1] = tostring(entry.cell) .. ':' .. tostring(entry.cell.outputs) .. '@' .. entry.last_row
  end
  local signature = table.concat(parts, ',')
  if not force and signature == state.signature then
    return
  end
  state.signature = signature

  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  clear_images(state)
  if not enabled then
    return
  end

  local api = image_api()
  local pending = {}
  for _, entry in ipairs(entries) do
    local virt, image = build(entry.cell, api, win ~= -1)
    if #virt > 0 then
      vim.api.nvim_buf_set_extmark(buf, ns, entry.last_row, 0, { virt_lines = virt })
    end
    if image then
      pending[#pending + 1] = { path = image.path, row = entry.last_row + 1 }
    end
  end

  -- Created after all text marks so their padding stacks below the text.
  for _, p in ipairs(pending) do
    local ok, img = pcall(api.from_file, p.path, {
      window = win,
      buffer = buf,
      x = 2,
      y = p.row,
      with_virtual_padding = true,
    })
    if ok and img then
      state.images[#state.images + 1] = img
      pcall(img.render, img)
    elseif not ok then
      warn_once('could not show image (is image.nvim set up?): ' .. tostring(img))
    end
  end
end

-- Calls fn after the buffer has stopped changing for a moment.
M.schedule = function(buf, fn)
  local state = buffers[buf] or { images = {} }
  buffers[buf] = state
  state.timer = state.timer or vim.uv.new_timer()
  state.timer:stop()
  state.timer:start(150, 0, vim.schedule_wrap(function()
    if vim.api.nvim_buf_is_valid(buf) then
      fn()
    end
  end))
end

M.detach = function(buf)
  local state = buffers[buf]
  if not state then
    return
  end
  if state.timer then
    state.timer:stop()
    state.timer:close()
  end
  clear_images(state)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  end
  buffers[buf] = nil
end

M.setup = function(opts)
  M.config = vim.tbl_extend('force', M.config, opts or {})
  local links = {
    NeonotebookOutput = 'Normal',
    NeonotebookOutputError = 'DiagnosticError',
    NeonotebookOutputBorder = 'Comment',
    NeonotebookOutputInfo = 'Comment',
  }
  for group, link in pairs(links) do
    vim.api.nvim_set_hl(0, group, { link = link, default = true })
  end
end

M.namespace = ns

return M
