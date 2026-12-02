# neonotebook.nvim

An attempt at bringing jupyter notebook support to neovim.

Builds on other excellent plugins
* [vim-jukit](https://github.com/luk400/vim-jukit)
* [notebook-navigator](https://github.com/GCBallesteros/NotebookNavigator.nvim)

## Dependencies

* 'luarocks install base64' - library for base64 encoding/decoding
* 'lavima/image.nvim' - plugin providing image support

* `jupyter_client` and `ipykernel` for the Python interpreter that runs cells
  (`python3 -m pip install jupyter_client ipykernel`)

## Setup

```lua
require('neonotebook').setup({
  kernel = {
    -- Python that runs the kernel bridge (needs jupyter_client). The kernel
    -- itself is the one named in the notebook's metadata (default python3).
    python = 'python3',
  },
})
```

## Commands

| Command                        | Lua function (`require('neonotebook')`) | Action                                       |
| ------------------------------ | --------------------------------------- | -------------------------------------------- |
| `:NeonotebookAddCodeAbove`     | `add_cell_above('code')`                | Add a code cell above the current cell       |
| `:NeonotebookAddCodeBelow`     | `add_cell_below('code')`                | Add a code cell below the current cell       |
| `:NeonotebookAddMarkdownAbove` | `add_cell_above('markdown')`            | Add a markdown cell above the current cell   |
| `:NeonotebookAddMarkdownBelow` | `add_cell_below('markdown')`            | Add a markdown cell below the current cell   |
| `:NeonotebookDeleteCell`       | `delete_cell()`                         | Delete the current cell (into the register)  |
| `:NeonotebookMoveCellUp`       | `move_cell_up()`                        | Swap the current cell with the one above     |
| `:NeonotebookMoveCellDown`     | `move_cell_down()`                      | Swap the current cell with the one below     |
| `:NeonotebookRunCell`          | `run_cell()`                            | Run the current cell                         |
| `:NeonotebookRunAbove`         | `run_above()`                           | Run all cells above the current cell         |
| `:NeonotebookRunCellAndBelow`  | `run_cell_and_below()`                  | Run the current cell and all cells below it  |
| `:NeonotebookRunAll`           | `run_all()`                             | Run the whole notebook                       |
| `:NeonotebookInterruptKernel`  | `interrupt_kernel()`                    | Interrupt the running cell                   |
| `:NeonotebookRestartKernel`    | `restart_kernel()`                      | Restart the kernel                           |
| `:NeonotebookStopKernel`       | `stop_kernel()`                         | Shut the kernel down                         |
| `:NeonotebookClearOutput`      | `clear_output()`                        | Clear the current cell's output              |
| `:NeonotebookClearAllOutputs`  | `clear_all_outputs()`                   | Clear all outputs                            |
| `:NeonotebookToggleOutputs`    |                                         | Show or hide outputs                         |

The kernel starts on the first run, in the notebook's directory, with one
kernel per notebook. Cells run in order; if one fails, the cells queued after it
are not run (as in Jupyter). Outputs and execution counts are stored in the
notebook when you save it. Moving a cell keeps its outputs with it.

### Keymaps

The commands can be mapped like any other. To map them only in notebooks, use
the `NeonotebookAttach` event, which fires when a notebook is opened:

```lua
vim.api.nvim_create_autocmd('User', {
  pattern = 'NeonotebookAttach',
  callback = function(ev)
    local nn = require('neonotebook')
    local map = function(lhs, rhs, desc)
      vim.keymap.set('n', lhs, rhs, { buffer = ev.data.buf, desc = desc })
    end
    map('<leader>ja', function() nn.add_cell_above('code') end, 'Add code cell above')
    map('<leader>jb', function() nn.add_cell_below('code') end, 'Add code cell below')
    map('<leader>jma', function() nn.add_cell_above('markdown') end, 'Add markdown cell above')
    map('<leader>jmb', function() nn.add_cell_below('markdown') end, 'Add markdown cell below')
    map('<leader>jd', nn.delete_cell, 'Delete cell')
    map('<leader>jk', nn.move_cell_up, 'Move cell up')
    map('<leader>jj', nn.move_cell_down, 'Move cell down')
    map('<leader>jr', nn.run_cell, 'Run cell')
    map('<leader>ju', nn.run_above, 'Run cells above')
    map('<leader>jR', nn.run_cell_and_below, 'Run cell and below')
    map('<leader>jA', nn.run_all, 'Run all cells')
    map('<leader>ji', nn.interrupt_kernel, 'Interrupt kernel')
  end,
})
```

## Tests

```sh
nvim --headless --clean -l tests/roundtrip.lua [notebook.ipynb ...]
NEONOTEBOOK_PYTHON=/path/to/python nvim --headless --clean -l tests/commands.lua
```
