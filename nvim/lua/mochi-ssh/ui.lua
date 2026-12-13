-- Ventana y vista del panel. El estado vive en señales de mochi; nada bloquea.
local m = require("mochi")
local health = require("mochi-ssh.health_check")

local M = {}

local ELLIPSIS = {
  white_space = "nowrap",
  overflow_x = "hidden",
  text_overflow = "…",
}

local function fit(props)
  return vim.tbl_extend("force", props, ELLIPSIS)
end

local HEALTH_SYMBOL = {
  ok = { "●", "MochiOk" },
  fail = { "✗", "MochiErr" },
  proxy = { "◐", "MochiMuted" },
  pending = { "○", "MochiFaint" },
}

local function label_of(host)
  return table.concat({
    host.alias or host.id,
    host.hostname or "",
    host.user or "",
    table.concat(host.groups or {}, " "),
  }, " ")
end

local function build_sections(hosts, recent_ids, by_id)
  local sections, placed, groups = {}, {}, {}
  local recent = {}
  for _, id in ipairs(recent_ids or {}) do
    local host = by_id[id]
    if host and not placed[id] then
      recent[#recent + 1] = host
      placed[id] = true
    end
  end
  if #recent > 0 then
    sections[#sections + 1] = { title = "Recientes", hosts = recent }
  end
  for _, host in ipairs(hosts) do
    if not placed[host.id] then
      local name = (host.groups and host.groups[1]) or "ssh config"
      groups[name] = groups[name] or { title = name, hosts = {} }
      groups[name].hosts[#groups[name].hosts + 1] = host
      placed[host.id] = true
    end
  end
  local names = vim.tbl_keys(groups)
  table.sort(names)
  for _, name in ipairs(names) do
    sections[#sections + 1] = groups[name]
  end
  return sections
end

function M.open(app, on_close)
  local width = math.min(120, math.max(60, vim.o.columns - 8))
  local height = math.min(34, math.max(16, vim.o.lines - 6))
  local win = Mochi.window({
    width = width,
    height = height,
    border = "rounded",
    title = " MochiSSH ",
    title_pos = "center",
    dim = true,
    enter = true,
    wo = {
      winhighlight = "NormalFloat:MochiNormal,FloatBorder:MochiBorder,FloatTitle:MochiTitle",
    },
  })
  local view = Mochi.view(win, { hide_cursor = true, snap = false, press_key = false })

  local filter = m.signal("")
  local pane = m.signal("hosts")
  local help = m.signal(false)
  local status = m.signal(nil)
  local selected = m.signal(app.hosts[1] and app.hosts[1].id)
  local action_index = m.signal(1)
  local offset = m.signal(1)
  local health_map = m.signal({})
  local tmux_names = m.signal({})
  local telemetry = m.signal({ state = "idle" })
  local marked = m.signal({})
  local modal = m.signal(nil)
  local tunnel_kind = m.signal("L")
  local tunnel_spec = m.signal("")
  local broadcast_cmd = m.signal("")
  local tunnels = m.signal(app.tunnels or {})
  local input
  local close
  local cancel_telemetry = function() end
  local stop_health = function() end

  local by_id = {}
  for _, host in ipairs(app.hosts) do
    by_id[host.id] = host
  end

  -- Filas de la lista: ventana menos header, footer y borde de tarjeta.
  local function list_rows()
    return math.max(3, view:rows() - 6)
  end

  local function current()
    return by_id[selected()]
  end

  local function host_health(id)
    return health_map()[id] or { status = "pending" }
  end

  local sections = m.memo(function()
    local query = filter()
    if query ~= "" then
      local items = {}
      for _, host in ipairs(app.hosts) do
        items[#items + 1] = { id = host.id, label = label_of(host) }
      end
      local hosts = {}
      for _, entry in ipairs(Mochi.picker.filter(items, query)) do
        hosts[#hosts + 1] = by_id[entry.item.id]
      end
      return { { title = nil, hosts = hosts } }
    end
    return build_sections(app.hosts, app.recent_ids, by_id)
  end)

  local entries = m.memo(function()
    local out = {}
    for _, section in ipairs(sections()) do
      if section.title then
        out[#out + 1] = { kind = "group", title = section.title }
      end
      for _, host in ipairs(section.hosts) do
        out[#out + 1] = { kind = "host", host = host, id = host.id }
      end
    end
    return out
  end)

  local function host_positions()
    local positions = {}
    for index, entry in ipairs(entries()) do
      if entry.kind == "host" then
        positions[#positions + 1] = { index = index, id = entry.id }
      end
    end
    return positions
  end

  local function move(step)
    local positions = host_positions()
    if #positions == 0 then
      return
    end
    local at = 1
    for i, position in ipairs(positions) do
      if position.id == selected() then
        at = i
        break
      end
    end
    at = (at - 1 + step) % #positions + 1
    selected(positions[at].id)
  end

  m.effect(function()
    local index
    for _, position in ipairs(host_positions()) do
      if position.id == selected() then
        index = position.index
        break
      end
    end
    if not index then
      return
    end
    local first = offset()
    if index < first then
      offset(index)
    elseif index > first + list_rows() - 1 then
      offset(index - list_rows() + 1)
    end
  end)

  m.effect(function()
    sections()
    local positions = host_positions()
    local found = false
    for _, position in ipairs(positions) do
      if position.id == selected() then
        found = true
        break
      end
    end
    if not found then
      selected(positions[1] and positions[1].id)
    end
  end)

  local function make_card(title, focused, extra, children)
    local props = {
      position = "relative",
      border = "rounded",
      border_style = function()
        return focused() and "MochiAccent" or "MochiBorder"
      end,
      padding = { 0, 1 },
      overflow_x = "hidden",
      m.block({
        title,
        position = "absolute",
        top = 0,
        left = 2,
        style = function()
          return focused() and "MochiAccent" or "MochiTitle"
        end,
      }),
    }
    for key, value in pairs(extra or {}) do
      props[key] = value
    end
    for _, child in ipairs(children or {}) do
      props[#props + 1] = child
    end
    return m.block(props)
  end

  local function row(entry)
    local host = entry.host
    local is_selected = function()
      return selected() == entry.id
    end
    local badge = function(map)
      return function()
        return map[host.alias] and true or false
      end
    end
    return m.button({
      width = "full",
      on_press = function()
        selected(entry.id)
      end,
      on_hover = function(hovered)
        if hovered then
          selected(entry.id)
        end
      end,
      style = function()
        return is_selected() and "MochiSelected" or nil
      end,
      m.flex({
        gap = 1,
        m.inline({
          function()
            if is_selected() then
              return "▎"
            end
            return marked()[entry.id] and "✓" or " "
          end,
          style = function()
            if is_selected() then
              return "MochiSelectedBar"
            end
            return marked()[entry.id] and "MochiOk" or nil
          end,
        }),
        m.inline({
          function()
            return HEALTH_SYMBOL[host_health(entry.id).status][1]
          end,
          style = function()
            return HEALTH_SYMBOL[host_health(entry.id).status][2]
          end,
        }),
        m.block(fit({
          host.alias or host.id,
          grow = 1,
          basis = 0,
          min_width = 0,
          style = "MochiStrong",
        })),
        m.block(fit({
          table.concat({ host.hostname, host.port }, ":"),
          max_width = 20,
          style = "MochiMuted",
        })),
        m.inline({
          function()
            return tmux_names()[host.alias] and " tmux " or ""
          end,
          style = "MochiInfoBadge",
        }),
        m.inline({
          function()
            for _, tunnel in ipairs(tunnels()) do
              if tunnel.host == (host.alias or host.id) then
                return " tun "
              end
            end
            return ""
          end,
          style = "MochiWarnBadge",
        }),
      }),
    })
  end

  local function list_content()
    local out = {}
    local all = entries()
    local first = math.max(1, math.min(offset(), math.max(1, #all - list_rows() + 1)))
    for index = first, math.min(#all, first + list_rows() - 1) do
      local entry = all[index]
      if entry.kind == "group" then
        out[#out + 1] = m.block(fit({ "▾ " .. entry.title, style = "MochiMuted" }))
      else
        out[#out + 1] = row(entry)
      end
    end
    return out
  end

  local function field(label, value)
    return m.show(function()
      local host = current()
      return host ~= nil and value(host) ~= nil
    end, m.flex({
      gap = 1,
      m.block(fit({ label, width = 11, style = "MochiMuted" })),
      m.block(fit({
        function()
          local host = current()
          return host and value(host) or ""
        end,
        grow = 1,
        basis = 0,
        min_width = 0,
      })),
    }))
  end

  local function telemetry_row(label, value)
    return m.flex({
      gap = 1,
      m.block(fit({ label, width = 7, style = "MochiMuted" })),
      m.block(fit({ value, grow = 1, basis = 0, min_width = 0 })),
    })
  end

  local function bar_row(label, used, total)
    return m.flex({
      gap = 1,
      m.block({ label, width = 5, style = "MochiMuted" }),
      m.progress({
        grow = 1,
        basis = 0,
        value = function()
          local data = telemetry().data
          if not data or not data[used] or not data[total] or data[total] == 0 then
            return nil
          end
          return data[used] / data[total]
        end,
        style = "MochiAccent",
        track = "MochiTrack",
      }),
      m.inline({
        function()
          local data = telemetry().data
          if not data or not data[used] or not data[total] or data[total] == 0 then
            return "   "
          end
          return string.format(" %d%% ", math.floor(data[used] / data[total] * 100))
        end,
        style = "MochiMuted",
      }),
    })
  end

  local function service_row(name)
    return m.show(function()
      return ((telemetry().data or {}).services or {})[name] ~= nil
    end, m.flex({
      gap = 1,
      m.block(fit({ name, width = 12, style = "MochiMuted" })),
      m.inline({
        function()
          local services = (telemetry().data or {}).services or {}
          if not services[name] then
            return ""
          end
          return " " .. services[name] .. " "
        end,
        style = function()
          local services = (telemetry().data or {}).services or {}
          if services[name] == "active" then
            return "MochiOkBadge"
          elseif services[name] and services[name] ~= "na" then
            return "MochiErrBadge"
          end
          return "MochiMuted"
        end,
      }),
    }))
  end

  local function request_telemetry()
    local host = current()
    if not host or telemetry().state == "loading" then
      return
    end
    if telemetry().state == "ok" or telemetry().state == "error" then
      telemetry({ state = "idle" })
      return
    end
    cancel_telemetry()
    telemetry({ state = "loading" })
    cancel_telemetry = health.telemetry(host, function(ok, payload)
      if ok then
        telemetry({ state = "ok", data = payload })
      else
        telemetry({ state = "error", err = payload })
        status(payload)
      end
    end, { command = app.telemetry_command })
  end

  local function telemetry_panel()
    return m.block({
      m.show(function()
        return telemetry().state == "idle"
      end, m.block("Sin telemetría todavía", "MochiFaint")),
      m.show(function()
        return telemetry().state == "loading"
      end, m.flex({ gap = 1, m.loader({ name = "dots", style = "MochiAccent" }), m.inline("consultando…", "MochiMuted") })),
      m.show(function()
        return telemetry().state == "error"
      end, m.block(fit({ function()
        return telemetry().err or "ssh falló"
      end, style = "MochiErr" }))),
      m.show(function()
        return telemetry().state == "ok"
      end, m.block({
        telemetry_row("uptime", function()
          return (telemetry().data or {}).uptime or ""
        end),
        telemetry_row("carga", function()
          return (telemetry().data or {}).load or ""
        end),
        bar_row("RAM", "mem_used", "mem_total"),
        bar_row("disco", "disk_used", "disk_total"),
        service_row("docker"),
        service_row("zabbix-agent"),
      })),
    })
  end

  local actions = {
    { key = "i", label = "Telemetría", run = request_telemetry },
    { key = "↵", label = "Conectar", run = function()
      if app.actions and app.actions.connect then
        app.actions.connect(current())
      end
    end },
    { key = "t", label = "tmux", run = function()
      if app.actions and app.actions.tmux then
        app.actions.tmux(current())
      end
    end },
    { key = "c", label = "Copiar ssh", run = function()
      if app.actions and app.actions.copy then
        app.actions.copy(current())
      end
    end },
    { key = "e", label = "Editar config", run = function()
      if app.actions and app.actions.edit then
        app.actions.edit(current())
      end
    end },
    { key = "f", label = "Túneles", run = function()
      modal("tunnels")
    end },
    { key = "s", label = "SFTP", run = function()
      if app.actions and app.actions.sftp then
        app.actions.sftp(current())
      end
    end },
    { key = "x", label = "Broadcast", run = function()
      modal("broadcast")
    end },
  }

  local action_rows = {}
  for index, action in ipairs(actions) do
    local is_selected = function()
      return pane() == "actions" and action_index() == index
    end
    action_rows[index] = m.button({
      width = "full",
      on_press = function()
        pane("actions")
        action_index(index)
        action.run()
      end,
      on_hover = function(hovered)
        if hovered then
          pane("actions")
          action_index(index)
        end
      end,
      style = function()
        return is_selected() and "MochiSelected" or nil
      end,
      m.flex({
        gap = 1,
        m.inline({
          function()
            return is_selected() and "▎" or " "
          end,
          style = function()
            return is_selected() and "MochiSelectedBar" or nil
          end,
        }),
        m.inline({
          " " .. action.key .. " ",
          style = function()
            return is_selected() and "MochiKey" or "MochiKeyLabel"
          end,
        }),
        m.inline(action.label),
      }),
    })
  end

  local inspector_children = {}
  if #app.hosts > 0 then
    inspector_children[#inspector_children + 1] = m.show(function()
      return telemetry().state == "idle"
    end, m.block({
      field("HostName", function(host)
        return host.hostname
      end),
      field("Usuario", function(host)
        return host.user
      end),
      field("Puerto", function(host)
        return host.port and tostring(host.port)
      end),
      field("ProxyJump", function(host)
        return host.proxy_jump
      end),
      field("Llave", function(host)
        return host.key
      end),
      field("Grupo", function(host)
        local groups = host.groups or {}
        return #groups > 0 and table.concat(groups, ", ") or nil
      end),
    }))
    inspector_children[#inspector_children + 1] = m.show(function()
      return telemetry().state ~= "idle"
    end, telemetry_panel())
    inspector_children[#inspector_children + 1] = m.block(fit({ "Acciones", style = "MochiMuted" }))
    for _, action_row in ipairs(action_rows) do
      inspector_children[#inspector_children + 1] = action_row
    end
  end

  local hosts_card = make_card("Hosts", function()
      return pane() == "hosts"
  end, { min_width = 0, grow = 1, basis = 0 }, {
    m.block(function()
      if #app.hosts == 0 then
        return m.flex({
          direction = "column",
          justify = "center",
          align = "center",
          height = list_rows(),
          m.block("No hay hosts", "MochiStrong"),
          m.block("en ~/.ssh/config ni en el inventario", "MochiMuted"),
          m.block("e  Editar config", "MochiTitle"),
        })
      end
      return list_content()
    end),
  })

  local body
  if #app.hosts == 0 then
    body = m.flex({ grow = 1, basis = 0, hosts_card })
  else
    body = m.grid({
      grow = 1,
      basis = 0,
      columns = { "3fr", "2fr" },
      gap = { 0, 2 },
      hosts_card,
      make_card("Inspector", function()
        return pane() == "actions"
      end, { min_width = 0 }, inspector_children),
    })
  end

  local function refresh_tunnels()
    if app.actions and app.actions.list_tunnels then
      tunnels(app.actions.list_tunnels())
    end
  end

  local function target_hosts()
    local list = {}
    for _, host in ipairs(app.hosts) do
      if marked()[host.id] then
        list[#list + 1] = host
      end
    end
    if #list == 0 and current() then
      list[1] = current()
    end
    return list
  end

  local function create_tunnel()
    local host = current()
    if not host then
      status("elegí un host primero")
      return
    end
    local pid = app.actions
      and app.actions.tunnel_add
      and app.actions.tunnel_add(host, tunnel_kind(), tunnel_spec())
    if not pid then
      status("spec inválida: 8080:localhost:80 para L, 1080 para D")
      return
    end
    refresh_tunnels()
    tunnel_spec("")
    modal(nil)
    status("túnel abierto (PID " .. tostring(pid) .. ")")
  end

  local function send_broadcast()
    local hosts = target_hosts()
    local command = broadcast_cmd()
    if #hosts == 0 then
      status("elegí un host")
      return
    end
    if command == "" then
      status("escribí un comando")
      return
    end
    modal(nil)
    close()
    if app.actions and app.actions.broadcast then
      app.actions.broadcast(hosts, command)
    end
  end

  local function modal_block(title, children)
    local props = {
      position = "absolute",
      top = 2,
      left = 2,
      z = 30,
      width = function()
        return math.min(82, view:columns() - 10)
      end,
      border = "rounded",
      border_style = "MochiAccent",
      padding = { 0, 2 },
      style = "MochiSurface",
      m.flex({ justify = "between", m.inline(title, "MochiTitle"), m.inline("esc", "MochiFaint") }),
    }
    for _, child in ipairs(children) do
      props[#props + 1] = child
    end
    return m.block(props)
  end

  local tunnel_rows = m.block(function()
    local list = tunnels()
    if #list == 0 then
      return m.block("Sin túneles", "MochiFaint")
    end
    local rows = {}
    for _, tunnel in ipairs(list) do
      rows[#rows + 1] = m.flex({
        gap = 1,
        m.block(fit({
          ("%s · %s -%s %s"):format(tunnel.host, tostring(tunnel.pid), tunnel.kind, tunnel.spec),
          grow = 1,
          basis = 0,
          style = "MochiText",
        })),
        m.button({
          " Matar ",
          style = "MochiErrBadge",
          on_press = function()
            if app.actions and app.actions.tunnel_kill then
              app.actions.tunnel_kill(tunnel)
            end
            refresh_tunnels()
          end,
        }),
      })
    end
    return m.block(rows)
  end)

  local tunnels_panel = m.show(function()
    return modal() == "tunnels"
  end, modal_block("Túneles", {
    tunnel_rows,
    m.newl(),
    m.flex({
      gap = 1,
      m.button({
        "[L] Local",
        style = function()
          return tunnel_kind() == "L" and "MochiKey" or "MochiKeyLabel"
        end,
        on_press = function()
          tunnel_kind("L")
        end,
      }),
      m.button({
        "[D] SOCKS5",
        style = function()
          return tunnel_kind() == "D" and "MochiKey" or "MochiKeyLabel"
        end,
        on_press = function()
          tunnel_kind("D")
        end,
      }),
    }),
    m.input({
      value = tunnel_spec,
      placeholder = " 8080:localhost:80  ·  D: 1080 ",
      height = 1,
      border = "rounded",
      focus_border_style = "MochiAccent",
      auto_focus = true,
      on_change = function(value)
        tunnel_spec(value)
      end,
      on_submit = create_tunnel,
      on_cancel = function()
        modal(nil)
      end,
    }),
    m.button({ " Crear túnel ", style = "MochiKey", on_press = create_tunnel }),
  }))

  local broadcast_panel = m.show(function()
    return modal() == "broadcast"
  end, modal_block("Broadcast", {
    m.block(fit({
      function()
        local names = {}
        for _, host in ipairs(target_hosts()) do
          names[#names + 1] = host.alias or host.id
        end
        return "a " .. table.concat(names, ", ")
      end,
      style = "MochiMuted",
    })),
    m.input({
      value = broadcast_cmd,
      placeholder = " uptime · docker ps · tail -n 50 /var/log/syslog ",
      height = 1,
      border = "rounded",
      focus_border_style = "MochiAccent",
      auto_focus = true,
      on_change = function(value)
        broadcast_cmd(value)
      end,
      on_submit = send_broadcast,
      on_cancel = function()
        modal(nil)
      end,
    }),
    m.button({ " Enviar ", style = "MochiKey", on_press = send_broadcast }),
  }))

  local header = m.flex({
    height = 1,
    padding = { 0, 1 },
    align = "center",
    m.input({
      value = filter,
      placeholder = " filtrar hosts ",
      grow = 1,
      basis = 0,
      height = 1,
      on_change = function(value)
        filter(value)
      end,
      on_submit = function()
        if input then
          input.blur()
        end
      end,
      on_cancel = function()
        if input then
          input.blur()
        end
      end,
      ref = function(handle)
        input = handle
      end,
    }),
    m.inline({
      function()
        local tmux_count = 0
        for _ in pairs(tmux_names()) do
          tmux_count = tmux_count + 1
        end
        local marks = 0
        for _ in pairs(marked()) do
          marks = marks + 1
        end
        return string.format(
          " ● %d túneles · ● %d tmux%s ",
          #tunnels(),
          tmux_count,
          marks > 0 and (" · ✓ " .. marks) or ""
        )
      end,
      style = "MochiMuted",
    }),
  })

  local footer = m.block({
    height = 1,
    padding = { 0, 1 },
    m.block(fit({
      function()
        if status() then
          return status()
        end
        if app.warnings and #app.warnings > 0 then
          return app.warnings[1]
        end
        return string.format("%d hosts", #app.hosts)
      end,
      style = "MochiFaint",
    })),
  })

  local help_panel = m.show(help, m.block({
    position = "absolute",
    top = 2,
    left = 4,
    z = 20,
    border = "rounded",
    border_style = "MochiAccent",
    padding = { 0, 2 },
    style = "MochiSurface",
    m.block("Teclas", "MochiTitle"),
    m.block("j / k      mover", "MochiText"),
    m.block("<Tab>      lista ↔ inspector", "MochiText"),
    m.block("<CR>       conectar", "MochiText"),
    m.block("/          filtrar", "MochiText"),
    m.block("i          Telemetría", "MochiText"),
    m.block("t c e      tmux copiar editar", "MochiText"),
    m.block("f s x      túneles SFTP broadcast", "MochiText"),
    m.block("<Space>    marcar host para x", "MochiText"),
    m.block("? q        ayuda cerrar", "MochiText"),
  }))

  view:render(m.flex({
    direction = "column",
    height = function()
      return view:rows()
    end,
    position = "relative",
    header,
    body,
    footer,
    tunnels_panel,
    broadcast_panel,
    help_panel,
  }))

  local closed = false
  close = function()
    if closed then
      return
    end
    closed = true
    cancel_telemetry()
    stop_health()
    if on_close then
      on_close()
    end
    view:destroy()
    win:close()
  end

  stop_health = health.watch(app.hosts, function(id, state, ms)
    health_map(function(map)
      -- Tabla nueva: la señal compara por identidad y no repintaría una mutada.
      local next_map = vim.tbl_extend("force", {}, map)
      next_map[id] = { status = state, ms = ms }
      return next_map
    end)
  end)
  health.tmux_windows(function(names)
    tmux_names(names)
  end)

  win:on("WinClosed", close, { win = true })
  local function free()
    return modal() == nil
  end
  win:map("n", "j", function()
    if not free() then
      return
    end
    if pane() == "hosts" then
      move(1)
    else
      action_index(math.min(#actions, action_index() + 1))
    end
  end)
  win:map("n", "k", function()
    if not free() then
      return
    end
    if pane() == "hosts" then
      move(-1)
    else
      action_index(math.max(1, action_index() - 1))
    end
  end)
  win:map("n", "<Tab>", function()
    if not free() then
      return
    end
    pane(pane() == "hosts" and "actions" or "hosts")
  end)
  win:map("n", "<S-Tab>", function()
    if not free() then
      return
    end
    pane(pane() == "hosts" and "actions" or "hosts")
  end)
  win:map("n", "<CR>", function()
    if not free() then
      return
    end
    if pane() == "actions" then
      actions[action_index()].run()
    elseif current() and app.actions and app.actions.connect then
      app.actions.connect(current())
    end
  end)
  win:map("n", "/", function()
    if input and free() then
      input.focus()
    end
  end)
  win:map("n", "i", function()
    if free() then
      request_telemetry()
    end
  end)
  win:map("n", "t", function()
    if free() and app.actions and app.actions.tmux then
      app.actions.tmux(current())
    end
  end)
  win:map("n", "c", function()
    if free() and app.actions and app.actions.copy then
      app.actions.copy(current())
    end
  end)
  win:map("n", "e", function()
    if free() and app.actions and app.actions.edit then
      app.actions.edit(current())
    end
  end)
  win:map("n", "f", function()
    if free() then
      refresh_tunnels()
      modal("tunnels")
    end
  end)
  win:map("n", "s", function()
    if free() and app.actions and app.actions.sftp then
      app.actions.sftp(current())
    end
  end)
  win:map("n", "x", function()
    if free() then
      modal("broadcast")
    end
  end)
  win:map("n", "<Space>", function()
    if not free() then
      return
    end
    local id = selected()
    if not id then
      return
    end
    marked(function(map)
      local next_map = vim.tbl_extend("force", {}, map)
      if next_map[id] then
        next_map[id] = nil
      else
        next_map[id] = true
      end
      return next_map
    end)
  end)
  win:map("n", "?", function()
    if free() then
      help(not help())
    end
  end)
  win:map("n", "q", close)
  win:map("n", "<Esc>", function()
    if modal() then
      modal(nil)
    elseif help() then
      help(false)
    else
      close()
    end
  end)

  return {
    close = close,
    win = win,
    view = view,
    set_status = status,
  }
end

return M
