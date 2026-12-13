-- Sondeos asíncronos: latencia TCP, ventanas de tmux y telemetría por SSH.
local parser = require("mochi-ssh.config_parser")

local M = {}

local PROBE_TIMEOUT = 800
local MAX_INFLIGHT = 8

local function schedule(cb, ...)
  local args = { ... }
  vim.schedule(function()
    cb(unpack(args))
  end)
end

function M.probe(host, cb, opts)
  if host.proxy_jump then
    schedule(cb, "proxy")
    return function() end
  end
  local handle = assert(vim.uv.new_tcp())
  local timer = assert(vim.uv.new_timer())
  local done = false

  local function close()
    timer:stop()
    timer:close()
    pcall(function()
      handle:close()
    end)
  end

  local function finish(status, ms)
    if done then
      return
    end
    done = true
    close()
    schedule(cb, status, ms)
  end

  local start = vim.uv.hrtime()
  timer:start((opts and opts.timeout) or PROBE_TIMEOUT, 0, function()
    finish("fail")
  end)
  local port = host.port or 22
  -- libuv necesita una IP: se resuelve el nombre primero (y un DNS que falla es fail).
  vim.uv.getaddrinfo(host.hostname, port, { family = "inet" }, function(rerr, addrs)
    if done then
      return
    end
    if rerr ~= nil or not addrs or #addrs == 0 then
      finish("fail")
      return
    end
    handle:connect(addrs[1].addr, port, function(err)
      -- Puerto cerrado en un host vivo: rechazo, no caída.
      local refused = err ~= nil and tostring(err):find("CONNREFUSED", 1, true) ~= nil
      finish((err == nil or refused) and "ok" or "fail", math.floor((vim.uv.hrtime() - start) / 1e6))
    end)
  end)

  return function()
    if not done then
      done = true
      close()
    end
  end
end

function M.watch(hosts, cb, opts)
  local stopped, inflight = false, 0
  local queue, cancels = {}, {}
  local timer = assert(vim.uv.new_timer())

  local pump
  function pump()
    while not stopped and inflight < MAX_INFLIGHT and #queue > 0 do
      local host = table.remove(queue, 1)
      inflight = inflight + 1
      local cancel = M.probe(host, function(status, ms)
        inflight = inflight - 1
        cancels[host.id] = nil
        if not stopped then
          cb(host.id, status, ms)
        end
        pump()
      end)
      cancels[host.id] = cancel
    end
  end

  local function round()
    queue = {}
    for _, h in ipairs(hosts) do
      queue[#queue + 1] = h
    end
    pump()
  end

  round()
  timer:start((opts and opts.interval) or 30000, (opts and opts.interval) or 30000, vim.schedule_wrap(round))
  return function()
    stopped = true
    timer:stop()
    timer:close()
    for _, cancel in pairs(cancels) do
      cancel()
    end
    cancels = {}
    pump = function() end
  end
end

function M.tmux_windows(cb)
  if vim.env.TMUX == nil or vim.env.TMUX == "" then
    cb({})
    return
  end
  vim.system({ "tmux", "list-windows", "-F", "#{window_name}" }, { text = true }, function(res)
    local names = {}
    if res.code == 0 then
      for line in (res.stdout or ""):gmatch("[^\n]+") do
        names[line] = true
      end
    end
    vim.schedule(function()
      cb(names)
    end)
  end)
end

local TELEMETRY_SCRIPT = table.concat({
  [[free -m | awk 'NR==2 { printf "mem_used=%d mem_total=%d\n", $3, $2 }']],
  [[df -Pk / | awk 'NR==2 { printf "disk_used=%d disk_total=%d\n", $3, $2 }']],
  [[printf 'uptime=%s\n' "$(cut -d. -f1 /proc/uptime)"]],
  [[printf 'load=%s\n' "$(cut -d' ' -f1-3 /proc/loadavg)"]],
  [[printf 'docker=%s\n' "$(systemctl is-active docker 2>/dev/null || echo na)"]],
  [[printf 'zabbix-agent=%s\n' "$(systemctl is-active zabbix-agent 2>/dev/null || echo na)"]],
}, "; ")

-- Las opciones de ssh van antes del host: se quita el último argv y se repone.
function M.telemetry_args(host)
  local args = parser.ssh_args(host)
  local target = table.remove(args)
  vim.list_extend(args, { "-o", "BatchMode=yes", "-o", "ConnectTimeout=5" })
  table.insert(args, target)
  table.insert(args, TELEMETRY_SCRIPT)
  return args
end

local function parse_output(stdout)
  local data = { services = {} }
  for line in (stdout or ""):gmatch("[^\n]+") do
    local k, v = line:match("^([%w_%-]+)=(.*)$")
    if k then
      if k == "docker" or k == "zabbix-agent" then
        data.services[k] = v
      elseif k == "uptime" or k == "load" then
        data[k] = v
      else
        data[k] = tonumber(v) or v
      end
    end
  end
  return data
end

function M.telemetry(host, cb, opts)
  opts = opts or {}
  local args = opts.command or M.telemetry_args(host)
  local done = false
  local handle
  handle = vim.system(args, { text = true, timeout = opts.timeout or 10000 }, function(res)
    if done then
      return
    end
    done = true
    local ok = res.code == 0
    local payload
    if ok then
      payload = parse_output(res.stdout)
    else
      payload = (res.stderr or ""):gsub("%s+$", "")
      if payload == "" then
        payload = res.signal and "ssh no respondió: se agotó el tiempo" or "ssh falló sin mensaje"
      end
    end
    vim.schedule(function()
      cb(ok, payload)
    end)
  end)
  return function()
    if not done then
      done = true
      pcall(function()
        handle:kill(15)
      end)
    end
  end
end

return M
