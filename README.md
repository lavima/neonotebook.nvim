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
  outputs = {
    max_lines = 30,  -- text lines shown below a cell (0: no limit)
    images = true,   -- show images with image.nvim
    header = true,   -- status header above the outputs (see below)
  },
  output_window = {
    win = 'float',   -- how :NeonotebookOpenOutput opens: float, split, vsplit or tab
    float_width = 0.8,
    float_height = 0.8,
  },
  -- Store when each cell ran in its metadata (like JupyterLab's
  -- recordTiming), so durations still show after reopening the notebook.
  record_timing = false,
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
| `:NeonotebookOpenOutput [how]` | `open_output(how)`                      | Open the cell's full output in a window      |
| `:NeonotebookSaveImage [path]` | `save_image(path)`                      | Save an image from the cell's output         |
| `:NeonotebookOpenImage`        | `open_image()`                          | Open an image in the system image viewer     |

The kernel starts on the first run, in the notebook's directory, with one
kernel per notebook. Cells run in order; if one fails, the cells queued after it
are not run (as in Jupyter). Outputs and execution counts are stored in the
notebook when you save it. Moving a cell keeps its outputs with it.

### Output header

A header line above each cell's output shows its status, as VS Code does:

```
╭─ ⠹ Running 12.4s             while the cell runs (the timer counts up)
╭─ ◷ Queued                    waiting for the cells before it
╭─ ✓ [12] · 1.3s · 14:03:22    done: execution count, duration, when it finished
╭─ ✗ [13] · 0.2s · 14:03:40    failed (or interrupted)
```

Durations are known for cells run in this session and for cells whose
metadata has timing (written by JupyterLab with `recordTiming`, or by
neonotebook with `record_timing = true`). Set `outputs.header = false` to hide
the header.

### Output window and images

`:NeonotebookOpenOutput` opens the current cell's output in a floating window
(or `split`, `vsplit`, `tab`). It shows all of the output, without the
`max_lines` limit, and every image, and it keeps updating while the cell runs.
In it, `s` saves the image under the cursor, `o` opens it in the system viewer,
`r` redraws and `q` closes the window.

`:NeonotebookSaveImage` saves an image (PNG, JPEG, GIF or SVG) from the
current cell's output; with several images it asks which. Without a path it
asks for one, with a name next to the notebook as default.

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
    map('<leader>jo', nn.open_output, 'Open cell output in a window')
    map('<leader>js', nn.save_image, 'Save image from cell output')
  end,
})
```

## Tests

```sh
nvim --headless --clean -l tests/roundtrip.lua [notebook.ipynb ...]
NEONOTEBOOK_PYTHON=/path/to/python nvim --headless --clean -l tests/commands.lua
```
