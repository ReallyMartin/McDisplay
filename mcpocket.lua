-- mcpocket.lua
-- Pocket remote for the McDisplay control computer (mccontrol.lua).
-- Runs on an advanced pocket computer with an ender modem. Installed by the
-- controller: Setup -> Pocket remotes -> + Pair pocket, with this pocket in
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

local dir = fs.getDir(shell.getRunningProgram())

local function stop(msg)
  term.setBackgroundColor(colors.black)
  term.setTextColor(colors.white)
  term.clear()
  term.setCursorPos(1, 1)
  if msg then printError(msg) end
  os.pullEvent = oldPullEvent
end

-- The stored key is encrypted, so a fault here exposes nothing: just stop
local okSec, sec = pcall(dofile, fs.combine(dir, "mcsecure.lua"))
if not okSec then return stop("mcsecure.lua missing or broken: " .. tostring(sec)) end
local okMenu, menu = pcall(dofile, fs.combine(dir, "mcmenu.lua"))
if not okMenu then return stop("mcmenu.lua missing or broken: " .. tostring(menu)) end
if not pocket or not term.isColor() then
  return stop("This needs an advanced pocket computer.")
end
-- Automatic updates (optional: without mcupdate.lua the pocket just works)
local okUpd, upd = pcall(dofile, fs.combine(dir, "mcupdate.lua"))
if not okUpd then upd = nil end

local pair
if fs.exists(KEY_FILE) then
  local f = fs.open(KEY_FILE, "r")
  pair = textutils.unserialize(f.readAll())
  f.close()
end
if type(pair) ~= "table" or type(pair.name) ~= "string"
    or type(pair.controllerId) ~= "number" or type(pair.wrapped) ~= "table" then
  return stop("Not paired. Put this pocket into the controller's disk drive and choose "
    .. "Setup > Pocket remotes > + Pair pocket.")
end

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------
local KEY = nil          -- decrypted key, only while unlocked
local snap = nil         -- last snapshot from the controller
local lastSnap = 0       -- when it arrived
local lastSeq = 0        -- highest message number accepted from the controller
local modemName = nil
local results = {}       -- request id -> result message
local reqCounter = 0

local function openModem()
  local m = peripheral.find("modem", function(_, p) return p.isWireless() end)
  modemName = m and peripheral.getName(m) or nil
  if modemName then rednet.open(modemName) end
  return modemName ~= nil
end

local function send(msg)
  if KEY and modemName then
    rednet.send(pair.controllerId, sec.seal(KEY, pair.name, "p2c", msg), PROTOCOL)
    return true
  end
  return false
end

local function connected()
  return snap ~= nil and os.epoch("utc") - lastSnap < STALE * 1000
end

local updater, confirmed = nil, false
if upd then
  local ok, u = pcall(upd.client, { sec = sec, kind = "pocket", dir = dir, send = send })
  if ok then updater = u end
end

local function sendHello()
  send({ type = "hello", ver = updater and updater.version, bad = updater and updater.bad })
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
    local timer = os.startTimer(REPLY_WAIT)
    while true do
      local ev, a = os.pullEvent()
      if ev == "mcp_result" and a == id then
        local r = results[id]
        results[id] = nil
        return r.ok == true, r.err, r.info
      elseif ev == "timer" and a == timer then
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
      repeat local ev = os.pullEvent() until ev == "peripheral"
      if openModem() then sendHello() end
      os.queueEvent("mc_redraw")
    else
      local ev, a, env, proto = os.pullEvent()
      if ev == "rednet_message" and proto == PROTOCOL and a == pair.controllerId
          and KEY and type(env) == "table" and env.name == pair.name then
        local msg = sec.open(KEY, env, "c2p", lastSeq)
        if msg then
          lastSeq = msg.seq
          if updater and updater.handle(msg) then
            if updater.state == "ready" then os.queueEvent("mc_redraw") end
          elseif msg.type == "snapshot" and type(msg.db) == "table" then
            snap, lastSnap = msg, os.epoch("utc")
            -- Unlocked and talking to the controller: this version works
            if updater and not confirmed then updater.confirm(); confirmed = true end
            noteNewOrders(msg.orders)
            os.queueEvent("mc_redraw")
          elseif msg.type == "result" and type(msg.req) == "number" then
            results[msg.req] = msg
            os.queueEvent("mcp_result", msg.req)
          end
        end
      elseif ev == "timer" and updater and updater.onTimer(a) then
        -- an update chunk did not arrive: retried or given up
      elseif ev == "timer" and a == helloTimer then
        sendHello()
        helloTimer = os.startTimer(HELLO)
      elseif ev == "mcp_unlocked" then
        sendHello()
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
  -- A downloaded update is installed when the pocket locks
  if updater and updater.state == "ready" then
    ui.blankScreen("Pocket - Updating", { "Installing an update from the controller..." })
    KEY = nil
    updater.apply()
  end
  -- Forget everything while locked
  KEY, snap, seenOrders = nil, nil, nil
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
      KEY, failDelay, lastSeq = key, 2, 0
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
  sec = sec,
  idleSeconds = IDLE_LOCK,
  unlock = unlock,
  statusBar = function()
    if not modemName then return "No ender modem" end
    if not connected() then return "No connection" end
    if updater and updater.state == "ready" then return "Update ready - installs on [Lock]" end
    if snap.rejected and snap.rejected > 0 then return snap.rejected .. " rejected msgs" end
  end,
  settingsRows = function(u)
    return { { text = "Quit", fg = colors.orange, onClick = function()
      local pw = u.prompt("Password to quit", "", "*")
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
KEY = nil
stop(not ok and ("mcpocket crashed: " .. tostring(err)) or nil)
if ok then print("Pocket remote stopped. Run 'mcpocket' to start it again.") end
