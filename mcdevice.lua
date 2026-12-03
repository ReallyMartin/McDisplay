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
function M.channel(o)
  local c = { key = o.key, lastSeq = 0 }
  function c.send(msg)
    if not c.key or not rednet.isOpen() then return false end
    rednet.send(o.peer, o.sec.seal(c.key, o.name, o.outDir, msg), o.protocol)
    return true
  end
  -- A rednet_message (sender, env, protocol) -> the opened message or nil
  function c.receive(sender, env, protocol)
    if not c.key or protocol ~= o.protocol or sender ~= o.peer
        or type(env) ~= "table" or env.name ~= o.name then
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
  if M.validPairing(sec, d) then return d end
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

-- Short tag of the admin password hash, so a device can tell the controller
-- which hash it has without the controller resending the hash itself
function M.adminTag(sec, admin)
  if type(admin) ~= "table" or type(admin.hash) ~= "string" then return nil end
  return sec.toHex(sec.sha256(admin.hash)):sub(1, 16)
end

---------------------------------------------------------------------------
-- Ctrl+T on displays and terminals: stopping needs the admin password.
-- Waits grow after wrong guesses.
---------------------------------------------------------------------------
local failDelay = 2

function M.allowStop(sec, admin)
  if not admin then return true end
  print()
  write("Admin password: ")
  local pw = read("*")
  print("Checking...")
  if sec.checkPassword(admin, pw) then
    failDelay = 2
    return true
  end
  print("Wrong password. Wait " .. failDelay .. " s.")
  sleep(failDelay)
  failDelay = math.min(60, failDelay * 2)
  return false
end

-- Wait until check() returns nil (no problem). show(problem) draws the
-- waiting screen. Returns false when the user stopped (with the password).
-- Note: other events are lost meanwhile; restart timers afterwards.
function M.waitUntil(check, show, sec, admin)
  while true do
    local problem = check()
    if not problem then return true end
    show(problem)
    local ev = os.pullEventRaw()
    if ev == "terminate" and M.allowStop(sec, admin) then return false end
  end
end

return M
