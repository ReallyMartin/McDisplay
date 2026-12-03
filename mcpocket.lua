-- mcpocket.lua
-- Pocket remote for the McDisplay control computer (mccontrol.lua).
-- Runs on an advanced pocket computer with an ender modem. Installed by the
-- controller: Devices & pairing -> + Pair device -> Pocket remote, with it in
-- the controller's disk drive.
--
-- All changes are sent to the controller, which stays the one copy of the
-- data and updates the displays. Messages are signed with this pocket's key
-- (mcsecure.lua). The key is stored encrypted with the pocket password, is
-- only decrypted in memory while unlocked, and is forgotten when locked.

-- Protection first
local oldPullEvent = os.pullEvent
os.pullEvent = os.pullEventRaw

local PROTOCOL  = "mcdisplay"
local KEY_FILE  = "mcpocket.key"
local HELLO     = 20       -- seconds between hellos
local STALE     = 45       -- no snapshot for this long = "no connection"
local IDLE_LOCK = 120      -- lock after this many seconds without input
local REPLY_WAIT = 3       -- seconds to wait for the controller's answer

local DIR = fs.getDir(shell.getRunningProgram())

local function stop(msg)
  term.setBackgroundColor(colors.black)
  term.setTextColor(colors.white)
  term.clear()
  term.setCursorPos(1, 1)
  if msg then printError(msg) end
  os.pullEvent = oldPullEvent
end

-- The stored key is encrypted, so a fault here exposes nothing: just stop
local function loadModule(name)
  local ok, mod = pcall(dofile, fs.combine(DIR, name))
  if not ok then stop(name .. " missing or broken: " .. tostring(mod)) end
  return ok and mod or nil
end
local dev = loadModule("mcdevice.lua");  if not dev then return end
local sec = loadModule("mcsecure.lua");  if not sec then return end
local menu = loadModule("mcmenu.lua");   if not menu then return end
if not pocket or not term.isColor() then
  return stop("This needs an advanced pocket computer.")
end
-- Automatic updates. Without mcupdate.lua the pocket still works, but a
-- pending (unconfirmed) update must not survive that: restart so mcboot
-- rolls it back.
local okUpd, upd = pcall(dofile, fs.combine(DIR, "mcupdate.lua"))
if not okUpd then
  if fs.exists("mcupdate.pending") then
    stop("mcupdate.lua broken: " .. tostring(upd))
    print("Restarting in 5 seconds...")
    sleep(5)
    os.reboot()
  end
  upd = nil
end

-- Boot protection. Only startup.lua (mcboot.lua) may start anything: other
-- startup entries (a "startup" folder or file) are removed, and the
-- startup file's hash goes to the controller with every hello, which sends
-- its own copy back when they differ. This cannot stop someone who rewrites
-- the files with the pocket in a disk drive, but it undoes it at the next
-- start or connection, and the controller logs it.
local bootFixed = {}     -- what was removed this start (told to the controller)
for _, f in ipairs(fs.list("")) do
  if f ~= "startup.lua" and f:match("^startup") and not fs.isReadOnly(f) then
    if pcall(fs.delete, f) then bootFixed[#bootFixed + 1] = f end
  end
end

local function fileHash(path)
  if not fs.exists(path) or fs.isDir(path) then return "missing" end
  local f = fs.open(path, "rb")
  if not f then return "missing" end
  local data = f.readAll()
  f.close()
  return sec.toHex(sec.sha256(data or ""))
end
local bootHash = fileHash("startup.lua")

local pair = dev.readTable(KEY_FILE)
if type(pair) ~= "table" or type(pair.name) ~= "string"
    or type(pair.controllerId) ~= "number" or type(pair.wrapped) ~= "table" then
  return stop("Not paired. Put this pocket into the controller's disk drive and choose "
    .. "Devices & pairing > + Pair device > Pocket remote.")
end

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------
-- Signed channel; its key is only set while unlocked
-- The pocket password, kept only while unlocked: a rotated key must be
-- stored encrypted with it again (see the "rekey" message)
local unlockedPw = nil

local link = dev.channel({
  sec = sec, name = pair.name, peer = pair.controllerId,
  outDir = "p2c", inDir = "c2p", protocol = PROTOCOL,
})
-- Last permissions from the controller, kept across locks and restarts so
-- "Quit" is decided even without a connection: { perms = table or nil }
-- (perms nil = full access); the file missing = not known yet
local PERMS_FILE = "mcpocket.perms"
local knownPerms = dev.readTable(PERMS_FILE)
if type(knownPerms) ~= "table" then knownPerms = nil end

local function rememberPerms(p)
  p = type(p) == "table" and p or nil
  local new = { perms = p }
  if not knownPerms or textutils.serialize(knownPerms) ~= textutils.serialize(new) then
    knownPerms = new
    dev.writeTable(PERMS_FILE, new)
  end
end

local function mayQuit()
  if not knownPerms then return false, "Quit needs a connection to the controller once" end
  if knownPerms.perms == nil or knownPerms.perms.quit == true then return true end
  return false, "No permission: Quit to shell"
end

local snap = nil         -- last snapshot from the controller
local lastSnap = 0       -- when it arrived
local modemName = nil
local results = {}       -- request id -> result message (only while awaited)
local waiting = {}       -- request ids a UI action is waiting for
local reqCounter = 0

local function openModem()
  modemName = dev.openModem()
  return modemName ~= nil
end

local send = link.send

local function connected()
  return snap ~= nil and os.epoch("utc") - lastSnap < STALE * 1000
end

local updater = nil
if upd then
  local ok, u = pcall(upd.client, { sec = sec, kind = "pocket", dir = DIR, send = send })
  if ok then updater = u end
end

local function sendHello()
  send({ type = "hello", ver = updater and updater.version, bad = updater and updater.bad,
    boot = bootHash, fixed = #bootFixed > 0 and bootFixed or nil })
end

local ui                 -- set further down
local seenOrders = nil   -- open order numbers already shown (nil = none yet)

-- Point out orders that arrived since the last snapshot
local function noteNewOrders(orders)
  if type(orders) ~= "table" or type(orders.open) ~= "table" then return end
  local now, newest = {}, nil
  for _, o in ipairs(orders.open) do
    now[o.no] = true
    if seenOrders and not seenOrders[o.no] then newest = o end
  end
  seenOrders = now
  if newest and ui then
    ui.status = "New order #" .. newest.no .. " (" .. tostring(newest.terminal) .. ")"
  end
end

---------------------------------------------------------------------------
-- Store: the UI's view of the controller
---------------------------------------------------------------------------
local store = {
  getDb = function() return snap and snap.db end,
  getOrders = function() return snap and snap.orders end,
  isOnline = function(name) return snap ~= nil and snap.online[name] == true end,
  isPaired = function(name)
    local d = snap and snap.db.displays[name]
    return d ~= nil and d.paired == true
  end,
  run = function(action, args)
    if not modemName then return false, "No modem - not saved" end
    reqCounter = reqCounter + 1
    local id = reqCounter
    if not send({ type = "action", req = id, action = action, args = args }) then
      return false, "Locked - not saved"
    end
    waiting[id] = true
    local timer = os.startTimer(REPLY_WAIT)
    while true do
      local ev, a = os.pullEvent()
      if ev == "mcp_result" and a == id then
        local r = results[id]
        results[id], waiting[id] = nil, nil
        return r.ok == true, r.err, r.info
      elseif ev == "timer" and a == timer then
        waiting[id] = nil
        return false, "No connection - not saved"
      end
    end
  end,
}

---------------------------------------------------------------------------
-- Network loop
---------------------------------------------------------------------------
local function netLoop()
  local helloTimer = os.startTimer(1)
  while true do
    if not modemName then
      os.queueEvent("mc_redraw")
      -- This wait throws other events away, timers included
      repeat local ev = os.pullEvent() until ev == "peripheral"
      if openModem() then
        sendHello()
        helloTimer = os.startTimer(HELLO)
        if updater then updater.resume() end
      end
      os.queueEvent("mc_redraw")
    else
      local ev, a, env, proto = os.pullEvent()
      if ev == "rednet_message" then
        local msg = link.receive(a, env, proto)
        -- New controllers send the snapshot as one serialized string (faster)
        if msg and msg.type == "snapshot" and type(msg.data) == "string" then
          local s = textutils.unserialize(msg.data)
          if type(s) == "table" and type(s.db) == "table" then
            msg = { type = "snapshot", db = s.db, online = type(s.online) == "table" and s.online or {},
              orders = s.orders, perms = msg.perms }
          end
        end
        if not msg then
          -- not for us, locked, or not signed by the controller: ignored
        elseif updater and updater.handle(msg) then
          if updater.state == "ready" and ui then
            -- Install right away: locking runs unlock(), which applies it and
            -- restarts (an open prompt finishes first)
            ui.locked = true
            os.queueEvent("mc_redraw")
          end
        elseif msg.type == "snapshot" and type(msg.db) == "table" then
          snap, lastSnap = msg, os.epoch("utc")
          rememberPerms(msg.perms)
          bootFixed = {}   -- the controller has had our hello
          noteNewOrders(msg.orders)
          os.queueEvent("mc_redraw")   -- show it now, not at the next timer
        elseif msg.type == "boot_fix" and type(msg.data) == "string" and #msg.data < 16384
            and load(msg.data, "=startup", "t", {}) then
          -- The controller's own startup file (signed by it): put it back
          local tmp = "startup.lua.tmp"
          local f = fs.open(tmp, "wb")
          if f then
            f.write(msg.data)
            f.close()
            if fs.exists("startup.lua") then fs.delete("startup.lua") end
            fs.move(tmp, "startup.lua")
            bootHash = fileHash("startup.lua")
            if ui then ui.status = "Startup file restored by the controller" end
            os.queueEvent("mc_redraw")
          end
        elseif msg.type == "result" and type(msg.req) == "number" and waiting[msg.req] then
          results[msg.req] = msg
          os.queueEvent("mcp_result", msg.req)
        elseif msg.type == "rekey" and unlockedPw and sec.rekeyAccept then
          -- Key rotation: store the new key encrypted with the pocket
          -- password, then switch to it and confirm
          local key = sec.rekeyAccept(link.key, msg.offer)
          if key then
            local newPair = { name = pair.name, controllerId = pair.controllerId,
              wrapped = sec.wrapKey(key, unlockedPw) }
            if dev.writeTable(KEY_FILE, newPair) then
              pair, link.key = newPair, key
              send({ type = "rekey_ok" })
              if ui then ui.status = "New key from the controller" end
              os.queueEvent("mc_redraw")
            end
          end
        end
      elseif ev == "timer" and updater and updater.onTimer(a) then
        -- an update chunk did not arrive: retried or given up
      elseif ev == "timer" and a == helloTimer then
        sendHello()
        -- Not connected yet (a lost message): try again soon
        helloTimer = os.startTimer((link.key and not connected()) and 2 or HELLO)
      elseif ev == "mcp_unlocked" then
        helloTimer = os.startTimer(2)   -- again in 2 s if no answer comes
        sendHello()
        if updater then updater.resume() end
      elseif ev == "peripheral_detach" and a == modemName then
        modemName = nil
      end
    end
  end
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------
local failDelay = 2

local function unlock()
  -- A downloaded update is installed as soon as it is complete
  if updater and updater.state == "ready" then
    ui.blankScreen("Pocket - Updating", {
      "Installing an update from the controller.",
      "The pocket restarts; then enter the password again.",
    })
    link.key = nil
    sleep(2)
    updater.apply()
  end
  -- Reaching the lock screen means this version works (see mcboot.lua)
  if updater then updater.confirm() end
  -- Forget the key and password while locked. The last snapshot (menu and
  -- orders, nothing secret) stays, so unlocking shows it at once; a fresh
  -- one follows right after the hello.
  link.key, unlockedPw = nil, nil
  local note = ""
  while true do
    ui.blankScreen("Pocket - Locked", {
      "Remote for McDisplay.",
      "Name: " .. pair.name,
      "",
      "Enter the pocket password.",
      "", note,
    })
    local pw = ui.prompt("Password", "", "*")
    ui.busy("Checking...")
    local key = sec.unwrapKey(pair.wrapped, pw)
    if key then
      link.key, failDelay, unlockedPw = key, 2, pw
      os.queueEvent("mcp_unlocked")
      return
    end
    note = "Wrong password. Wait " .. failDelay .. " s."
    ui.busy(note)
    sleep(failDelay)
    failDelay = math.min(60, failDelay * 2)
  end
end

ui = menu.newUI(store, {
  title = "McDisplay",
  -- What this pocket may do, as the controller says (it also enforces it)
  perms = function() return snap and type(snap.perms) == "table" and snap.perms or nil end,
  sec = sec,
  idleSeconds = IDLE_LOCK,
  unlock = unlock,
  statusBar = function()
    if not modemName then return "No ender modem" end
    if not connected() then return "No connection" end
    if updater and updater.state == "downloading" then return "Downloading update..." end
  end,
  settingsRows = function(u)
    local allowed = mayQuit()
    return { { text = allowed and "Quit" or "Quit (not allowed)",
      fg = allowed and colors.orange or colors.gray, onClick = function()
      local ok, why = mayQuit()
      if not ok then u.status = why return end
      local pw = u.prompt("Password", "", "*")
      u.busy("Checking...")
      if sec.unwrapKey(pair.wrapped, pw) then u.quit = true else u.status = "Wrong password" end
    end } }
  end,
})

local function uiLoop()
  ui.locked = true
  ui.run()
end

openModem()
local ok, err = pcall(parallel.waitForAny, netLoop, uiLoop)
link.key = nil
-- Quit with the password: mcboot.lua lets the shell open (a crash restarts)
if ok then _G.mcStopAllowed = true end
stop(not ok and ("mcpocket crashed: " .. tostring(err)) or nil)
if ok then print("Pocket remote stopped. Run 'mcpocket' to start it again.") end
