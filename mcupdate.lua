-- mcupdate.lua
-- Automatic program updates for displays, terminals and pockets, served by
-- the control computer over the existing signed connection (mcsecure.lua).
--
--   controller: rel = mcupdate.release(sec, dir)    built once at start
--               mcupdate.offer(rel[kind])            manifest for a device
--               mcupdate.chunk(rel[kind], file, i)   one piece of a file
--   device:     u = mcupdate.client({ sec = .., kind = .., dir = .., send = fn })
--               hello carries u.version and u.bad (rolled back version);
--               u.handle(msg) -> true for update messages, u.onTimer(id),
--               u.resume() after a wait that lost timers,
--               u.state ("idle" | "downloading" | "ready"), u.apply(),
--               u.confirm() once the program runs fine
--
-- The device pulls one chunk at a time. Every message is signed with the
-- device's own key, every file is checked against the SHA-256 in the signed
-- manifest, and only plain program names (mc<name>.lua, never startup.lua or
-- mcboot.lua) can be written.
-- Before replacing anything the old files are kept as .bak; mcboot.lua
-- (startup.lua) restores them if the new version doesn't confirm itself
-- within two boots, and that version is then refused (mcupdate.bad).

local M = {}

M.CHUNK   = 8000                 -- bytes per chunk (keeps signing quick)
M.PENDING = "mcupdate.pending"   -- { ver, boots, files } while unconfirmed
M.BAD     = "mcupdate.bad"       -- version that was rolled back

M.KINDS = {
  display  = { "mcdisplay.lua", "mcsecure.lua", "mcdevice.lua", "mcupdate.lua" },
  terminal = { "mcterminal.lua", "mcsecure.lua", "mcdevice.lua", "mcupdate.lua" },
  status   = { "mcstatus.lua", "mcsecure.lua", "mcdevice.lua", "mcupdate.lua" },
  kitchen  = { "mckitchen.lua", "mcsecure.lua", "mcdevice.lua", "mcupdate.lua" },
  pocket   = { "mcpocket.lua", "mcmenu.lua", "mcsecure.lua", "mcdevice.lua",
               "mcupdate.lua" },
}

local function readFile(path)
  if not fs.exists(path) or fs.isDir(path) then return nil end
  local f = fs.open(path, "rb")
  if not f then return nil end
  local data = f.readAll()
  f.close()
  return data
end

local function writeFile(path, data)
  local f = fs.open(path, "wb")
  f.write(data)
  f.close()
end

local function versionOf(sec, files)
  local s = {}
  for _, f in ipairs(files) do s[#s + 1] = f.name .. ":" .. f.hash end
  return sec.toHex(sec.sha256(table.concat(s, "\n")))
end

---------------------------------------------------------------------------
-- Controller side
---------------------------------------------------------------------------
function M.release(sec, dir)
  local rel, cache = {}, {}
  for kind, names in pairs(M.KINDS) do
    local files, complete = {}, true
    for _, name in ipairs(names) do
      if cache[name] == nil then
        local data = readFile(fs.combine(dir, name))
        cache[name] = data and { data = data, hash = sec.toHex(sec.sha256(data)) } or false
      end
      local c = cache[name]
      if not c then complete = false; break end
      files[#files + 1] = {
        name = name, size = #c.data, hash = c.hash, data = c.data,
        chunks = math.max(1, math.ceil(#c.data / M.CHUNK)),
      }
    end
    if complete then rel[kind] = { ver = versionOf(sec, files), files = files } end
  end
  return rel
end

function M.offer(r)
  local files = {}
  for _, f in ipairs(r.files) do
    files[#files + 1] = { name = f.name, size = f.size, hash = f.hash, chunks = f.chunks }
  end
  return { type = "update_offer", ver = r.ver, files = files }
end

function M.chunk(r, fi, i)
  local f = type(fi) == "number" and r.files[fi]
  if not f or type(i) ~= "number" or i ~= math.floor(i) or i < 1 or i > f.chunks then return nil end
  return {
    type = "update_chunk", ver = r.ver, file = fi, i = i,
    data = f.data:sub((i - 1) * M.CHUNK + 1, i * M.CHUNK),
  }
end

-- Percentage of a download, from the device's last request
function M.percent(r, fi, i)
  local total, done = 0, 0
  for k, f in ipairs(r.files) do
    total = total + f.chunks
    if k < fi then done = done + f.chunks elseif k == fi then done = done + i - 1 end
  end
  return total > 0 and math.floor(done * 100 / total) or 0
end

---------------------------------------------------------------------------
-- Device side
---------------------------------------------------------------------------
-- Hashing ~100 KB of programs in Lua takes seconds, and they only change
-- when an update is installed. So each file's hash is kept with its size
-- and modification time, and only files that changed are hashed again.
M.HASHES = "mcupdate.hashes"

local function attributes(path)
  local ok, a = pcall(fs.attributes, path)
  if ok and type(a) == "table" and type(a.size) == "number" and type(a.modified) == "number" then
    return a
  end
end

function M.localVersion(sec, kind, dir)
  local cachePath = fs.combine(dir, M.HASHES)
  local cache = textutils.unserialize(readFile(cachePath) or "")
  if type(cache) ~= "table" then cache = {} end
  local changed = false
  local files = {}
  for _, name in ipairs(M.KINDS[kind]) do
    local path = fs.combine(dir, name)
    local a = fs.exists(path) and attributes(path)
    local c = cache[name]
    local hash
    if a and type(c) == "table" and c.size == a.size and c.modified == a.modified
        and type(c.hash) == "string" then
      hash = c.hash
    else
      local data = readFile(path)
      hash = data and sec.toHex(sec.sha256(data)) or "missing"
      if a then
        cache[name] = { size = a.size, modified = a.modified, hash = hash }
        changed = true
      end
    end
    files[#files + 1] = { name = name, hash = hash }
  end
  if changed then pcall(writeFile, cachePath, textutils.serialize(cache)) end
  return versionOf(sec, files)
end

-- o = { sec, kind, dir, send = function(msg) -> bool }
function M.client(o)
  local sec, dir = o.sec, o.dir or ""
  -- Any plain program file in this folder, so a release can add new files.
  -- Never startup.lua or mcboot.lua: the rollback path must stay intact.
  local function allowed(n)
    return n:match("^mc%w+%.lua$") ~= nil and n ~= "mcboot.lua"
  end

  local c = { state = "idle", version = M.localVersion(sec, o.kind, dir) }
  local bad = readFile(fs.combine(dir, M.BAD))
  c.bad = bad                      -- reported in hellos
  local offer, got, parts, fi, ci, fails, timer

  local function request()
    o.send({ type = "update_get", ver = offer.ver, file = fi, i = ci })
    timer = os.startTimer(5)
  end

  local function abort()
    c.state, offer, got, parts, timer = "idle", nil, nil, nil, nil
  end

  local function validOffer(m)
    if type(m.ver) ~= "string" or type(m.files) ~= "table" or #m.files < 1 then return false end
    local seen = {}
    for _, f in ipairs(m.files) do
      if type(f) ~= "table" or type(f.name) ~= "string" or not allowed(f.name) or seen[f.name]
          or type(f.hash) ~= "string" or type(f.size) ~= "number"
          or type(f.chunks) ~= "number" or f.chunks < 1 or f.chunks > 100 then
        return false
      end
      seen[f.name] = true
    end
    return versionOf(sec, m.files) == m.ver
  end

  -- Returns true when the message was an update message
  function c.handle(m)
    if m.type == "update_offer" then
      if c.state == "idle" and m.ver ~= c.version and m.ver ~= bad and validOffer(m) then
        offer, got, parts, fi, ci, fails = m, {}, {}, 1, 1, 0
        c.state = "downloading"
        request()
      end
      return true
    elseif m.type == "update_chunk" then
      if c.state ~= "downloading" or m.ver ~= offer.ver or m.file ~= fi or m.i ~= ci
          or type(m.data) ~= "string" then
        return true
      end
      parts[#parts + 1] = m.data
      fails = 0
      local f = offer.files[fi]
      if ci < f.chunks then
        ci = ci + 1
      else
        local data = table.concat(parts)
        if #data ~= f.size or sec.toHex(sec.sha256(data)) ~= f.hash then
          abort()   -- corrupt: try again on the next offer
          return true
        end
        got[fi], parts = data, {}
        if fi == #offer.files then
          timer = nil
          c.state = "ready"
          return true
        end
        fi, ci = fi + 1, 1
      end
      request()
      return true
    end
    return false
  end

  function c.onTimer(id)
    if id == nil or id ~= timer then return false end
    timer = nil
    fails = fails + 1
    if fails >= 3 then abort() else request() end
    return true
  end

  -- The send may have been swallowed (e.g. by a password prompt)
  function c.resume()
    if c.state == "downloading" then request() end
  end

  -- Replace the files (old ones kept as .bak) and restart
  function c.apply()
    if c.state ~= "ready" then return false end
    local names = {}
    for i, f in ipairs(offer.files) do
      names[#names + 1] = f.name
      writeFile(fs.combine(dir, f.name .. ".new"), got[i])
    end
    for _, name in ipairs(names) do
      local p = fs.combine(dir, name)
      if fs.exists(p .. ".bak") then fs.delete(p .. ".bak") end
      if fs.exists(p) then fs.copy(p, p .. ".bak") end
    end
    writeFile(fs.combine(dir, M.PENDING), textutils.serialize({ ver = offer.ver, boots = 0, files = names }))
    for _, name in ipairs(names) do
      local p = fs.combine(dir, name)
      if fs.exists(p) then fs.delete(p) end
      fs.move(p .. ".new", p)
    end
    os.reboot()
  end

  -- The running version works: drop the rollback copies
  function c.confirm()
    local path = fs.combine(dir, M.PENDING)
    local data = readFile(path)
    if not data then return end
    local p = textutils.unserialize(data)
    if type(p) == "table" and type(p.files) == "table" then
      for _, name in ipairs(p.files) do
        local bak = fs.combine(dir, name .. ".bak")
        if fs.exists(bak) then fs.delete(bak) end
      end
    end
    fs.delete(path)
  end

  return c
end

return M
