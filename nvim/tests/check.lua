-- Verificación headless de mochi-ssh.
-- Corre con: nvim --headless -c 'lua local ok, err = xpcall(dofile, debug.traceback, "tests/check.lua"); if not ok then print(err); vim.cmd.cquit() end' -c 'qa!'
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path
vim.opt.rtp:append(".")

local tests = {}
local function test(name, fn)
  tests[#tests + 1] = { name = name, fn = fn }
end

-- Task 1: state file ----------------------------------------------------------
local state = require("mochi-ssh.state")
local tmp_state = vim.fn.tempname()
state.set_dir(tmp_state)

test("state arranca vacío y no rompe", function()
  assert(type(state.read()) == "table")
end)

test("update conserva claves ajenas y es atómico", function()
  state.update("tunnels", function() return { { pid = 1 } } end)
  state.update("recent", function() return { web01 = 10 } end)
  local s = state.read()
  assert(#s.tunnels == 1 and s.recent.web01 == 10)
  assert(#vim.fn.glob(tmp_state .. "/*.json.tmp", false, true) == 0)
end)

test("recent_ids ordena por uso y limita", function()
  state.touch_recent("a")
  state.touch_recent("b")
  state.touch_recent("a")
  assert(vim.deep_equal(state.recent_ids(1), { "a" }))
end)

-- Task 2: ssh config ----------------------------------------------------------
local parser = require("mochi-ssh.config_parser")

test("ssh config: Include, campos y comodines ignorados", function()
  local hosts, warns = parser.parse_ssh_config("tests/fixtures/ssh_config")
  assert(#hosts == 4 and #warns == 0, vim.inspect(warns))
  local by = {}
  for _, h in ipairs(hosts) do
    by[h.id] = h
  end
  assert(by.web01.hostname == "127.0.0.1" and by.web01.port == 2201)
  assert(by.web01.user == "deploy" and by.web01.key == "~/.ssh/vpn_key")
  assert(by.lab01.port == 2203 and by.lab01.file:match("config%.d/lab$"))
  assert(by.db01.proxy_jump == "bastion" and by.db01.user == "admin")
  assert(by.web01.line > 0 and by.bastion.port == 2202)
end)

test("ssh config: archivo ausente no rompe", function()
  local hosts, warns = parser.parse_ssh_config("/nope/ssh_config")
  assert(#hosts == 0 and #warns == 1)
end)

-- Task 3: inventarios y descubrimiento --------------------------------------
test("inventario ini: grupos y children", function()
  local hosts = parser.parse_inventory_ini("tests/fixtures/inventory.ini")
  local by = {}
  for _, h in ipairs(hosts) do
    by[h.id] = h
  end
  assert(by.stg01.groups[1] == "staging" and by.web01.groups[1] == "produccion")
  assert(by.stg01.port == 2204 and by.web01.hostname == "127.0.0.1")
end)

test("inventario yaml: subconjunto all.children", function()
  local hosts = parser.parse_inventory_yaml("tests/fixtures/hosts.yml")
  assert(#hosts == 1 and hosts[1].id == "cache01")
  assert(hosts[1].user == "redis" and hosts[1].port == 2205)
  assert(hosts[1].groups[1] == "cache")
end)

test("yaml inválido se ignora con aviso", function()
  local f = vim.fn.tempname() .. ".yml"
  vim.fn.writefile({ "all: [unclosed" }, f)
  local hosts, warns = parser.parse_inventory_yaml(f)
  assert(#hosts == 0 and #warns == 1)
end)

test("discover fusiona ssh + inventarios sin duplicar", function()
  local hosts = parser.discover({
    ssh_config = "tests/fixtures/ssh_config",
    inventory_paths = { "tests/fixtures/inventory.ini", "tests/fixtures/hosts.yml" },
    recent = { lab01 = 5 },
  })
  local by, count = {}, 0
  for _, h in ipairs(hosts) do
    count = count + 1
    by[h.id] = h
  end
  assert(count == 6, vim.inspect(vim.tbl_keys(by)))
  assert(by.web01.source == "ssh" and vim.tbl_contains(by.web01.groups, "produccion"))
  assert(by.stg01.source == "ansible" and by.stg01.port == 2204)
  assert(by.lab01.recent == 5 and by.stg01.recent == nil)
end)

test("ssh_args respeta puerto, usuario y proxy", function()
  local h = { hostname = "10.0.0.9", user = "root", port = 2222, proxy_jump = "bastion" }
  assert(vim.deep_equal(parser.ssh_args(h), { "ssh", "-p", "2222", "-l", "root", "-J", "bastion", "10.0.0.9" }))
  assert(vim.deep_equal(parser.ssh_args({ id = "web01", alias = "web01", hostname = "127.0.0.1", port = 22, source = "ssh" }), { "ssh", "web01" }))
end)

-- Task 4: latencia, tmux y telemetría ----------------------------------------
local health = require("mochi-ssh.health_check")
local srv = vim.uv.new_tcp()
srv:bind("127.0.0.1", 2201)
srv:listen(16, function() end)

test("probe: puerto abierto y puerto cerrado son ok; nombre inválido es fail", function()
  local got = {}
  health.probe({ hostname = "127.0.0.1", port = 2201 }, function(s) got.open = s end)
  health.probe({ hostname = "127.0.0.1", port = 2299 }, function(s) got.closed = s end)
  health.probe({ hostname = "no-such-host.invalid", port = 22 }, function(s) got.bad = s end)
  vim.wait(3000, function() return got.open and got.closed and got.bad end)
  assert(got.open == "ok" and got.closed == "ok" and got.bad == "fail", vim.inspect(got))
end)

test("probe: proxy_jump no abre socket", function()
  local status
  health.probe({ hostname = "127.0.0.1", port = 2299, proxy_jump = "bastion" }, function(s) status = s end)
  vim.wait(200, function() return status ~= nil end)
  assert(status == "proxy")
end)

test("watch sondea todos y se detiene", function()
  local got = {}
  local stop = health.watch({
    { id = "a", hostname = "127.0.0.1", port = 2201 },
    { id = "b", hostname = "127.0.0.1", port = 2299, proxy_jump = "bastion" },
  }, function(id, status) got[id] = status end)
  vim.wait(3000, function() return got.a and got.b end)
  stop()
  assert(got.a == "ok" and got.b == "proxy", vim.inspect(got))
end)

test("tmux_windows sin $TMUX no consulta", function()
  local saved = vim.env.TMUX
  vim.env.TMUX = ""
  local names = "sin respuesta"
  health.tmux_windows(function(n) names = n end)
  vim.wait(500, function() return names ~= "sin respuesta" end)
  vim.env.TMUX = saved
  assert(vim.deep_equal(names, {}))
end)

test("telemetría: parsea clave=valor de un comando falso", function()
  local fake = vim.fn.tempname()
  vim.fn.writefile({
    "#!/bin/sh",
    "printf 'uptime=3d\\nload=0.1\\nmem_used=100\\nmem_total=400\\ndisk_used=5\\ndisk_total=20\\ndocker=active\\nzabbix-agent=failed\\n'",
  }, fake)
  vim.fn.setfperm(fake, "rwxr-xr-x")
  local out
  health.telemetry({ id = "t", hostname = "x" }, function(ok, data) out = { ok = ok, data = data } end, { command = { fake } })
  vim.wait(3000, function() return out ~= nil end)
  assert(out and out.ok, vim.inspect(out))
  assert(out.data.services.docker == "active" and out.data.services["zabbix-agent"] == "failed")
  assert(out.data.mem_used == 100 and out.data.mem_total == 400)
  assert(out.data.load == "0.1")
end)

test("telemetría: comando que falla devuelve error", function()
  local fake = vim.fn.tempname()
  vim.fn.writefile({ "#!/bin/sh", "echo boom >&2; exit 3" }, fake)
  vim.fn.setfperm(fake, "rwxr-xr-x")
  local ok, err
  health.telemetry({ id = "t", hostname = "x" }, function(o, e) ok, err = o, e end, { command = { fake } })
  vim.wait(3000, function() return ok ~= nil end)
  assert(ok == false and tostring(err):find("boom", 1, true))
end)

-- Task 5: túneles -------------------------------------------------------------
test("túneles: descarta PID muerto y PID ajeno", function()
  local sleep = vim.system({ "bash", "-c", "exec -a ssh sleep 30" }, { detach = false })
  state.set_dir(vim.fn.tempname())
  state.update("tunnels", function()
    return {
      { pid = sleep.pid, host = "web01", kind = "L", spec = "8080:localhost:80" },
      { pid = 999999, host = "db01", kind = "D", spec = "1080" },
    }
  end)
  local alive = require("mochi-ssh.tunnels").list()
  vim.uv.kill(sleep.pid, 15)
  assert(#alive == 1 and alive[1].host == "web01", vim.inspect(alive))
end)

-- Task 6: ventana y primera pantalla -----------------------------------------
local app = require("mochi-ssh")
local check

local function open_app(overrides)
  vim.o.columns, vim.o.lines = 100, 30
  state.set_dir(vim.fn.tempname())
  state.touch_recent("lab01")
  check = Mochi.devkit.check()
  check.track_timers()
  app.setup(vim.tbl_extend("force", {
    ssh_config = "tests/fixtures/ssh_config",
    inventory_paths = { "tests/fixtures/inventory.ini", "tests/fixtures/hosts.yml" },
  }, overrides or {}))
  app.open()
end

local function dump_text()
  vim.wait(150, function()
    return false
  end)
  return table.concat(check.dump({ print = false }), "\n")
end

test("abre, dibuja hosts y cierra sin leaks", function()
  open_app()
  local text = dump_text()
  assert(text:find("web01", 1, true), text)
  assert(text:find("Inspector", 1, true), text)
  assert(text:find("Recientes", 1, true), text)
  assert(not text:find("OVERFLOW", 1, true), text)
  assert(not text:find("clipped", 1, true), text)
  app.close()
  vim.wait(80, function()
    return false
  end)
  local left = check.leaks()
  assert(left.views == 0 and (left.timers or 0) == 0, vim.inspect(left))
end)

test("80x24 no desborda", function()
  open_app()
  vim.o.columns, vim.o.lines = 80, 24
  vim.api.nvim_exec_autocmds("VimResized", {})
  vim.wait(120, function()
    return false
  end)
  local text = dump_text()
  assert(not text:find("OVERFLOW", 1, true), text)
  assert(not text:find("clipped", 1, true), text)
  app.close()
end)

test("sin hosts muestra estado vacío", function()
  vim.o.columns, vim.o.lines = 100, 30
  check = Mochi.devkit.check()
  app.setup({ ssh_config = "/nope/ssh_config", inventory_paths = {} })
  app.open()
  local text = dump_text()
  assert(text:find("No hay hosts", 1, true), text)
  app.close()
end)

-- Task 7: teclas, foco, filtro y ayuda ---------------------------------------
test("Tab mueve el foco al inspector y ? abre la ayuda", function()
  open_app()
  check.feed("<Tab>")
  local text = dump_text()
  assert(text:find("Acciones", 1, true), text)
  check.feed("?")
  assert(dump_text():find("Telemetría", 1, true))
  check.feed("?")
  app.close()
end)

test("j/k mueven la selección del host", function()
  open_app()
  local function selected_line(blob)
    for line in blob:gmatch("[^\n]+") do
      if line:find("▎", 1, true) then
        return line
      end
    end
  end
  local before = selected_line(dump_text())
  check.feed("j")
  local after = selected_line(dump_text())
  check.feed("k")
  local back = selected_line(dump_text())
  assert(before and after and before ~= after, vim.inspect({ before, after }))
  assert(back == before, vim.inspect({ before, back }))
  app.close()
end)

test("filtro reduce la lista y aplana grupos", function()
  open_app()
  check.feed("/web<CR>")
  local text = dump_text()
  assert(text:find("web01", 1, true), text)
  assert(not text:find("cache01", 1, true), text)
  assert(not text:find("Recientes", 1, true), text)
  app.close()
end)

test("q cierra el panel sin leaks", function()
  open_app()
  check.feed("q")
  assert(not app.is_open())
  vim.wait(80, function()
    return false
  end)
  local left = check.leaks()
  assert(left.views == 0 and (left.timers or 0) == 0, vim.inspect(left))
end)

-- Task 8: telemetría en el inspector -----------------------------------------
local FAKE_TELEMETRY = vim.fn.tempname()
vim.fn.writefile({
  "#!/bin/sh",
  [[printf '%s\n' 'uptime=3d' 'load=0.10 0.20 0.30' 'mem_used=100' 'mem_total=400' 'disk_used=5' 'disk_total=20' 'docker=active' 'zabbix-agent=failed']],
}, FAKE_TELEMETRY)
vim.fn.setfperm(FAKE_TELEMETRY, "rwxr-xr-x")

test("i dibuja telemetría con barras y servicios", function()
  open_app({ telemetry_command = { FAKE_TELEMETRY } })
  check.feed("/web01<CR>")
  check.feed("i")
  vim.wait(600, function()
    return false
  end)
  local text = dump_text()
  assert(text:find("uptime", 1, true), text)
  assert(text:find("RAM", 1, true), text)
  assert(text:find("docker", 1, true) and text:find("active", 1, true), text)
  assert(text:find("zabbix%-agent") and text:find("failed", 1, true), text)
  assert(not text:find("clipped", 1, true), text)
  vim.o.columns, vim.o.lines = 80, 24
  vim.api.nvim_exec_autocmds("VimResized", {})
  text = dump_text()
  assert(not text:find("clipped", 1, true), text)
  assert(not text:find("OVERFLOW", 1, true), text)
  app.close()
end)

test("telemetría fallida deja el error en el inspector", function()
  open_app({ telemetry_command = { "sh", "-c", "echo boom >&2; exit 3" } })
  check.feed("/web01<CR>")
  check.feed("i")
  vim.wait(600, function()
    return false
  end)
  local text = dump_text()
  assert(text:find("boom", 1, true), text)
  app.close()
end)

test("nombres largos se truncan sin desbordar", function()
  open_app({ ssh_config = "tests/fixtures/ssh_config_long", inventory_paths = {} })
  local text = dump_text()
  assert(text:find("…", 1, true), text)
  assert(not text:find("OVERFLOW", 1, true), text)
  vim.o.columns, vim.o.lines = 80, 24
  vim.api.nvim_exec_autocmds("VimResized", {})
  text = dump_text()
  assert(not text:find("OVERFLOW", 1, true), text)
  assert(not text:find("clipped", 1, true), text)
  app.close()
end)

-- Task 9: acciones ------------------------------------------------------------
test("conectar abre termopen con los argumentos del host", function()
  local got
  local real = vim.fn.termopen
  vim.fn.termopen = function(args)
    got = args
    return 1
  end
  app.connect({ id = "db01", hostname = "10.0.0.9", user = "admin", port = 2222 })
  vim.fn.termopen = real
  assert(vim.deep_equal(got, { "ssh", "-p", "2222", "-l", "admin", "10.0.0.9" }))
  vim.cmd("close")
end)

test("copiar arma el ssh -p ... sin tocar recientes", function()
  state.set_dir(vim.fn.tempname())
  assert(app.copy({ id = "web01", hostname = "h", user = "u", port = 2201 }))
  assert(vim.fn.getreg("+") == "ssh -p 2201 u@h", vim.fn.getreg("+"))
  assert(#state.recent_ids(5) == 0)
end)

test("editar abre el archivo en la línea del host", function()
  local host
  for _, candidate in ipairs(parser.parse_ssh_config("tests/fixtures/ssh_config")) do
    if candidate.id == "web01" then
      host = candidate
    end
  end
  app.edit(host)
  assert(vim.api.nvim_buf_get_name(0):match("ssh_config$"), vim.api.nvim_buf_get_name(0))
  assert(vim.fn.line(".") == host.line, vim.inspect({ vim.fn.line("."), host.line }))
end)

test("editar sin host abre el ssh config para crearlo", function()
  app.setup({ ssh_config = "/tmp/opencode/mochi-ssh-nuevo-config" })
  app.open()
  app.edit(nil)
  assert(vim.api.nvim_buf_get_name(0):match("mochi%-ssh%-nuevo%-config$"), vim.api.nvim_buf_get_name(0))
end)

test("tmux abre una ventana nombrada o selecciona la existente", function()
  local calls, listed = {}, ""
  app.setup({
    run = function(args, cb)
      table.insert(calls, args)
      if cb then
        cb({ code = 0, stdout = listed })
      end
    end,
  })
  local saved = vim.env.TMUX
  vim.env.TMUX = "/tmp/tmux-test,1,0"
  app.tmux({ id = "web01", alias = "web01", hostname = "127.0.0.1", port = 22, source = "ssh" })
  vim.wait(100, function()
    return false
  end)
  vim.env.TMUX = saved
  local last = calls[#calls]
  assert(last[1] == "tmux" and last[2] == "new-window" and last[4] == "web01", vim.inspect(calls))

  calls = {}
  listed = "web01\n"
  app.setup({
    run = function(args, cb)
      table.insert(calls, args)
      if cb then
        cb({ code = 0, stdout = listed })
      end
    end,
  })
  vim.env.TMUX = "/tmp/tmux-test,1,0"
  app.tmux({ id = "web01", alias = "web01", hostname = "127.0.0.1", port = 22, source = "ssh" })
  vim.wait(100, function()
    return false
  end)
  vim.env.TMUX = saved
  last = calls[#calls]
  assert(last[2] == "select-window" and last[4] == ":web01", vim.inspect(calls))
end)

test("sin tmux, la acción avisa y no ejecuta nada", function()
  local ran = false
  app.setup({ run = function() ran = true end })
  local saved = vim.env.TMUX
  vim.env.TMUX = ""
  app.tmux({ id = "web01", alias = "web01" })
  vim.env.TMUX = saved
  assert(ran == false)
end)

test("setup crea :MochiSSH y toggle abre y cierra", function()
  vim.o.columns, vim.o.lines = 100, 30
  app.setup({
    ssh_config = "tests/fixtures/ssh_config",
    inventory_paths = { "tests/fixtures/inventory.ini" },
  })
  assert(vim.fn.exists(":MochiSSH") == 2, vim.fn.exists(":MochiSSH"))
  vim.cmd("MochiSSH")
  assert(app.is_open())
  vim.cmd("MochiSSH")
  assert(not app.is_open())
end)

-- Revisión final: proxy en ssh_args, timeout legible, aviso ruidoso ---------
test("ssh_args de un host de ssh config pone -J antes del alias", function()
  local args = parser.ssh_args({ id = "db01", alias = "db01", source = "ssh", proxy_jump = "bastion" })
  assert(vim.deep_equal(args, { "ssh", "-J", "bastion", "db01" }), vim.inspect(args))
end)

test("telemetry_args pone las opciones antes del host y usa BatchMode", function()
  local args = require("mochi-ssh.health_check").telemetry_args({
    id = "web01",
    alias = "web01",
    source = "ssh",
    hostname = "127.0.0.1",
    port = 22,
  })
  local target
  for i, value in ipairs(args) do
    if value == "BatchMode=yes" then
      target = i
    end
  end
  assert(target and target < #args, vim.inspect(args))
  assert(args[#args - 1] == "web01", vim.inspect(args))
end)

test("telemetría sin respuesta avisa del tiempo agotado", function()
  local ok, err
  health.telemetry({ id = "t", hostname = "x" }, function(o, e)
    ok, err = o, e
  end, { command = { "sleep", "5" }, timeout = 100 })
  vim.wait(3000, function()
    return ok ~= nil
  end)
  assert(ok == false and type(err) == "string" and #err > 0, vim.inspect({ ok, err }))
end)

test("sin ssh config por defecto no ensucia el footer", function()
  local _, warnings = parser.discover({ inventory_paths = {}, cwd = "/tmp/opencode/no-inv" })
  for _, warning in ipairs(warnings) do
    assert(not warning:find("ssh/config", 1, true), vim.inspect(warnings))
  end
end)

-- Fase 2: túneles, SFTP, broadcast y marcas --------------------------------
test("túnel: arma ssh -N -L, guarda el PID y lo mata", function()
  state.set_dir(vim.fn.tempname())
  local spawned
  local sleep = vim.system({ "bash", "-c", "exec -a ssh sleep 30" })
  local pid = app.tunnel_add({ id = "web01", alias = "web01", hostname = "h", source = "ssh" }, "L", "8080:localhost:80", {
    spawn = function(args)
      spawned = args
      return sleep.pid
    end,
  })
  assert(pid == sleep.pid)
  assert(vim.tbl_contains(spawned, "-N") and vim.tbl_contains(spawned, "-L"), vim.inspect(spawned))
  assert(spawned[#spawned] == "web01", vim.inspect(spawned))
  local tunnels = require("mochi-ssh.tunnels")
  local alive = tunnels.list()
  assert(#alive == 1 and alive[1].spec == "8080:localhost:80", vim.inspect(alive))
  app.tunnel_kill(alive[1])
  vim.wait(500, function()
    return not tunnels.is_alive(sleep.pid)
  end)
  assert(#tunnels.list() == 0)
end)

test("túnel dinámico usa -D y valida la spec", function()
  state.set_dir(vim.fn.tempname())
  local spawned
  local pid = app.tunnel_add({ id = "web01", alias = "web01", hostname = "h", source = "ssh" }, "D", "1080", {
    spawn = function(args)
      spawned = args
      return 4242
    end,
  })
  assert(pid == 4242 and vim.tbl_contains(spawned, "-D"), vim.inspect(spawned))
  assert(app.tunnel_add({ id = "x", alias = "x", hostname = "h" }, "L", "sin-dos-puntos", { spawn = function() return 1 end }) == nil)
  assert(app.tunnel_add({ id = "x", alias = "x", hostname = "h" }, "D", "abc", { spawn = function() return 1 end }) == nil)
end)

test("SFTP arma la URL de netrw con alias o usuario", function()
  assert(app.sftp_url({ id = "web01", alias = "web01", hostname = "127.0.0.1", source = "ssh" }) == "scp://web01/")
  assert(app.sftp_url({ id = "cache01", hostname = "127.0.0.1", user = "redis", source = "ansible" }) == "scp://redis@127.0.0.1/")
end)

test("broadcast escribe la salida de cada host en un buffer", function()
  app.setup({
    exec = function(args, cb)
      cb({ code = 0, stdout = "ok desde " .. args[#args - 1] })
    end,
  })
  app.broadcast({
    { id = "a", alias = "a", hostname = "h1", source = "ssh" },
    { id = "b", alias = "b", hostname = "h2", source = "ssh" },
  }, "uptime")
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(text:find("ok desde a", 1, true), text)
  assert(text:find("ok desde b", 1, true), text)
  vim.cmd("close")
end)

test("Espacio marca hosts y el header los cuenta", function()
  open_app()
  check.feed(" ")
  local text = dump_text()
  assert(text:find("✓ 1", 1, true), text)
  check.feed(" ")
  text = dump_text()
  assert(not text:find("✓ 1", 1, true), text)
  app.close()
end)

test("f abre el modal de túneles y Esc lo cierra", function()
  open_app()
  check.feed("f")
  local text = dump_text()
  assert(text:find("Crear túnel", 1, true), text)
  assert(text:find("SOCKS5", 1, true), text)
  assert(not text:find("OVERFLOW", 1, true), text)
  assert(not text:find("clipped", 1, true), text)
  vim.o.columns, vim.o.lines = 80, 24
  vim.api.nvim_exec_autocmds("VimResized", {})
  text = dump_text()
  assert(not text:find("OVERFLOW", 1, true), text)
  assert(not text:find("clipped", 1, true), text)
  check.feed("<Esc>")
  text = dump_text()
  assert(not text:find("Crear túnel", 1, true), text)
  assert(app.is_open())
  app.close()
end)

test("x abre el modal de broadcast y cancela con Esc", function()
  open_app()
  check.feed("x")
  local text = dump_text()
  assert(text:find("Enviar", 1, true), text)
  assert(not text:find("OVERFLOW", 1, true), text)
  check.feed("<Esc>")
  text = dump_text()
  assert(not text:find("Enviar", 1, true), text)
  assert(app.is_open())
  app.close()
end)

-- Runner ----------------------------------------------------------------------
local failed = 0
for _, t in ipairs(tests) do
  local ok, err = xpcall(t.fn, debug.traceback)
  if ok then
    print("PASS " .. t.name)
  else
    failed = failed + 1
    print("FAIL " .. t.name .. "\n" .. tostring(err))
  end
end
assert(failed == 0, failed .. " test(s) fallaron")
print(("OK %d tests"):format(#tests))
