-- Túneles SSH abiertos por mochi-ssh: el state file es la fuente, el PID manda.
local state = require("mochi-ssh.state")
local parser = require("mochi-ssh.config_parser")

local M = {}

local function cmdline(pid)
  local path = "/proc/" .. pid .. "/cmdline"
  if vim.fn.filereadable(path) == 0 then
    return nil
  end
  local ok, lines = pcall(vim.fn.readfile, path, "b")
  if not ok then
    return nil
  end
  return table.concat(lines, ""):gsub("%z", " ")
end

function M.is_alive(pid)
  if type(pid) ~= "number" then
    return false
  end
  if not vim.uv.kill(pid, 0) then
    return false
  end
  local cmd = cmdline(pid)
  -- Sin /proc (no Linux) basta con que el PID exista.
  return cmd == nil or cmd:find("ssh", 1, true) ~= nil
end

function M.list()
  local alive = {}
  for _, tunnel in ipairs(state.read().tunnels or {}) do
    if M.is_alive(tunnel.pid) then
      alive[#alive + 1] = tunnel
    end
  end
  return alive
end

local function save(fn)
  return state.update("tunnels", fn)
end

-- Abre `ssh -N` en segundo plano y guarda su PID. Devuelve el PID o nil.
function M.add(host, kind, spec, opts)
  if not host or not host.hostname then
    return nil
  end
  spec = tostring(spec or ""):gsub("%s+", "")
  if kind == "D" then
    if not spec:match("^%d+$") then
      return nil
    end
  elseif not spec:match("^%d+:[^:]+:%d+$") then
    return nil
  end

  local args = parser.ssh_args(host)
  local target = table.remove(args)
  vim.list_extend(args, {
    "-N",
    "-o",
    "ExitOnForwardFailure=yes",
    "-o",
    "BatchMode=yes",
    kind == "D" and "-D" or "-L",
    spec,
  })
  table.insert(args, target)

  local pid
  if opts and opts.spawn then
    pid = opts.spawn(args)
  else
    local handle = vim.system(args)
    pid = handle and handle.pid
  end
  if not pid then
    return nil
  end

  save(function(list)
    list = list or {}
    table.insert(list, {
      pid = pid,
      host = host.alias or host.id,
      kind = kind or "L",
      spec = spec,
      since = os.time(),
    })
    return list
  end)
  return pid
end

function M.kill(tunnel)
  if not tunnel or not tunnel.pid then
    return false
  end
  if M.is_alive(tunnel.pid) then
    vim.uv.kill(tunnel.pid, 15)
  end
  save(function(list)
    local out = {}
    for _, item in ipairs(list or {}) do
      if item.pid ~= tunnel.pid then
        out[#out + 1] = item
      end
    end
    return out
  end)
  return true
end

return M
