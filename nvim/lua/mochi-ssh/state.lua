-- Estado persistente de mochi-ssh: un JSON con escritura atómica.
local M = {}

local override

function M.set_dir(dir)
  override = dir
end

function M.dir()
  local dir = override or (vim.fn.stdpath("state") .. "/mochi-ssh")
  vim.fn.mkdir(dir, "p")
  return dir
end

function M.read()
  local f = io.open(M.dir() .. "/state.json", "r")
  if not f then
    return {}
  end
  local raw = f:read("*a")
  f:close()
  local ok, data = pcall(vim.json.decode, raw)
  return (ok and type(data) == "table") and data or {}
end

-- Read-modify-write: nunca pisa claves que no maneja esta función.
function M.update(key, fn)
  local dir = M.dir()
  local current = M.read()
  current[key] = fn(current[key])
  local tmp = dir .. "/state.json.tmp"
  local f = assert(io.open(tmp, "w"))
  f:write(vim.json.encode(current))
  f:close()
  assert(vim.uv.fs_rename(tmp, dir .. "/state.json"))
  return current
end

function M.touch_recent(id)
  M.update("recent", function(recent)
    recent = recent or {}
    recent[id] = os.time()
    return recent
  end)
end

function M.recent_ids(limit)
  local recent = M.read().recent or {}
  local ids = vim.tbl_keys(recent)
  table.sort(ids, function(a, b)
    if recent[a] == recent[b] then
      return a < b
    end
    return recent[a] > recent[b]
  end)
  local out = {}
  for i = 1, math.min(limit or 5, #ids) do
    out[i] = ids[i]
  end
  return out
end

return M
