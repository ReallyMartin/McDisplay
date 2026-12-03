-- mcdevice.lua
-- Helpers shared by every McDisplay program (controller, displays, order
-- terminals, pockets): files, screen, modem, pairing, the signed channel to
-- the controller and the Ctrl+T password check.
--
-- Each program still switches on its own Ctrl+T protection first, before
-- loading this file, so nothing that can fail runs unprotected.

local M = {}

---------------------------------------------------------------------------
-- Files
---------------------------------------------------------------------------
function M.readTable(path)
  if not fs.exists(path) then return nil end
  local f = fs.open(path, "r")
  if not f then return nil end
  local data = textutils.unserialize(f.readAll())
  f.close()
  return type(data) == "table" and data or nil
end

-- Atomic: written to a temp file first, so a crash never leaves half a
-- file. Returns false (instead of crashing) when the disk is full.
function M.writeTable(path, data)
  local tmp = path .. ".tmp"
  local f = fs.open(tmp, "w")
  if not f then return false end
  local ok = pcall(f.write, textutils.serialize(data))
  f.close()
  if not ok then
    fs.delete(tmp)
    return false
  end
  if fs.exists(path) then fs.delete(path) end
  fs.move(tmp, path)
  return true
end

-- A temp file left by a crash between delete and move
function M.recover(path)
  if not fs.exists(path) and fs.exists(path .. ".tmp") then fs.move(path .. ".tmp", path) end
end

---------------------------------------------------------------------------
-- Screen
---------------------------------------------------------------------------
function M.clearScreen()
  term.setBackgroundColor(colors.black)
  term.setTextColor(colors.white)
  term.clear()
  term.setCursorPos(1, 1)
end

function M.restartAfter(msg)
  M.clearScreen()
  printError(msg)
  print("Restarting in 15 seconds...")
  sleep(15)
  os.reboot()
end

-- Shorten text to w characters ("Long na..")
function M.fit(s, w)
  s = tostring(s)
  if w <= 0 then return "" end
  if #s <= w then return s end
  if w <= 2 then return s:sub(1, w) end
  return s:sub(1, w - 2) .. ".."
end

---------------------------------------------------------------------------
-- Network
---------------------------------------------------------------------------
-- Opens the first ender/wireless modem; returns its name or nil
function M.openModem()
  local m = peripheral.find("modem", function(_, p) return p.isWireless() end)
  if not m then return nil end
  local name = peripheral.getName(m)
  rednet.open(name)
  return name
end

-- times[name] is an os.epoch("utc") value: seen in the last `secs` seconds?
function M.seenWithin(times, name, secs)
  local t = times[name]
  return t ~= nil and os.epoch("utc") - t < secs * 1000
end

function M.roundCents(x) return math.floor(x * 100 + 0.5) / 100 end

-- Signed messages to and from the controller (see mcsecure.seal/open).
-- o = { sec, key, name, peer, outDir, inDir, protocol }. `key` may be set
-- later (pockets only hold it while unlocked).
-- Bigger messages are dropped before the (expensive) signature check
-- (a full menu and order list stay well below this)
M.MAX_BODY = 196608

function M.channel(o)
  -- Nothing sealed before this program started is accepted: messages
  -- recorded earlier can't be replayed after a (forced) restart
  local c = { key = o.key, lastSeq = os.epoch("utc") }
  function c.send(msg)
    if not c.key or not rednet.isOpen() then return false end
    rednet.send(o.peer, o.sec.seal(c.key, o.name, o.outDir, msg), o.protocol)
    return true
  end
  -- A rednet_message (sender, env, protocol) -> the opened message or nil
  function c.receive(sender, env, protocol)
    if not c.key or protocol ~= o.protocol or sender ~= o.peer
        or type(env) ~= "table" or env.name ~= o.name
        or type(env.body) ~= "string" or #env.body > M.MAX_BODY then
      return nil
    end
    local msg = o.sec.open(c.key, env, o.inDir, c.lastSeq)
    if msg then c.lastSeq = msg.seq end
    return msg
  end
  return c
end

---------------------------------------------------------------------------
-- Pairing (displays and terminals; key file written by the controller)
-- { name, key (hex), controllerId, admin = password hash or nil }
---------------------------------------------------------------------------
function M.validPairing(sec, d)
  return type(d) == "table" and type(d.name) == "string" and d.name ~= ""
    and type(d.key) == "string" and #d.key == 64 and sec.fromHex(d.key) ~= nil
    and type(d.controllerId) == "number"
end

-- A "rekey" message from the controller (signed with the current key):
-- save the new key, switch to it and confirm with a message signed with it.
-- The controller keeps accepting the old key until that confirmation (or
-- any other message with the new key) arrives. Returns true when switched.
function M.acceptRekey(sec, link, pair, file, msg)
  if not sec.rekeyAccept or not link or not link.key or type(pair) ~= "table" then return false end
  local key = sec.rekeyAccept(link.key, msg.offer)
  if not key then return false end
  local old = pair.key
  pair.key = sec.toHex(key)
  if not M.writeTable(file, pair) then
    pair.key = old           -- disk full: keep the old key (it still works)
    return false
  end
  link.key = key
  link.send({ type = "rekey_ok" })
  return true
end

function M.loadPairing(sec, file)
  local d = M.readTable(file)
  if not M.validPairing(sec, d) then return nil end
  -- Older versions kept the admin password hash here: it must not stay on
  -- a device (anyone who gets the file could try to crack it)
  if d.admin ~= nil then
    d.admin = nil
    M.writeTable(file, d)
  end
  return d
end

-- Take the key from a pairing disk in any attached drive and delete it from
-- the disk. Programs only call this while unpaired, so nobody can re-pair a
-- running device by putting a drive next to it.
function M.importPairingDisk(sec, file)
  for _, drv in ipairs({ peripheral.find("drive") }) do
    local mount = drv.isDiskPresent() and drv.getMountPath()
    if mount then
      local path = fs.combine(mount, file)
      local d = M.readTable(path)
      if M.validPairing(sec, d) and M.writeTable(file, d) then
        -- A used pairing disk is wiped completely, so it can't be copied later
        for _, name in ipairs(fs.list(mount)) do
          pcall(fs.delete, fs.combine(mount, name))
        end
        pcall(drv.setDiskLabel, nil)
        if type(d.name) == "string" then pcall(os.setComputerLabel, "McDisplay: " .. d.name) end
        return d
      end
    end
  end
end

---------------------------------------------------------------------------
-- Ctrl+T on displays, terminals, status boards and kitchens. No password
-- is kept on a device: the controller allows stopping for a short time
-- (Devices & pairing > device > Allow stop), with a signed message.
---------------------------------------------------------------------------
local stopUntil = 0
M.note = nil           -- last thing handleControl did, for the status text

function M.allowStop(paired)
  if not paired then return true end       -- unpaired: holds no secrets
  if os.epoch("utc") < stopUntil then return true end
  print()
  printError("Stopping needs permission from the controller:")
  print("Devices & pairing > this device > Allow stop.")
  sleep(3)
  return false
end

---------------------------------------------------------------------------
-- Boot protection: only startup.lua (mcboot.lua) may start anything.
-- guardBoot() removes other startup entries ("startup" file or folder,
-- which the shell would run as well or instead); hellos carry bootHash()
-- and takeBootFixed(); the controller sends "boot_fix" with its own copy
-- of mcboot.lua when the hash differs.
---------------------------------------------------------------------------
local bootFixed = {}

function M.guardBoot()
  for _, f in ipairs(fs.list("")) do
    if f ~= "startup.lua" and f:match("^startup") and not fs.isReadOnly(f) then
      if pcall(fs.delete, f) then bootFixed[#bootFixed + 1] = f end
    end
  end
end

-- What guardBoot removed (once: the next call returns nil)
function M.takeBootFixed()
  if #bootFixed == 0 then return nil end
  local t = bootFixed
  bootFixed = {}
  return t
end

function M.bootHash(sec)
  if not fs.exists("startup.lua") or fs.isDir("startup.lua") then return "missing" end
  local f = fs.open("startup.lua", "rb")
  if not f then return "missing" end
  local data = f.readAll() or ""
  f.close()
  return sec.toHex(sec.sha256(data))
end

-- Controller messages that are the same for every device kind: allowed
-- stop and the startup file. Returns true when the message was one.
function M.handleControl(sec, msg)
  if msg.type == "allow_stop" then
    local s = tonumber(msg.seconds)
    if not s or s <= 0 or s > 600 then return false end
    stopUntil = os.epoch("utc") + s * 1000
    M.note = "Stopping allowed for " .. math.floor(s) .. " s: press Ctrl+T."
    return true
  elseif msg.type == "boot_fix" then
    local data = msg.data
    if type(data) ~= "string" or #data > 16384 or not load(data, "=startup", "t", {}) then
      return false
    end
    local f = fs.open("startup.lua.tmp", "wb")
    if not f then return false end
    f.write(data)
    f.close()
    if fs.exists("startup.lua") then fs.delete("startup.lua") end
    fs.move("startup.lua.tmp", "startup.lua")
    M.note = "Startup file restored by the controller."
    return true
  end
  return false
end

-- Wait until check() returns nil (no problem). show(problem) draws the
-- waiting screen. Returns false when the user stopped (allowed by the
-- controller). `link` lets an "allow_stop" through meanwhile; other
-- events are lost: restart timers afterwards.
function M.waitUntil(check, show, paired, link)
  while true do
    local problem = check()
    if not problem then return true end
    show(problem)
    local ev, a, b, c = os.pullEventRaw()
    if ev == "terminate" and M.allowStop(paired) then return false end
    if ev == "rednet_message" and link then
      local msg = link.receive(a, b, c)
      if msg and M.handleControl(nil, msg) and M.note then print(M.note) end
    end
  end
end

return M
