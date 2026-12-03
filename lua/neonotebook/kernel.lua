-- Jupyter kernels, one per notebook buffer, run through python/kernel_bridge.py.
--
-- Executions are queued here and sent to the bridge one at a time. When a
-- cell fails (or is interrupted) the cells still queued are not run, as in
-- Jupyter.

local M = {}

M.config = {
  -- Python interpreter that runs the bridge; it needs jupyter_client (and
  -- ipykernel for the default python3 kernel).
  python = 'python3',
}

local bridge = vim.fs.joinpath(
  vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h'), 'python', 'kernel_bridge.py')

-- [buf] = { job, partial, ready, queue = { request }, current = request, stderr = {} }
-- request = { id, code, on_start(), on_output(output), on_clear(wait), on_done(status, count) }
local kernels = {}
local next_id = 0

local function notify(msg, level)
  vim.notify('neonotebook: ' .. msg, level or vim.log.levels.INFO)
end

local function send(k, msg)
  vim.fn.chansend(k.job, vim.json.encode(msg) .. '\n')
end

local function finish(request, status, count)
  if request and request.on_done then
    request.on_done(status, count)
  end
end

local function abort_queue(k, status)
  local queued = k.queue
  k.queue = {}
  for _, request in ipairs(queued) do
    finish(request, status or 'aborted')
  end
end

local function pump(k)
  if k.current or not k.ready or #k.queue == 0 then
    return
  end
  k.current = table.remove(k.queue, 1)
  if k.current.on_start then
    k.current.on_start()
  end
  send(k, { type = 'execute', id = k.current.id, code = k.current.code })
end

local function handle(k, msg)
  local current = k.current
  if msg.type == 'ready' then
    k.ready = true
    notify(string.format("kernel '%s' started", k.name))
    pump(k)
  elseif msg.type == 'restarted' then
    notify(string.format("kernel '%s' restarted", k.name))
  elseif msg.type == 'fatal' then
    k.fatal = msg.message
    notify(msg.message, vim.log.levels.ERROR)
  elseif current and msg.id == current.id then
    if msg.type == 'output' and current.on_output then
      current.on_output(msg.output)
    elseif msg.type == 'clear' and current.on_clear then
      current.on_clear(msg.wait)
    elseif msg.type == 'done' then
      k.current = nil
      local count = msg.execution_count ~= vim.NIL and msg.execution_count or nil
      finish(current, msg.status, count)
      if msg.status ~= 'ok' then
        abort_queue(k)
      end
      pump(k)
    end
  end
end

local function start(buf, opts)
  if vim.fn.executable(M.config.python) ~= 1 then
    notify(string.format("python interpreter '%s' not found (set kernel.python in setup())", M.config.python),
      vim.log.levels.ERROR)
    return nil
  end
  local k = { name = opts.kernel_name or 'python3', queue = {}, partial = '', stderr = {} }
  local cmd = { M.config.python, bridge, '--kernel', k.name }
  if opts.cwd then
    vim.list_extend(cmd, { '--cwd', opts.cwd })
  end
  k.job = vim.fn.jobstart(cmd, {
    on_stdout = function(_, data)
      data[1] = k.partial .. data[1]
      k.partial = table.remove(data)
      for _, line in ipairs(data) do
        if line ~= '' then
          local ok, msg = pcall(vim.json.decode, line)
          if ok and type(msg) == 'table' then
            handle(k, msg)
          end
        end
      end
    end,
    on_stderr = function(_, data)
      for _, line in ipairs(data) do
        if line ~= '' then
          table.insert(k.stderr, line)
          if #k.stderr > 20 then
            table.remove(k.stderr, 1)
          end
        end
      end
    end,
    on_exit = function(_, code)
      if kernels[buf] == k then
        kernels[buf] = nil
      end
      local current = k.current
      k.current = nil
      finish(current, 'dead')
      abort_queue(k, 'dead')
      if not k.stopping and not k.fatal then
        local detail = #k.stderr > 0 and (':\n' .. table.concat(k.stderr, '\n')) or ''
        notify(string.format('kernel bridge exited with code %d%s', code, detail), vim.log.levels.ERROR)
      end
    end,
  })
  if k.job <= 0 then
    notify('could not start ' .. M.config.python, vim.log.levels.ERROR)
    return nil
  end
  kernels[buf] = k
  return k
end

M.is_running = function(buf)
  return kernels[buf] ~= nil
end

-- Whether the kernel of the buffer is running or has cells queued.
M.busy = function(buf)
  local k = kernels[buf]
  return k ~= nil and (k.current ~= nil or #k.queue > 0)
end

-- Queue code for execution. opts: kernel_name, cwd (used when the kernel has
-- to be started) and the request callbacks. Returns false if no kernel.
M.execute = function(buf, code, opts)
  local k = kernels[buf] or start(buf, opts)
  if not k then
    return false
  end
  next_id = next_id + 1
  local request = vim.tbl_extend('force', {}, opts, { id = next_id, code = code })
  table.insert(k.queue, request)
  pump(k)
  return true
end

M.interrupt = function(buf)
  local k = kernels[buf]
  if not k then
    return false
  end
  abort_queue(k)
  send(k, { type = 'interrupt' })
  return true
end

M.restart = function(buf)
  local k = kernels[buf]
  if not k then
    return false
  end
  abort_queue(k)
  send(k, { type = 'restart' })
  return true
end

M.stop = function(buf)
  local k = kernels[buf]
  if not k then
    return false
  end
  kernels[buf] = nil
  k.stopping = true
  abort_queue(k)
  pcall(send, k, { type = 'shutdown' })
  vim.fn.chanclose(k.job, 'stdin')
  -- The bridge shuts the kernel down on end of input; make sure it goes.
  vim.defer_fn(function()
    if vim.fn.jobwait({ k.job }, 0)[1] == -1 then
      vim.fn.jobstop(k.job)
    end
  end, 5000)
  return true
end

-- Stop all kernels, waiting up to wait_ms for them to shut down.
M.stop_all = function(wait_ms)
  local jobs = {}
  for buf, k in pairs(kernels) do
    jobs[#jobs + 1] = k.job
    M.stop(buf)
  end
  if wait_ms and #jobs > 0 then
    vim.fn.jobwait(jobs, wait_ms)
  end
end

return M
