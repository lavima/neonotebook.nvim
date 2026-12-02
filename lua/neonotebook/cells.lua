-- Cell editing on the percent-format buffer: add, delete and move cells.
--
-- All functions work on the current buffer and window, so they can be mapped
-- directly. Lines are moved with :move, which carries extmarks along, so cells
-- keep their outputs when they are moved.

local convert = require('neonotebook.convert')

local M = {}

local function cursor_row()
  return vim.api.nvim_win_get_cursor(0)[1] - 1
end

local function set_cursor(row, col)
  local last = vim.api.nvim_buf_line_count(0) - 1
  vim.api.nvim_win_set_cursor(0, { math.max(0, math.min(row, last)) + 1, col or 0 })
end

M.parse = function(buf)
  return convert.lines_to_cells(vim.api.nvim_buf_get_lines(buf or 0, 0, -1, false))
end

-- Index of the cell that contains the 0-based row (a separator belongs to the
-- cell above it), or nil if there are no cells.
M.index_at = function(cells, row)
  local index = #cells > 0 and 1 or nil
  for i, cell in ipairs(cells) do
    if cell.first_row > row then
      break
    end
    index = i
  end
  return index
end

-- Text above the first marker becomes a cell of its own before cells are added
-- above it or moved, so it cannot end up inside another cell.
M.ensure_leading_marker = function(cells)
  if cells[1] and cells[1].row == nil then
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { convert.marker })
    return M.parse()
  end
  return cells
end
local ensure_leading_marker = M.ensure_leading_marker

-- Add an empty cell of the given type ('code' or 'markdown') above or below
-- the current cell, and put the cursor in it.
M.add = function(cell_type, where)
  cell_type = cell_type or 'code'
  local cells = ensure_leading_marker(M.parse())
  local body = cell_type == 'code' and '' or (convert.comment .. ' ')
  local marker = convert.marker_line(cell_type)
  local i = M.index_at(cells, cursor_row())
  local row
  if not i then
    -- Nothing but whitespace in the buffer.
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { marker, body })
    row = 0
  elseif where == 'above' then
    row = cells[i].first_row
    vim.api.nvim_buf_set_lines(0, row, row, false, { marker, body, '' })
  else
    row = cells[i].last_row + 1
    vim.api.nvim_buf_set_lines(0, row, row, false, { '', marker, body })
    row = row + 1
  end
  set_cursor(row + 1, #body)
end

-- Delete the current cell (into the unnamed register, like dd) together with
-- the blank line separating it from its neighbour.
M.delete = function()
  local cells = M.parse()
  local i = M.index_at(cells, cursor_row())
  if not i then
    return
  end
  local cell, prev, next = cells[i], cells[i - 1], cells[i + 1]
  vim.cmd(string.format('silent keepjumps %d,%ddelete', cell.first_row + 1, cell.last_row + 1))
  if next then
    local gap = next.first_row - cell.last_row - 1
    vim.api.nvim_buf_set_lines(0, cell.first_row, cell.first_row + gap, false, {})
    set_cursor(cell.first_row)
  elseif prev then
    vim.api.nvim_buf_set_lines(0, prev.last_row + 1, cell.first_row, false, {})
    set_cursor(prev.first_row)
  end
end

-- Swap the current cell with the one above ('up') or below ('down'). The
-- cursor stays at the same place within the moved cell.
M.move = function(direction)
  local cells = ensure_leading_marker(M.parse())
  local row, col = cursor_row(), vim.api.nvim_win_get_cursor(0)[2]
  local i = M.index_at(cells, row)
  local j = i and (direction == 'up' and i - 1 or i + 1)
  if not i or not cells[j] then
    return
  end
  local upper, lower = cells[math.min(i, j)], cells[math.max(i, j)]
  -- 1-based line numbers: upper a..b, separator b+1..c-1, lower c..d.
  local a, b = upper.first_row + 1, upper.last_row + 1
  local c, d = lower.first_row + 1, lower.last_row + 1
  local gap, lower_len = c - b - 1, d - c + 1
  -- Upper cell below the lower one, then the separator back between them.
  vim.cmd(string.format('silent keepjumps %d,%dmove %d', a, b, d))
  if gap > 0 then
    vim.cmd(string.format('silent keepjumps %d,%dmove %d', a, a + gap - 1, a + gap + lower_len - 1))
  end
  local first = direction == 'up' and (a - 1) or (a - 1 + lower_len + gap)
  set_cursor(first + row - cells[i].first_row, col)
end

return M
