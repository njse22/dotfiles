-- Descubrimiento de hosts: ~/.ssh/config e inventarios Ansible.
local M = {}

local function unhome(path)
  if path:sub(1, 2) == "~/" then
    return vim.fn.expand(path)
  end
  return path
end

-- Junta las líneas del archivo y de sus Include, en orden, con archivo y línea.
local function read_entries(path, depth, out, warnings)
  if depth > 5 then
    warnings[#warnings + 1] = "Include demasiado profundo: " .. path
    return
  end
  local file = unhome(path)
  local f = io.open(file, "r")
  if not f then
    warnings[#warnings + 1] = "no se pudo leer " .. path
    return
  end
  local dir = vim.fn.fnamemodify(file, ":h")
  local pending, lnum = nil, 0
  for raw in f:lines() do
    lnum = lnum + 1
    local line = (pending or "") .. raw
    pending = nil
    if line:match("\\%s*$") then
      pending = line:gsub("\\%s*$", " ")
    else
      local body = line:gsub("#.*$", "")
      local key, value = body:match("^%s*(%S+)%s*(.-)%s*$")
      if key then
        local k = key:lower()
        if k == "include" then
          for _, inc in ipairs(vim.split(value, "%s+", { trimempty = true })) do
            local pattern = inc
            if not pattern:match("^/") and not pattern:match("^~/") then
              pattern = dir .. "/" .. pattern
            end
            for _, match in ipairs(vim.fn.glob(unhome(pattern), false, true)) do
              read_entries(match, depth + 1, out, warnings)
            end
          end
        else
          out[#out + 1] = { key = k, value = value, file = file, line = lnum }
        end
      end
    end
  end
  f:close()
end

local SSH_FIELDS = {
  hostname = "hostname",
  user = "user",
  port = "port",
  identityfile = "key",
  proxyjump = "proxy_jump",
}

function M.parse_ssh_config(path)
  local entries, warnings = {}, {}
  read_entries(path, 0, entries, warnings)
  local hosts, current = {}, {}
  local seen = setmetatable({}, { __mode = "k" })

  for _, e in ipairs(entries) do
    if e.key == "host" then
      current = {}
      for _, pattern in ipairs(vim.split(e.value, "%s+", { trimempty = true })) do
        if not pattern:match("[%*%?!]") then
          local h = {
            id = pattern,
            alias = pattern,
            hostname = nil,
            user = nil,
            port = nil,
            key = nil,
            proxy_jump = nil,
            groups = {},
            vars = {},
            source = "ssh",
            file = e.file,
            line = e.line,
          }
          hosts[#hosts + 1] = h
          current[#current + 1] = h
        end
      end
    elseif e.key == "match" then
      current = {}
    else
      local field = SSH_FIELDS[e.key]
      if field then
        for _, h in ipairs(current) do
          seen[h] = seen[h] or {}
          if not seen[h][field] then
            seen[h][field] = true
            h[field] = field == "port" and tonumber(e.value) or e.value
          end
        end
      end
    end
  end

  for _, h in ipairs(hosts) do
    h.hostname = h.hostname or h.alias
    h.port = h.port or 22
  end
  return hosts, warnings
end

local function new_inventory_host(name, file)
  return {
    id = name,
    alias = name,
    hostname = name,
    port = 22,
    groups = {},
    vars = {},
    source = "ansible",
    file = file,
    line = 0,
  }
end

local function apply_var(h, k, v)
  if k == "ansible_host" then
    h.hostname = v
  elseif k == "ansible_user" then
    h.user = v
  elseif k == "ansible_port" then
    h.port = tonumber(v) or h.port
  elseif k == "ansible_ssh_private_key_file" then
    h.key = v
  else
    h.vars[k] = v
  end
end

function M.parse_inventory_ini(path)
  local file = unhome(path)
  if vim.fn.filereadable(file) == 0 then
    return {}, { "no se pudo leer " .. path }
  end
  local hosts, by_id, groups = {}, {}, {}
  local current

  local function group(name)
    groups[name] = groups[name] or { name = name, hosts = {}, children = {} }
    return groups[name]
  end

  for _, raw in ipairs(vim.fn.readfile(file)) do
    local line = raw:gsub("[#;].*$", ""):gsub("^%s+", ""):gsub("%s+$", "")
    local section = line:match("^%[(.-)%]$")
    if section then
      local name, kind = section:match("^(.-):(%a+)$")
      if not name then
        name, kind = section, "hosts"
      end
      current = group(name)
      current.kind = kind
    elseif current and line ~= "" and current.kind ~= "vars" then
      local tokens = vim.split(line, "%s+", { trimempty = true })
      if current.kind == "children" then
        table.insert(current.children, tokens[1])
      else
        local name = table.remove(tokens, 1)
        local h = by_id[name]
        if not h then
          h = new_inventory_host(name, file)
          by_id[name] = h
          hosts[#hosts + 1] = h
        end
        for _, tok in ipairs(tokens) do
          local k, v = tok:match("^([%w_]+)=(.*)$")
          if k then
            apply_var(h, k, v)
          end
        end
        if not vim.tbl_contains(h.groups, current.name) then
          table.insert(h.groups, current.name)
        end
        table.insert(current.hosts, name)
      end
    end
  end

  -- Grupos hijos: sus hosts heredan también el grupo padre (hasta 5 niveles).
  for _ = 1, 5 do
    for _, g in pairs(groups) do
      for _, child in ipairs(g.children) do
        local cg = groups[child]
        if cg then
          for _, id in ipairs(cg.hosts) do
            local h = by_id[id]
            if h and not vim.tbl_contains(h.groups, g.name) then
              table.insert(h.groups, g.name)
            end
          end
        end
      end
    end
  end

  return hosts, {}
end

-- YAML por indentación, solo mapas de escalares: lo que usan los inventarios.
local function parse_yaml_map(lines, i, indent)
  local out = {}
  while i <= #lines do
    local raw = lines[i]
    if raw:match("^%s*$") or raw:match("^%s*#") then
      i = i + 1
    else
      local ind = #raw:match("^%s*")
      if ind < indent then
        break
      end
      if ind > indent then
        error("indentación inesperada")
      end
      local key, value = raw:match("^%s*([^:%s][^:]*):%s*(.*)$")
      if not key then
        error("línea no soportada: " .. raw)
      end
      key = key:gsub("%s+$", "")
      if value == "" then
        local child
        child, i = parse_yaml_map(lines, i + 1, indent + 2)
        out[key] = child
      else
        if value:match("^%[") or value:match("^{") or value:match("^[&*|>]") then
          error("yaml no soportado: " .. raw)
        end
        out[key] = value:gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1")
        i = i + 1
      end
    end
  end
  return out, i
end

function M.parse_inventory_yaml(path)
  local file = unhome(path)
  if vim.fn.filereadable(file) == 0 then
    return {}, { "no se pudo leer " .. path }
  end
  local ok, doc = pcall(parse_yaml_map, vim.fn.readfile(file), 1, 0)
  if not ok or type(doc) ~= "table" or type(doc.all) ~= "table" or type(doc.all.children) ~= "table" then
    return {}, { "hosts.yml no soportado: " .. path }
  end
  local hosts = {}
  for group_name, group in pairs(doc.all.children) do
    if type(group) == "table" and type(group.hosts) == "table" then
      for name, vars in pairs(group.hosts) do
        if type(vars) == "table" then
          local h = new_inventory_host(name, file)
          h.groups = { group_name }
          for k, v in pairs(vars) do
            apply_var(h, k, tostring(v))
          end
          hosts[#hosts + 1] = h
        end
      end
    end
  end
  table.sort(hosts, function(a, b)
    return a.id < b.id
  end)
  return hosts, {}
end

local MERGE_FIELDS = { "hostname", "user", "port", "key", "proxy_jump" }

function M.merge(target, extra)
  for _, field in ipairs(MERGE_FIELDS) do
    if target[field] == nil then
      target[field] = extra[field]
    end
  end
  for _, g in ipairs(extra.groups or {}) do
    if not vim.tbl_contains(target.groups, g) then
      table.insert(target.groups, g)
    end
  end
  for k, v in pairs(extra.vars or {}) do
    if target.vars[k] == nil then
      target.vars[k] = v
    end
  end
  if target.file == nil then
    target.file, target.line = extra.file, extra.line
  end
end

function M.find_inventories(cwd)
  local dir = cwd or vim.fn.getcwd()
  local found = {}
  for _, name in ipairs({ "inventory.ini", "hosts.yml", "hosts.yaml" }) do
    local p = dir .. "/" .. name
    if vim.fn.filereadable(p) == 1 then
      table.insert(found, p)
    end
  end
  for _, p in ipairs(vim.fn.glob(dir .. "/inventories/*", false, true)) do
    if p:match("%.ini$") or p:match("%.ya?ml$") then
      table.insert(found, p)
    end
  end
  return found
end

function M.discover(opts)
  opts = opts or {}
  local warnings = {}
  local ssh_path = opts.ssh_config or "~/.ssh/config"
  local ssh_hosts, ssh_warnings = M.parse_ssh_config(ssh_path)
  if opts.ssh_config then
    vim.list_extend(warnings, ssh_warnings)
  end
  -- El ~/.ssh/config por defecto puede no existir: no es un error que mostrar.

  local hosts, by_id = {}, {}
  local function index(h)
    hosts[#hosts + 1] = h
    by_id[h.id] = h
  end
  for _, h in ipairs(ssh_hosts) do
    index(h)
  end

  local paths = opts.inventory_paths or M.find_inventories(opts.cwd)
  for _, path in ipairs(paths) do
    local list, w
    if path:match("%.ya?ml$") then
      list, w = M.parse_inventory_yaml(path)
    else
      list, w = M.parse_inventory_ini(path)
    end
    vim.list_extend(warnings, w)
    for _, h in ipairs(list) do
      local target = by_id[h.id]
      if target then
        M.merge(target, h)
      else
        index(h)
      end
    end
  end

  local recent = opts.recent or {}
  for _, h in ipairs(hosts) do
    h.recent = recent[h.id]
  end
  table.sort(hosts, function(a, b)
    if a.recent ~= b.recent then
      if a.recent == nil then
        return false
      end
      if b.recent == nil then
        return true
      end
      return a.recent > b.recent
    end
    return a.id < b.id
  end)
  return hosts, warnings
end

function M.ssh_args(host)
  if host.source == "ssh" and host.alias then
    if host.proxy_jump then
      -- ssh corta sus opciones en el host: -J tiene que ir antes del alias.
      return { "ssh", "-J", host.proxy_jump, host.alias }
    end
    return { "ssh", host.alias }
  end
  local args = { "ssh" }
  if host.port and host.port ~= 22 then
    vim.list_extend(args, { "-p", tostring(host.port) })
  end
  if host.user then
    vim.list_extend(args, { "-l", host.user })
  end
  if host.key then
    vim.list_extend(args, { "-i", vim.fn.expand(host.key) })
  end
  if host.proxy_jump then
    vim.list_extend(args, { "-J", host.proxy_jump })
  end
  table.insert(args, host.hostname)
  return args
end

return M
