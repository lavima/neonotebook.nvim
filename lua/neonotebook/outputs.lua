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
--
-- Above the outputs of a code cell a header line shows its run status (queued,
-- running with a timer, finished with execution count and duration), like the
-- status bar below cells in VS Code. While a cell runs only that header is
-- updated, in place, so images do not flicker.

local M = {}

local ns = vim.api.nvim_create_namespace('neonotebook_outputs')

M.config = {
  enabled = true,
  -- Maximum number of text lines shown per cell (0 or nil for no limit).
  max_lines = 30,
  -- Show images with image.nvim when it is available.
  images = true,
  -- Show a status header (run state, execution count, duration) above the
  -- outputs of each code cell that has run.
  header = true,
}

local image_mimes = { 'image/png', 'image/jpeg', 'image/gif' }
-- Image types that can be saved (SVG is not displayed, but can be saved).
local save_mimes = { 'image/png', 'image/jpeg', 'image/gif', 'image/svg+xml' }
local extensions = { ['image/png'] = 'png', ['image/jpeg'] = 'jpg', ['image/gif'] = 'gif', ['image/svg+xml'] = 'svg' }
local text_mimes = { 'text/plain' }

-- Per-buffer state: { signature = string, images = { Image }, timer = uv_timer,
--   marks = { { id, row, body, info } }, ticker = uv_timer }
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

-- The outputs of a cell as a list of blocks, in order:
--   { kind = 'text', text = string, hl = group }
--   { kind = 'image', path = cache file, mime = string, alt = text/plain data,
--     output = index of the output in cell.outputs }
--   { kind = 'info', text = string }
M.blocks = function(cell)
  local blocks = {}
  for index, output in ipairs(cell.outputs or {}) do
    local kind = output.output_type
    if kind == 'stream' then
      blocks[#blocks + 1] = {
        kind = 'text',
        text = joined(output.text),
        hl = output.name == 'stderr' and 'NeonotebookOutputError' or 'NeonotebookOutput',
      }
    elseif kind == 'error' then
      local traceback = output.traceback
      local text
      if type(traceback) == 'table' and #traceback > 0 then
        text = table.concat(traceback, '\n')
      else
        text = joined(output.ename) .. ': ' .. joined(output.evalue)
      end
      blocks[#blocks + 1] = { kind = 'text', text = text, hl = 'NeonotebookOutputError' }
    elseif kind == 'execute_result' or kind == 'display_data' then
      local data = type(output.data) == 'table' and output.data or {}
      local shown = false
      for _, mime in ipairs(image_mimes) do
        if data[mime] ~= nil then
          local path = image_path(data[mime], mime)
          if path then
            blocks[#blocks + 1] = { kind = 'image', path = path, mime = mime, alt = data['text/plain'], output = index }
            shown = true
            break
          end
        end
      end
      for _, mime in ipairs(text_mimes) do
        if not shown and data[mime] ~= nil then
          blocks[#blocks + 1] = { kind = 'text', text = joined(data[mime]), hl = 'NeonotebookOutput' }
          shown = true
        end
      end
      if not shown then
        local mimes = vim.tbl_keys(data)
        table.sort(mimes)
        if #mimes > 0 then
          blocks[#blocks + 1] = { kind = 'info', text = '[' .. table.concat(mimes, ', ') .. ' output]' }
        end
      end
    end
  end
  return blocks
end

M.text_lines = text_lines

-- The images of a cell that can be saved: list of { mime, ext, alt, output,
-- bytes() }, output being the index of the output in cell.outputs.
M.images = function(cell)
  local list = {}
  for index, output in ipairs(cell.outputs or {}) do
    local data = type(output.data) == 'table' and output.data or nil
    for _, mime in ipairs(data and save_mimes or {}) do
      local value = data[mime]
      if value ~= nil then
        list[#list + 1] = {
          mime = mime,
          ext = extensions[mime],
          output = index,
          alt = data['text/plain'] and joined(data['text/plain']) or nil,
          bytes = function()
            if mime == 'image/svg+xml' then
              return joined(value)
            end
            local ok, bytes = pcall(vim.base64.decode, (joined(value):gsub('%s', '')))
            return ok and bytes or nil
          end,
        }
        break
      end
    end
  end
  return list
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
  for _, block in ipairs(M.blocks(cell)) do
    if block.kind == 'text' then
      local shown, total = text_lines(block.text, limit and math.max(limit - #lines, 0))
      for _, line in ipairs(shown) do
        lines[#lines + 1] = { line, block.hl }
      end
      hidden = hidden + total - #shown
    elseif block.kind == 'image' then
      images[#images + 1] = block
    else
      lines[#lines + 1] = { block.text, 'NeonotebookOutputInfo' }
    end
  end

  cached = { outputs = cell.outputs, lines = lines, images = images, hidden = hidden }
  item_cache[cell] = cached
  return cached
end

-- Header ---------------------------------------------------------------------

local spinner = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' }

M.format_duration = function(seconds)
  if seconds < 60 then
    return string.format('%.1fs', seconds)
  elseif seconds < 3600 then
    return string.format('%dm %ds', math.floor(seconds / 60), math.floor(seconds % 60))
  end
  return string.format('%dh %dm', math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
end

local function format_time(t)
  if os.date('%Y-%m-%d', t) == os.date('%Y-%m-%d') then
    return os.date('%H:%M:%S', t)
  end
  return os.date('%Y-%m-%d %H:%M', t)
end

-- info: { status = 'queued' | 'running' | 'ok' | 'error' | 'aborted' | 'dead',
--   started = hrtime (running), duration = seconds, finished = os.time() }
-- (any field may be missing); count: the execution count or nil.
local function header_chunks(info, count)
  info = info or {}
  local status = info.status
  local chunks = {}
  local function add(text, hl)
    chunks[#chunks + 1] = { text, hl }
  end
  if status == 'queued' then
    add('◷ Queued', 'NeonotebookHeaderQueued')
    return chunks
  elseif status == 'running' then
    local elapsed = (vim.uv.hrtime() - info.started) / 1e9
    local frame = spinner[math.floor(elapsed * 10) % #spinner + 1]
    add(frame .. ' Running', 'NeonotebookHeaderRunning')
    add(' ' .. M.format_duration(elapsed), 'NeonotebookHeaderInfo')
    return chunks
  elseif status == 'ok' then
    add('✓', 'NeonotebookHeaderOk')
  elseif status == 'error' then
    add('✗', 'NeonotebookHeaderError')
  elseif status == 'aborted' then
    add('✗ Aborted', 'NeonotebookHeaderError')
  elseif status == 'dead' then
    add('✗ Kernel died', 'NeonotebookHeaderError')
  end
  local details = {}
  if count then
    details[#details + 1] = '[' .. count .. ']'
  end
  if info.duration then
    details[#details + 1] = M.format_duration(info.duration)
  end
  if info.finished then
    details[#details + 1] = format_time(info.finished)
  end
  if #details > 0 then
    add((#chunks > 0 and ' ' or '') .. table.concat(details, ' · '), 'NeonotebookHeaderInfo')
  end
  return #chunks > 0 and chunks or nil
end

local function header_key(info, count)
  info = info or {}
  return table.concat({ info.status or '', tostring(count), tostring(info.duration), tostring(info.finished) }, '|')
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

-- Builds the output lines of one cell (each a list of chunks, without border)
-- and returns them with the image to show below them (only one image fits per
-- cell, see the layout note above).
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

  local body = {}
  for i, line in ipairs(lines) do
    body[i] = { line }
  end
  if image then
    -- An empty bordered line between text and image keeps them apart.
    body[#body + 1] = {}
  end
  return body, image
end

-- The virtual lines for a cell: its header (if any) above the bordered body.
local function compose(body, info, count)
  local virt = {}
  local header = M.config.header and header_chunks(info, count) or nil
  if header then
    local line = { { #body > 0 and '╭─ ' or '── ', 'NeonotebookOutputBorder' } }
    virt[1] = vim.list_extend(line, header)
  end
  for _, chunks in ipairs(body) do
    local line = { { #chunks > 0 and '│ ' or '│', 'NeonotebookOutputBorder' } }
    virt[#virt + 1] = vim.list_extend(line, chunks)
  end
  return virt
end

local function stop_ticker(state)
  if state.ticker then
    state.ticker:stop()
    state.ticker:close()
    state.ticker = nil
  end
end

-- Redraw the headers of running cells (the timer) without touching the rest.
local function tick(buf)
  local state = buffers[buf]
  if not state or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local running = false
  for _, mark in ipairs(state.marks or {}) do
    if mark.info and mark.info.status == 'running' then
      running = true
      local pos = vim.api.nvim_buf_get_extmark_by_id(buf, ns, mark.id, {})
      if pos[1] then
        pcall(vim.api.nvim_buf_set_extmark, buf, ns, pos[1], 0, {
          id = mark.id,
          virt_lines = compose(mark.body, mark.info, mark.count),
        })
      end
    end
  end
  if not running then
    stop_ticker(state)
  end
end

-- Neovim never scrolls to show virtual lines below the last line of a buffer:
-- G, j, <C-d> and the like all stop with that line at the bottom of the window,
-- so the outputs of the last cell (text and image padding, both virt_lines on
-- that line) stay out of sight; only <C-e> reveals them. So whenever the end of
-- the buffer is in view, scroll the window down like <C-e> until those lines
-- fit, as far as the cursor (and 'scrolloff') allows.
--
-- image.nvim adds the padding of an image only once it has drawn it, and it
-- does not draw an image that lies below the window, which the image of the
-- last cell always does at first. So while that image has no padding, one row
-- is reserved for it to bring its top into view; then it is drawn (adding its
-- padding) and the window revealed again.
local function unpadded_image(buf, last)
  local state = buffers[buf]
  for _, img in ipairs(state and state.images or {}) do
    if img.geometry and img.geometry.y == last + 1 then
      local ns_images = img.global_state and img.global_state.extmarks_namespace
      local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, buf, ns_images or -1, img.internal_id or -1, {})
      if not (ok and pos[1]) then
        return img
      end
    end
  end
end

M.reveal_end = function(buf, win, retried)
  win = win or vim.fn.bufwinid(buf)
  if win == -1 or not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
    return
  end
  local last = vim.api.nvim_buf_line_count(buf) - 1
  local image = unpadded_image(buf, last)
  local below = image and 1 or 0
  local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { last, 0 }, { last, -1 }, { details = true })
  for _, mark in ipairs(marks) do
    local details = mark[4]
    if details.virt_lines and not details.virt_lines_above then
      below = below + #details.virt_lines
    end
  end
  if below == 0 then
    return
  end
  local in_view = vim.api.nvim_win_call(win, function()
    -- Right after a motion the window has not scrolled yet: line('w0') makes
    -- Neovim bring topline up to date first.
    vim.fn.line('w0')
    local view = vim.fn.winsaveview()
    local height = vim.api.nvim_win_get_height(win)
    -- Screen rows from line row to the end of the buffer, without the virtual
    -- lines above row (the outputs of the cell before it): those count only
    -- as far as topfill shows them. Leaving out start_vcol would count them
    -- all, which made the end of the buffer seem out of view after G or j
    -- whenever the top line of the window followed a cell with outputs.
    local function text_height(row)
      return vim.api.nvim_win_text_height(win, { start_row = row - 1, end_row = last, start_vcol = 0 }).all
    end
    if text_height(view.topline) + view.topfill > height then
      return false -- The end of the buffer is not in view.
    end
    local scrolloff = vim.wo[win].scrolloff
    local max_top = math.max(view.topline, view.lnum - math.min(scrolloff, math.floor((height - 1) / 2)))
    local top = view.topline
    while top < max_top and text_height(top) + below > height do
      top = top + 1
    end
    if top ~= view.topline or view.topfill ~= 0 then
      vim.fn.winrestview({ topline = top, topfill = 0 })
    end
    return true
  end)
  if in_view and image and not retried then
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win) then
        -- image.nvim decides whether the image is in view from the window's
        -- botline, which only a redraw brings up to date after the scroll above.
        vim.cmd('redraw')
        pcall(image.render, image)
        if not unpadded_image(buf, vim.api.nvim_buf_line_count(buf) - 1) then
          M.reveal_end(buf, win, true)
        end
      end
    end)
  end
end

-- entries: list of { cell = <notebook cell>, last_row = <0-based row>,
-- info = <run info, see header_chunks> } for the code cells in the buffer, in
-- buffer order.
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
      .. '#' .. header_key(entry.info, M.count(entry.cell))
  end
  local signature = table.concat(parts, ',')
  if not force and signature == state.signature then
    return
  end
  state.signature = signature

  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  clear_images(state)
  state.marks = {}
  if not enabled then
    stop_ticker(state)
    return
  end

  local api = image_api()
  local pending = {}
  local running = false
  for _, entry in ipairs(entries) do
    local body, image = build(entry.cell, api, win ~= -1)
    local count = M.count(entry.cell)
    local virt = compose(body, entry.info, count)
    if #virt > 0 then
      local id = vim.api.nvim_buf_set_extmark(buf, ns, entry.last_row, 0, { virt_lines = virt })
      state.marks[#state.marks + 1] = { id = id, body = body, info = entry.info, count = count }
      running = running or (entry.info and entry.info.status == 'running') or false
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

  if running and M.config.header and not state.ticker then
    state.ticker = vim.uv.new_timer()
    state.ticker:start(100, 100, vim.schedule_wrap(function()
      tick(buf)
    end))
  elseif not running then
    stop_ticker(state)
  end

  if win ~= -1 then
    M.reveal_end(buf, win)
  end
end

-- The execution count of a cell, or nil.
M.count = function(cell)
  local count = cell.execution_count
  return type(count) == 'number' and count or nil
end

-- Whether a cell gets an entry (outputs or a header) in render().
M.has_display = function(cell, info)
  if type(cell.outputs) == 'table' and #cell.outputs > 0 then
    return true
  end
  return M.config.header and header_chunks(info, M.count(cell)) ~= nil
end

M.image_api = image_api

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
  stop_ticker(state)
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
    NeonotebookHeaderQueued = 'Comment',
    NeonotebookHeaderRunning = 'DiagnosticInfo',
    NeonotebookHeaderOk = 'DiagnosticOk',
    NeonotebookHeaderError = 'DiagnosticError',
    NeonotebookHeaderInfo = 'Comment',
  }
  for group, link in pairs(links) do
    vim.api.nvim_set_hl(0, group, { link = link, default = true })
  end
end

M.namespace = ns

return M
