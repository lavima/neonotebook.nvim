-- Conversion between notebook cells and buffer lines.
--
-- The buffer uses the jupytext "percent" format:
--
--   # %%
--   print("a code cell")
--
--   # %% [markdown]
--   # A *markdown* cell, commented out so the buffer stays valid code
--
-- Exactly one blank line separates cells. Rendering and parsing are inverses of
-- each other, so an unmodified buffer parses back into the original sources.

local M = {}

M.marker = '# %%'
M.comment = '#'

local function split_lines(text)
  if text == '' then
    return {}
  end
  return vim.split(text, '\n', { plain = true })
end

-- Cell source on disk is either a string or a list of strings.
M.source_text = function(cell)
  local source = cell.source
  if type(source) == 'table' then
    return table.concat(source)
  end
  return source or ''
end

-- nbformat convention: a list of lines, each but the last ending in "\n".
M.source_list = function(text)
  local list = {}
  for i, line in ipairs(split_lines(text)) do
    list[i] = line
  end
  for i = 1, #list - 1 do
    list[i] = list[i] .. '\n'
  end
  -- A trailing newline in the text leaves an empty last element; drop it.
  if list[#list] == '' then
    list[#list] = nil
  end
  return list
end

M.marker_line = function(cell_type)
  if cell_type == 'code' then
    return M.marker
  end
  return M.marker .. ' [' .. cell_type .. ']'
end
local marker_line = M.marker_line

-- Returns the buffer lines and, for each cell, the 0-based row of its marker.
M.cells_to_lines = function(cells)
  local lines, rows = {}, {}
  for i, cell in ipairs(cells) do
    if i > 1 then
      lines[#lines + 1] = ''
    end
    rows[i] = #lines
    lines[#lines + 1] = marker_line(cell.cell_type)
    for _, line in ipairs(split_lines(M.source_text(cell))) do
      if cell.cell_type ~= 'code' then
        line = line == '' and M.comment or (M.comment .. ' ' .. line)
      end
      lines[#lines + 1] = line
    end
  end
  return lines, rows
end

-- Returns the cell type if the line is a cell marker, otherwise nil.
local function parse_marker(line)
  if line:sub(1, #M.marker) ~= M.marker then
    return nil
  end
  local rest = line:sub(#M.marker + 1)
  if rest ~= '' and not rest:match('^%s') then
    return nil
  end
  local kind = rest:match('%[(%w+)%]')
  if kind == 'markdown' or kind == 'md' then
    return 'markdown'
  elseif kind == 'raw' then
    return 'raw'
  end
  return 'code'
end

local function uncomment(line)
  if line == M.comment then
    return ''
  elseif line:sub(1, #M.comment + 1) == M.comment .. ' ' then
    return line:sub(#M.comment + 2)
  end
  return line
end

-- Parses buffer lines into { cell_type, text, row, first_row, last_row }
-- entries, where row is the 0-based row of the cell's marker (nil for text
-- above the first marker), first_row its first row (the marker, or 0) and
-- last_row the 0-based row of its last line (separator blank line excluded).
M.lines_to_cells = function(lines)
  local cells = {}
  local current = { cell_type = 'code', lines = {} }

  local function finish(is_last)
    local body = current.lines
    -- Drop the blank separator line in front of the next marker.
    if not is_last and body[#body] == '' then
      body[#body] = nil
    end
    if current.row == nil and vim.trim(table.concat(body, '\n')) == '' then
      return -- Nothing but whitespace above the first marker.
    end
    if current.cell_type ~= 'code' then
      body = vim.tbl_map(uncomment, body)
    end
    cells[#cells + 1] = {
      cell_type = current.cell_type,
      text = table.concat(body, '\n'),
      row = current.row,
      first_row = current.row or 0,
      last_row = (current.row or -1) + #body,
    }
  end

  for row, line in ipairs(lines) do
    local cell_type = parse_marker(line)
    if cell_type then
      finish(false)
      current = { cell_type = cell_type, lines = {}, row = row - 1 }
    else
      table.insert(current.lines, line)
    end
  end
  finish(true)

  return cells
end

return M
