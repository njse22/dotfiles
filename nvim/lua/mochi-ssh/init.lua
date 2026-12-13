-- API pública del panel: :MochiSSH, toggle() y las acciones externas.
local state = require("mochi-ssh.state")
local parser = require("mochi-ssh.config_parser")
local tunnels = require("mochi-ssh.tunnels")
local ui = require("mochi-ssh.ui")

local M = { opts = {} }

local handle

function M.setup(opts)
  M.opts = opts or {}
  vim.api.nvim_create_user_command("MochiSSH", function()
    M.toggle()
  end, { desc = "Panel SSH e infraestructura" })
end

function M.is_open()
  return handle ~= nil
end

function M.open()
  if handle then
    return
  end
  local hosts, warnings = parser.discover({
    ssh_config = M.opts.ssh_config,
    inventory_paths = M.opts.inventory_paths,
    recent = state.read().recent or {},
  })
  handle = ui.open({
    hosts = hosts,
    warnings = warnings,
    tunnels = tunnels.list(),
    recent_ids = state.recent_ids(5),
    telemetry_command = M.opts.telemetry_command,
    actions = M.opts.actions or {
      connect = M.connect,
      tmux = M.tmux,
      copy = M.copy,
      edit = M.edit,
      sftp = M.sftp,
      tunnel_add = M.tunnel_add,
      tunnel_kill = M.tunnel_kill,
      list_tunnels = function()
        return tunnels.list()
      end,
      broadcast = M.broadcast,
    },
  }, function()
    handle = nil
  end)
end

function M.close()
  if handle then
    handle.close()
  end
end

function M.toggle()
  if handle then
    M.close()
  else
    M.open()
  end
end

-- Acciones que salen del panel -------------------------------------------------

local function run(args, cb)
  local runner = M.opts.run
  if runner then
    return runner(args, cb)
  end
  return vim.system(args, { text = true }, cb)
end

local function notify(text, level)
  vim.notify("MochiSSH: " .. text, level or vim.log.levels.INFO)
end

function M.connect(host)
  if not host then
    return
  end
  M.close()
  state.touch_recent(host.id)
  vim.cmd("botright 12split")
  vim.fn.termopen(parser.ssh_args(host))
  vim.cmd.startinsert()
end

function M.tmux(host)
  if not host then
    return
  end
  if vim.env.TMUX == nil or vim.env.TMUX == "" then
    notify("no estás dentro de tmux", vim.log.levels.WARN)
    return
  end
  local name = host.alias or host.id
  local ssh = table.concat(vim.tbl_map(vim.fn.shellescape, parser.ssh_args(host)), " ")
  run({ "tmux", "list-windows", "-F", "#{window_name}" }, function(res)
    local exists = false
    for line in ((res and res.stdout) or ""):gmatch("[^\n]+") do
      if line == name then
        exists = true
      end
    end
    -- El callback de vim.system corre en el loop: nada de vim.fn hasta el schedule.
    vim.schedule(function()
      if exists then
        run({ "tmux", "select-window", "-t", ":" .. name })
      else
        run({ "tmux", "new-window", "-n", name, ssh })
      end
      state.touch_recent(host.id)
    end)
  end)
end

function M.copy(host)
  if not host then
    return false
  end
  local target = host.hostname
  if host.user then
    target = host.user .. "@" .. target
  end
  local parts = { "ssh" }
  if host.port and host.port ~= 22 then
    vim.list_extend(parts, { "-p", tostring(host.port) })
  end
  table.insert(parts, target)
  if vim.fn.has("clipboard") == 0 then
    notify("este Neovim no tiene registro +", vim.log.levels.ERROR)
    return false
  end
  vim.fn.setreg("+", table.concat(parts, " "))
  return true
end

function M.edit(host)
  if not host then
    -- Sin hosts, la salida del estado vacío es abrir (o crear) el ssh config.
    M.close()
    vim.cmd.edit(vim.fn.fnameescape(M.opts.ssh_config or "~/.ssh/config"))
    return
  end
  if not host.file or vim.fn.filereadable(host.file) == 0 then
    notify("el host no tiene archivo de configuración", vim.log.levels.WARN)
    return
  end
  M.close()
  vim.cmd.edit(vim.fn.fnameescape(host.file))
  if host.line and host.line > 0 then
    vim.api.nvim_win_set_cursor(0, { host.line, 0 })
  end
end

function M.sftp_url(host)
  if host.source == "ssh" and host.alias then
    return "scp://" .. host.alias .. "/"
  end
  local target = host.hostname
  if host.user then
    target = host.user .. "@" .. target
  end
  return "scp://" .. target .. "/"
end

function M.sftp(host)
  if not host then
    return
  end
  M.close()
  -- shortcut: netrw scp:// no lleva puerto; un host con puerto ≠ 22 necesita
  -- alias en ~/.ssh/config para que scp lo resuelva.
  vim.cmd.edit(M.sftp_url(host))
end

function M.tunnel_add(host, kind, spec, opts)
  return tunnels.add(host, kind, spec, opts)
end

function M.tunnel_kill(tunnel)
  return tunnels.kill(tunnel)
end

-- Opciones de ssh antes del host, más el comando remoto (una sola línea).
function M.remote_args(host, command)
  local args = parser.ssh_args(host)
  local target = table.remove(args)
  vim.list_extend(args, { "-o", "BatchMode=yes", "-o", "ConnectTimeout=5" })
  table.insert(args, target)
  table.insert(args, command)
  return args
end

function M.exec(args, cb)
  local runner = M.opts.exec
  if runner then
    return runner(args, cb)
  end
  return vim.system(args, { text = true, timeout = 15000 }, function(res)
    -- El callback de vim.system corre en el loop: la UI se toca después.
    vim.schedule(function()
      cb(res)
    end)
  end)
end

local MAX_BROADCAST = 4

function M.broadcast(hosts, command, done)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "mochi-ssh-output"
  pcall(vim.api.nvim_buf_set_name, buf, "mochi-ssh://broadcast")
  vim.cmd("botright 12split")
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# " .. command, "" })

  local queue, inflight, remaining = vim.deepcopy(hosts), 0, #hosts
  if remaining == 0 then
    if done then
      done()
    end
    return buf
  end

  local pump
  function pump()
    while inflight < MAX_BROADCAST and #queue > 0 do
      local host = table.remove(queue, 1)
      inflight = inflight + 1
      M.exec(M.remote_args(host, command), function(res)
        inflight = inflight - 1
        remaining = remaining - 1
        local lines = { "## " .. (host.alias or host.id) }
        local stdout = (res and res.stdout or ""):gsub("%s+$", "")
        if stdout ~= "" then
          vim.list_extend(lines, vim.split(stdout, "\n", { plain = true }))
        end
        local stderr = (res and res.stderr or ""):gsub("%s+$", "")
        if stderr ~= "" or (res and res.code ~= 0) then
          lines[#lines + 1] = "! " .. (stderr ~= "" and stderr or ("exit " .. tostring(res and res.code)))
        end
        lines[#lines + 1] = ""
        vim.api.nvim_buf_set_lines(buf, -1, -1, false, lines)
        if remaining == 0 then
          vim.bo[buf].modifiable = false
          if done then
            done()
          end
        else
          pump()
        end
      end)
    end
  end
  pump()
  return buf
end

return M
