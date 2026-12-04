-- mccontrol.lua
-- Control computer for mcdisplay.lua menu boards and mcpocket.lua remotes.
--
-- Holds one shared product catalog (sections -> items with prices) and the
-- board texts, and decides per display which sections/items are shown and
-- whether the display is closed. Displays and pocket remotes talk to it over
-- rednet (ender or wireless modem).
--
-- Order terminals (mcterminal.lua) are displays of kind "terminal": they get
-- their menu the same way and send signed orders back. Orders are checked
-- against what that terminal offers, priced here, numbered, kept in
-- `mccontrol.orders` and listed under "Orders" (a bell on every attached speaker).
-- Pockets see the orders too, and the controller and pockets can take
-- orders by hand ("+ New order", the register).
--
-- Automatic updates: the device programs on this computer are the release.
-- Devices report their version in every hello and download a newer one in
-- signed chunks (mcupdate.lua); mcboot.lua rolls back a version that fails.
--
-- Needs an advanced computer, an ender/wireless modem, a disk drive (for
-- pairing) and `mcsecure.lua`, `mcmenu.lua` (and `mcpocket.lua` to install on
-- pockets) next to this file. Data: `mccontrol.db`, password: `mccontrol.auth`.
--
-- Security:
--   * Admin password (PBKDF2 hash only), lock screen at start, on [Lock] and
--     after IDLE_LOCK seconds without input. Waits grow after wrong guesses
--     (kept across restarts). The hash never leaves this computer: devices
--     stop only after "Allow stop" here.
--   * A key used from a different computer is refused (copied key alert);
--     floods of bad messages are ignored; replays after a restart refused.
--   * Fails closed: Ctrl+T is ignored, booting from a disk is disabled, any
--     fault (no modem, damaged data, crash) shows a locked screen or reboots;
--     a shell only opens with the password (Setup -> Quit to shell).
--   * Each display and pocket gets its own random key, handed over on a
--     floppy / by putting the pocket into the disk drive. All messages are
--     signed with it and replay-protected (mcsecure.lua).
--   * Not protected against server operators/creative mode, who can read any
--     computer's files. mccontrol.db (with the keys) is not encrypted.

-- Protection first: nothing that can fail runs before this
local oldPullEvent = os.pullEvent
os.pullEvent = os.pullEventRaw
if settings.get("shell.allow_disk_startup") ~= false then
  settings.set("shell.allow_disk_startup", false)
  settings.save()
end

local PROTOCOL       = "mcdisplay"
local DB_FILE        = "mccontrol.db"
local AUTH_FILE      = "mccontrol.auth"   -- copy of the password hash
local DISPLAY_KEY    = "mcdisplay.key"    -- key file name on pairing disks
local POCKET_KEY     = "mcpocket.key"     -- key file name on pockets
local ONLINE_SECONDS = 70      -- displays say hello every 30 s
local REMOTE_SECONDS = 60      -- pockets say hello every 20 s
local IDLE_LOCK      = 300     -- lock after this many seconds without input
local ORDERS_FILE    = "mccontrol.orders" -- open orders, history, today's totals
local MAX_OPEN       = 50      -- refuse new orders above this many open ones
local ORDER_GAP      = 5       -- seconds between two orders from one terminal
local TERMINAL_OPEN  = 5       -- open orders one terminal may have at once
local HISTORY_SIZE   = 50      -- finished orders kept

local PROGRAM_DIR = fs.getDir(shell.getRunningProgram())
local function programFile(name) return fs.combine(PROGRAM_DIR, name) end

-- Is there anything to protect yet? (true when unsure; works without modules)
local function passwordWasSet()
  if fs.exists(AUTH_FILE) then return true end
  if not fs.exists(DB_FILE) then return false end
  local f = fs.open(DB_FILE, "r")
  if not f then return true end
  local d = textutils.unserialize(f.readAll())
  f.close()
  return type(d) ~= "table" or d.admin ~= nil
end

-- A required module is missing: with a password set that is treated as
-- tampering (restart, never a shell); before the first start, just stop
local function moduleMissing(what, err)
  term.setBackgroundColor(colors.black)
  term.clear()
  term.setCursorPos(1, 1)
  printError(what .. " missing or broken: " .. tostring(err))
  if passwordWasSet() then
    print("Restarting in 15 seconds...")
    sleep(15)
    os.reboot()
  end
  os.pullEvent = oldPullEvent
end

---------------------------------------------------------------------------
-- Shared helpers and security module
---------------------------------------------------------------------------
local okDev, dev = pcall(dofile, programFile("mcdevice.lua"))
if not okDev then return moduleMissing("mcdevice.lua", dev) end
local okSec, sec = pcall(dofile, programFile("mcsecure.lua"))
if not okSec then return moduleMissing("mcsecure.lua", sec) end

local readTable, writeTable = dev.readTable, dev.writeTable
local clearScreen, restartAfter = dev.clearScreen, dev.restartAfter

-- Fault screen: shows a problem; Enter/Ctrl+T opens the shell only with the
-- admin password (or freely if none was ever set). Returns "retry" (a
-- peripheral changed) or "shell".
local function faultScreen(problem)
  local delay = 2
  while true do
    clearScreen()
    print("McDisplay Control - FAULT")
    print()
    print(problem)
    print()
    print("Retries when a peripheral is attached.")
    print("Press Enter for the admin shell.")
    local ev, a = os.pullEventRaw()
    if ev == "peripheral" or ev == "peripheral_detach" then return "retry" end
    if (ev == "key" and a == keys.enter) or ev == "terminate" then
      if not passwordWasSet() then return "shell" end
      local admin = readTable(AUTH_FILE) or (readTable(DB_FILE) or {}).admin
      write("Admin password: ")
      local pw = read("*")
      print("Checking...")
      if admin and sec.checkPassword(admin, pw) then return "shell" end
      print("Wrong password. Wait " .. delay .. " s.")
      sleep(delay)
      delay = math.min(60, delay * 2)
    end
  end
end

---------------------------------------------------------------------------
-- Main program (everything runs inside pcall: errors restart, never a shell)
---------------------------------------------------------------------------
local function main()
  local okMenu, menu = pcall(dofile, programFile("mcmenu.lua"))

  -- Startup checks; problems are shown behind the password
  local db
  while true do
    local problem
    if not okMenu then
      problem = "mcmenu.lua missing or broken: " .. tostring(menu)
    elseif not term.isColor() then
      problem = "This needs an ADVANCED computer (colour + mouse)."
    elseif fs.exists(DB_FILE) or fs.exists(DB_FILE .. ".tmp") then
      if not fs.exists(DB_FILE) then fs.move(DB_FILE .. ".tmp", DB_FILE) end
      db = readTable(DB_FILE)
      if not (db and db.sections and db.displays and db.global) then
        db = nil
        problem = "mccontrol.db is damaged. It was NOT reset. Restore it from the shell."
      end
    else
      db = menu.seed()
      writeTable(DB_FILE, db)
    end
    if not problem then break end
    if faultScreen(problem) == "shell" then return "shell" end
    okMenu, menu = pcall(dofile, programFile("mcmenu.lua"))
  end

  db.remotes = db.remotes or {}
  -- Older databases kept the password only inside the db
  if db.admin and not fs.exists(AUTH_FILE) then writeTable(AUTH_FILE, db.admin) end

  local snapCache = { text = nil, at = 0 }   -- pocket snapshot (snapshotText)
  local function save() snapCache.text = nil; writeTable(DB_FILE, db) end
  local function setAdmin(admin)
    db.admin = admin
    writeTable(AUTH_FILE, admin)
    save()
  end
  -- One shared product selection for boards and terminals (older databases
  -- had one per device): created once, every device follows it
  if menu.migrate(db) then save() end

  -------------------------------------------------------------------------
  -- Security log (own file, newest first, only on this computer)
  -- level: "info", "warn" (worth a look) or "alert" (act on it).
  -- Events with the same `key` within a minute are merged into one entry
  -- with a count, so a flood of forged messages can't flood the log.
  -------------------------------------------------------------------------
  local SECLOG_FILE, SECLOG_SIZE = "mccontrol.seclog", 200
  local secLog = readTable(SECLOG_FILE)
  if type(secLog) ~= "table" then secLog = {} end
  local secLogSaved, secLogDirty = 0, false
  local secUnseen = 0          -- warnings/alerts since the log was last opened

  -- Writes at most every 5 s (unless forced), so floods don't hammer the disk
  local function flushSecLog(force)
    if secLogDirty and (force or os.epoch("utc") - secLogSaved >= 5000) then
      writeTable(SECLOG_FILE, secLog)
      secLogSaved, secLogDirty = os.epoch("utc"), false
    end
  end

  local function secEvent(level, text, key)
    local now = os.epoch("utc")
    if key then
      for i = 1, math.min(#secLog, 20) do
        local e = secLog[i]
        if e.key == key and now - e.t < 60000 then
          e.count, e.t = (e.count or 1) + 1, now
          secLogDirty = true
          flushSecLog()
          return
        end
      end
    end
    table.insert(secLog, 1, { t = now, level = level, text = text, key = key, count = 1 })
    -- Full: the oldest info entry goes first, then the oldest warning;
    -- alerts only when nothing else is left (a flood can't wipe them)
    while #secLog > SECLOG_SIZE do
      local drop
      for _, lvl in ipairs({ "info", "warn" }) do
        for i = #secLog, 2, -1 do
          if secLog[i].level == lvl then drop = i; break end
        end
        if drop then break end
      end
      table.remove(secLog, drop or #secLog)
    end
    if level ~= "info" then secUnseen = secUnseen + 1 end
    secLogDirty = true
    flushSecLog(level ~= "info" and key == nil)
  end

  -- Who did something: the controller itself or a pocket ("Register X")
  local function byWhom(source)
    if source == nil or source == "Register" then return "controller" end
    return (tostring(source):gsub("^Register ", "pocket "))
  end

  -------------------------------------------------------------------------
  -- Network state
  -------------------------------------------------------------------------
  local modemName = nil
  local lastSeen, lastSeq = {}, {}     -- displays and terminals
  local remoteSeen, remoteSeq = {}, {} -- pockets
  local ui                             -- set further down

  -------------------------------------------------------------------------
  -- Automatic updates: the programs on this computer are the release that
  -- displays, terminals and pockets download (see mcupdate.lua)
  -------------------------------------------------------------------------
  local okUpd, upd = pcall(dofile, programFile("mcupdate.lua"))
  local release = {}
  if okUpd then
    local okRel, rel = pcall(upd.release, sec, PROGRAM_DIR)
    if okRel then release = rel end
  end
  -- The pockets' startup file (mcboot.lua as startup.lua). Updates never
  -- touch it, so pockets report its hash and get this copy back when it
  -- differs (tampered with, or from an older install).
  local bootData = nil
  do
    local f = fs.open(programFile("mcboot.lua"), "rb")
    if f then bootData = f.readAll(); f.close() end
  end
  local bootHash = bootData and sec.toHex(sec.sha256(bootData)) or nil
  -- Messages sealed before this start are refused (see handleDisplay)
  local STARTED = os.epoch("utc")
  -- name -> version the device reported (false = program without updates),
  -- version it rolled back, { percent, time } of a running download
  local devVer, devBad, devProgress = {}, {}, {}

  -------------------------------------------------------------------------
  -- Orders (own file, not in the db; pockets get them in the snapshot)
  -------------------------------------------------------------------------
  local function today() return os.date("%Y-%m-%d") end

  local function loadOrders()
    dev.recover(ORDERS_FILE)
    local o = readTable(ORDERS_FILE) or {}
    o.nextNo     = tonumber(o.nextNo) or 1
    o.open       = type(o.open) == "table" and o.open or {}
    o.history    = type(o.history) == "table" and o.history or {}
    o.day        = o.day or today()
    o.dayCount   = tonumber(o.dayCount) or 0
    o.dayRevenue = tonumber(o.dayRevenue) or 0
    return o
  end

  local orders = loadOrders()
  local function saveOrders() snapCache.text = nil; writeTable(ORDERS_FILE, orders) end

  -- Today's totals start again when the date changes
  local function rollDay()
    if orders.day ~= today() then
      orders.day, orders.dayCount, orders.dayRevenue = today(), 0, 0
      saveOrders()
    end
  end

  -- New order sound: the village bell (a loud "ding" with a long ring, like
  -- a service bell) at full volume on EVERY speaker - next to the computer
  -- or anywhere on a wired modem network. One speaker reaches ~48 blocks
  -- (volume 3 is the most Minecraft allows); more speakers cover more.
  -- If a speaker can't play it, two note-block bells instead; the second
  -- note comes from a timer (the network loop must never sleep).
  -- The sound is set in Setup (db.global.orderSound: a Minecraft sound id,
  -- "" = off, nil = the default bell)
  local ORDER_SOUND = "minecraft:block.bell.use"
  local SOUND_PRESETS = {
    { "Village bell", "minecraft:block.bell.use" },
    { "Chime", "minecraft:block.note_block.chime" },
    { "Note block bell", "minecraft:block.note_block.bell" },
    { "XP ding", "minecraft:entity.experience_orb.pickup" },
    { "Level up", "minecraft:entity.player.levelup" },
    { "Amethyst", "minecraft:block.amethyst_block.chime" },
    { "Anvil", "minecraft:block.anvil.land" },
    { "Off", "" },
  }
  local function orderSound()
    local s = db.global.orderSound
    if type(s) ~= "string" then return ORDER_SOUND end
    return s
  end
  local function soundLabel(s)
    for _, p in ipairs(SOUND_PRESETS) do
      if p[2] == s then return p[1] end
    end
    return s   -- a custom sound id
  end
  local function validSound(s)
    return type(s) == "string" and #s <= 64 and s:match("^[%w_%.:/%-]+$") ~= nil
  end

  local chimeTimer
  local function speakers() return { peripheral.find("speaker") } end
  local secondNote = {}   -- speakers that got the fallback's first note
  -- Returns the number of speakers (0 also when the sound is off)
  local function chime()
    local sound = orderSound()
    if sound == "" then return 0 end
    local list = speakers()
    secondNote = {}
    for _, sp in ipairs(list) do
      local ok, played = pcall(sp.playSound, sound, 3, 1)
      if not (ok and played) then
        pcall(sp.playNote, "bell", 3, 16)
        secondNote[#secondNote + 1] = sp
      end
    end
    if #secondNote > 0 then chimeTimer = os.startTimer(0.25) end
    return #list
  end
  local function chimeSecond()
    for _, sp in ipairs(secondNote) do pcall(sp.playNote, "bell", 3, 20) end
    secondNote = {}
  end

  local lastOrderAt = {}  -- per source (terminal or register)

  -- An order already stored for this request (a resend after a lost reply,
  -- also across a controller restart)
  local function findByReq(source, req)
    for _, list in ipairs({ orders.open, orders.history }) do
      for i = 1, math.min(#list, HISTORY_SIZE) do
        local o = list[i]
        if o.req == req and o.terminal == source then return o end
      end
    end
  end

  -- Check and record an order. `avail` maps item id -> item that may be
  -- ordered; names and prices come from there, never from the message.
  -- `o` = { items = {{id, qty}}, total, req }. Returns true, number | false, reason
  local function addOrder(source, avail, o, minGap)
    if type(o.req) ~= "number" or type(o.items) ~= "table" then return false, "Bad order" end
    local prev = findByReq(source, o.req)
    if prev then return true, prev.no end  -- resent: same order
    if #orders.open >= MAX_OPEN then return false, "Too many open orders - please wait" end
    -- One terminal (anyone standing at it) can't fill the whole queue
    if minGap then
      local mine = 0
      for _, x in ipairs(orders.open) do
        if x.terminal == source then mine = mine + 1 end
      end
      if mine >= TERMINAL_OPEN then return false, "Too many open orders here - please wait" end
    end
    local now = os.epoch("utc")
    if minGap and lastOrderAt[source] and now - lastOrderAt[source] < minGap * 1000 then
      return false, "Please wait a moment"
    end
    if #o.items < 1 or #o.items > 20 then return false, "Bad order" end

    local lines, total, seen = {}, 0, {}
    for _, l in ipairs(o.items) do
      if type(l) ~= "table" or type(l.id) ~= "string" or seen[l.id] then return false, "Bad order" end
      local qty = l.qty
      if type(qty) ~= "number" or qty ~= math.floor(qty) or qty < 1 or qty > 20 then
        return false, "Bad order"
      end
      local it = avail[l.id]
      if not it then return false, "An item is no longer available" end
      seen[l.id] = true
      lines[#lines + 1] = { name = it.name, price = it.price, qty = qty }
      total = total + it.price * qty
    end
    total = dev.roundCents(total)
    -- (o.total == o.total rejects NaN, which passes any comparison test)
    if type(o.total) ~= "number" or o.total ~= o.total or math.abs(o.total - total) > 0.001 then
      return false, "Prices changed - check your order"
    end

    local no = orders.nextNo
    orders.nextNo = no % 999 + 1
    orders.open[#orders.open + 1] = {
      no = no, terminal = source, req = o.req, time = now, items = lines, total = total,
      status = "open",
    }
    saveOrders()
    lastOrderAt[source] = now
    chime()
    if ui then ui.status = "New order #" .. no .. " (" .. source .. ")" end
    os.queueEvent("mc_redraw")
    return true, no
  end

  -- From a terminal: only what that terminal offers, while it is open
  local function placeOrder(name, d, msg)
    if d.closed and not findByReq(name, msg.req) then
      return false, "Ordering is closed"
    end
    local avail = {}
    for _, s in ipairs(menu.resolve(db, d).sections) do
      for _, it in ipairs(s.items) do
        if not it.soldOut then avail[it.id] = it end   -- shown, but not orderable
      end
    end
    return addOrder(name, avail, msg, ORDER_GAP)
  end

  -- At the register (controller or pocket): the whole catalog, minus sold out
  local function registerOrder(source, args)
    local avail = {}
    for _, s in ipairs(db.sections) do
      for _, it in ipairs(s.items) do
        if not it.soldOut then avail[it.id] = it end
      end
    end
    return addOrder(source, avail, args, nil)
  end

  -- Move an open order to the history as "done" or "cancelled". Today's
  -- totals count an order on the day it is finished.
  local function finishOrder(no, status)
    for i, o in ipairs(orders.open) do
      if o.no == no then
        table.remove(orders.open, i)
        o.status, o.finished = status, os.epoch("utc")
        table.insert(orders.history, 1, o)
        while #orders.history > HISTORY_SIZE do table.remove(orders.history) end
        if status == "done" then
          rollDay()
          orders.dayCount = orders.dayCount + 1
          orders.dayRevenue = dev.roundCents(orders.dayRevenue + o.total)
        end
        saveOrders()
        return true
      end
    end
    return false
  end

  local function openModem()
    modemName = dev.openModem()
    return modemName ~= nil
  end

  local function isOnline(name) return dev.seenWithin(lastSeen, name, ONLINE_SECONDS) end
  local function remoteOnline(name) return dev.seenWithin(remoteSeen, name, REMOTE_SECONDS) end

  -- Signed message to a display or pocket
  local function sendSigned(entry, name, dir, msg)
    if modemName and entry and entry.id and entry.key then
      rednet.send(entry.id, sec.seal(sec.fromHex(entry.key), name, dir, msg), PROTOCOL)
    end
  end

  -------------------------------------------------------------------------
  -- Key rotation: entry.rekey = { key = new key (hex), offer } while the
  -- device has not used the new key yet. The old key keeps working until
  -- the first message signed with the new one arrives.
  -------------------------------------------------------------------------
  local function rotateKey(entry, name, dir)
    -- A copied key: whoever has it could read the new one too
    if not entry or not entry.key or entry.copiedBy then return false end
    if not entry.rekey then
      local newKey = sec.randomBytes(32)
      entry.rekey = { key = sec.toHex(newKey), offer = sec.rekeyOffer(sec.fromHex(entry.key), newKey) }
      secEvent("info", "New key sent to '" .. name .. "'")
      save()
    end
    sendSigned(entry, name, dir, { type = "rekey", offer = entry.rekey.offer })
    return true
  end

  -- Open a message with the current key, or with the pending new key (which
  -- then becomes the key)
  -- Returns the message, or nil and why it was refused
  local function openMessage(entry, env, dir, last)
    local msg, why = sec.open(sec.fromHex(entry.key), env, dir, last)
    if msg or not entry.rekey then return msg, why end
    local msg2 = sec.open(sec.fromHex(entry.rekey.key), env, dir, last)
    if msg2 then
      entry.key, entry.rekey = entry.rekey.key, nil
      save()
      secEvent("info", "New key active: '" .. tostring(env.name) .. "'")
      if ui then ui.status = "New key active: " .. tostring(env.name) end
      os.queueEvent("mc_redraw")
    end
    return msg2, why
  end

  -- The admin password hash never leaves the controller: devices are
  -- allowed to stop by an "allow_stop" message (deviceScreen)

  local function forgetDevice(name)
    lastSeen[name], lastSeq[name], remoteSeen[name], remoteSeq[name] = nil, nil, nil, nil
    devVer[name], devBad[name], devProgress[name] = nil, nil, nil
    lastOrderAt[name] = nil
  end

  -- What an order status board shows: numbers and their status, no contents.
  -- A closed board shows only the logo (and gets no numbers).
  local function boardState(d)
    if d.closed then return { title = db.global.title, closed = true, orders = {} } end
    local list = {}
    for _, o in ipairs(orders.open) do
      list[#list + 1] = { no = o.no, status = o.status }
    end
    return { title = db.global.title, orders = list }
  end

  -- What a kitchen display shows: every open order with its items.
  -- A closed kitchen gets no orders.
  local function kitchenState(d)
    if d.closed then return { closed = true, orders = {} } end
    local list = {}
    for _, o in ipairs(orders.open) do
      local items = {}
      for _, l in ipairs(o.items or {}) do items[#items + 1] = { name = l.name, qty = l.qty } end
      list[#list + 1] = { no = o.no, status = o.status, terminal = o.terminal, time = o.time,
        items = items }
    end
    return { orders = list }
  end

  local function pushTo(name)
    local d = db.displays[name]
    if not d then return end
    local msg = { type = "state" }
    if menu.isStatusBoard(d) then msg.board = boardState(d)
    elseif menu.isKitchen(d) then msg.kitchen = kitchenState(d)
    else msg.menu = menu.resolve(db, d) end
    sendSigned(d, name, "c2d", msg)
  end

  local function pushAll()
    for name in pairs(db.displays) do pushTo(name) end
  end

  -- After any order change: status boards and kitchens show the new state
  local function pushBoards()
    for name, d in pairs(db.displays) do
      if menu.isStatusBoard(d) or menu.isKitchen(d) then pushTo(name) end
    end
  end

  -- What pockets see: everything except keys and the password hash
  -- The snapshot travels as one compact, already serialized string: built
  -- once, reused for every pocket and every hello until something changes
  -- (save/saveOrders clear it) or it is a few seconds old (online states).
  -- Serializing the whole menu in Lua is the slow part of a pocket connecting.
  local function snapshotText()
    local now = os.epoch("utc")
    if snapCache.text and now - snapCache.at < 3000 then return snapCache.text end
    -- Shallow copies: only what pockets may see (no keys, no password hash)
    local copy = {}
    for k, v in pairs(db) do copy[k] = v end
    copy.admin, copy.remotes = nil, nil
    local displays, online = {}, {}
    for name, d in pairs(db.displays) do
      local c = {}
      for k, v in pairs(d) do c[k] = v end
      c.paired = d.key ~= nil
      c.key, c.id, c.rekey, c.copiedBy = nil, nil, nil, nil
      displays[name] = c
      online[name] = isOnline(name)
    end
    copy.displays = displays
    local history = {}
    for i = 1, math.min(20, #orders.history) do history[i] = orders.history[i] end
    rollDay()
    local snap = {
      db = copy, online = online,
      orders = {
        open = orders.open, history = history, day = orders.day,
        dayCount = orders.dayCount, dayRevenue = orders.dayRevenue,
      },
    }
    local ok, text = pcall(textutils.serialize, snap, { compact = true })
    if not ok then text = textutils.serialize(snap) end
    snapCache.text, snapCache.at = text, now
    return text
  end

  -- Each pocket gets its own permissions with the snapshot (nil = everything)
  local function sendSnapshot(name, text)
    local r = db.remotes[name]
    if not r then return end
    sendSigned(r, name, "c2p", { type = "snapshot", data = text or snapshotText(), perms = r.perms })
  end

  local function broadcastSnapshots()
    snapCache.text = nil       -- called after a change: build it fresh
    local text = snapshotText()
    for name in pairs(db.remotes) do
      if remoteOnline(name) then sendSnapshot(name, text) end
    end
  end

  -- Order actions (controller UI and pockets). `source` names the register.
  local orderActions = {
    placeOrder = function(args, source) return registerOrder(source, args) end,
    finishOrder = function(args)
      if args.status ~= "done" and args.status ~= "cancelled" then return false, "Bad value" end
      if not finishOrder(args.no, args.status) then return false, "That order is no longer open" end
      return true
    end,
    -- received ("open") -> "preparing" -> "ready" (shown on status boards)
    setOrderStatus = function(args)
      if args.status ~= "open" and args.status ~= "preparing" and args.status ~= "ready" then
        return false, "Bad value"
      end
      for _, o in ipairs(orders.open) do
        if o.no == args.no then
          o.status = args.status
          saveOrders()
          return true
        end
      end
      return false, "That order is no longer open"
    end,
    clearHistory = function(_, source)
      orders.history = {}
      saveOrders()
      secEvent("info", "Order history cleared (by " .. byWhom(source) .. ")")
      return true
    end,
    -- Everything: open orders, history and today's totals; numbers start at 1
    resetOrders = function(_, source)
      local open = #orders.open
      orders.open, orders.history = {}, {}
      orders.nextNo = 1
      orders.day, orders.dayCount, orders.dayRevenue = today(), 0, 0
      lastOrderAt = {}
      saveOrders()
      secEvent("warn", "All orders reset, " .. open .. " open discarded (by " .. byWhom(source) .. ")")
      return true
    end,
  }

  -- The one place where data changes: run an action, save, update everyone.
  -- Returns ok, err, info (info = order number for placeOrder)
  local function applyAction(action, args, source)
    if type(action) == "string" and orderActions[action] and type(args) == "table" then
      local ok, res = orderActions[action](args, source or "Register")
      if not ok then return false, res end
      pushBoards()
      broadcastSnapshots()
      os.queueEvent("mc_redraw")
      return true, nil, res
    end
    local fn = menu.actions[action]
    if type(action) ~= "string" or not fn or type(args) ~= "table" then
      return false, "Unknown action"
    end
    local ok, target = fn(db, args)
    if not ok then return false, target end
    save()
    if target == "all" then pushAll() elseif target ~= "none" then pushTo(target) end
    if action == "forget" then
      forgetDevice(args.name)
      secEvent("warn", "Device '" .. tostring(args.name) .. "' forgotten (by " .. byWhom(source) .. ")")
    end
    broadcastSnapshots()
    os.queueEvent("mc_redraw")
    return true
  end

  -------------------------------------------------------------------------
  -- Network loop: only signed messages from paired displays/pockets count
  -------------------------------------------------------------------------
  -- A hello tells us the device's program version: offer the release if
  -- it differs (and the device didn't roll this release back)
  local function updateHello(entry, name, dir, kind, msg)
    devVer[name] = type(msg.ver) == "string" and msg.ver or false
    local bad = type(msg.bad) == "string" and msg.bad or nil
    local r = release[kind]
    if bad and bad ~= devBad[name] and r and bad == r.ver then
      secEvent("warn", "Update failed on '" .. name .. "' and was rolled back")
    end
    devBad[name] = bad
    if r and devVer[name] and devVer[name] ~= r.ver and devBad[name] ~= r.ver then
      sendSigned(entry, name, dir, upd.offer(r))
    end
  end

  local function serveChunk(entry, name, dir, kind, msg)
    local r = release[kind]
    if not r or msg.ver ~= r.ver then return end
    local c = upd.chunk(r, msg.file, msg.i)
    if c then
      sendSigned(entry, name, dir, c)
      devProgress[name] = { pct = upd.percent(r, msg.file, msg.i), at = os.epoch("utc") }
    end
  end

  -- A device stays on the computer it first spoke from. Pairing again
  -- clears that, so a correctly signed message from another computer means
  -- someone has a copy of the key: refused, and never sent anything (a new
  -- key over the air would reach the copy too).
  local function pinned(entry, name, id, what)
    if entry.id == nil then
      entry.id, entry.copiedBy = id, nil
      save()
      return true
    end
    if entry.id == id then return true end
    if entry.copiedBy ~= id then
      entry.copiedBy = id
      save()
    end
    secEvent("alert", what .. " '" .. name .. "': its key was used from computer #" .. id
      .. " (it runs on #" .. entry.id .. "). Someone has a copy - "
      .. (what == "Pocket" and "pair it again with a new password." or "make a New disk for it."),
      "copy|" .. name .. "|" .. id)
    return false
  end

  -- Hello: the startup file (mcboot.lua) and what the device cleaned up
  -- when it started (devices from before this send neither)
  local function checkBoot(entry, name, dir, msg, what)
    if type(msg.boot) == "string" and bootHash and msg.boot ~= bootHash then
      secEvent("warn", what .. " '" .. name .. "': startup file differed (changed, or an older"
        .. " install) - restored", "boot|" .. name)
      sendSigned(entry, name, dir, { type = "boot_fix", data = bootData })
    end
    if type(msg.fixed) == "table" and #msg.fixed > 0 then
      local list = {}
      for i = 1, math.min(#msg.fixed, 5) do list[i] = dev.fit(tostring(msg.fixed[i]), 20) end
      secEvent("warn", what .. " '" .. name .. "' removed at start: " .. table.concat(list, ", "),
        "fixed|" .. name)
    end
  end

  local function handleDisplay(id, env, d)
    -- display messages are tiny; terminal orders are bigger
    if #env.body > (menu.isTerminal(d) and 4096 or 1024) then return false, false, "too large" end
    -- Nothing sealed before the controller started (replays after a restart)
    local msg, why = openMessage(d, env, "d2c", lastSeq[env.name] or STARTED)
    if not msg then return false, false, why end
    local name = env.name
    if not pinned(d, name, id, "Device") then return true, false end   -- logged as alert
    lastSeq[name] = msg.seq
    local wasOnline = isOnline(name)
    lastSeen[name] = os.epoch("utc")
    if msg.type == "hello" then
      pushTo(name)
      updateHello(d, name, "c2d", d.kind or "display", msg)
      if d.rekey then rotateKey(d, name, "c2d") end   -- resend a pending new key
      checkBoot(d, name, "c2d", msg, "Device")
    elseif msg.type == "update_get" then
      serveChunk(d, name, "c2d", d.kind or "display", msg)
      return true, true   -- no redraw for every chunk
    elseif msg.type == "order" and menu.isTerminal(d) then
      local ok, res = placeOrder(name, d, msg)
      sendSigned(d, name, "c2d", {
        type = "order_result", req = msg.req, ok = ok,
        no = ok and res or nil, err = (not ok) and res or nil,
      })
      if ok then pushBoards(); broadcastSnapshots() end
    elseif msg.type == "kitchen_action" and menu.isKitchen(d) then
      -- Kitchen: next/previous status, or collected (done)
      local ok, err
      if msg.status == "done" then
        ok, err = applyAction("finishOrder", { no = msg.no, status = "done" }, name)
      else
        ok, err = applyAction("setOrderStatus", { no = msg.no, status = msg.status }, name)
      end
      sendSigned(d, name, "c2d", { type = "kitchen_result", req = msg.req, ok = ok, err = err })
    end
    if not wasOnline then broadcastSnapshots() end
    return true
  end

  local function handleRemote(id, env, r)
    if #env.body > 4096 then return false, false, "too large" end   -- actions are small
    local msg, why = openMessage(r, env, "p2c", remoteSeq[env.name] or STARTED)
    if not msg then return false, false, why end
    local name = env.name
    if not pinned(r, name, id, "Pocket") then return true, false end   -- logged as alert
    remoteSeq[name] = msg.seq
    remoteSeen[name] = os.epoch("utc")
    if msg.type == "hello" then
      sendSnapshot(name)
      updateHello(r, name, "c2p", "pocket", msg)
      if r.rekey then rotateKey(r, name, "c2p") end
      checkBoot(r, name, "c2p", msg, "Pocket")
    elseif msg.type == "update_get" then
      serveChunk(r, name, "c2p", "pocket", msg)
      return true, true
    elseif msg.type == "action" then
      local ok, err, info
      if menu.allowed(r.perms, msg.action) then
        ok, err, info = applyAction(msg.action, msg.args, "Register " .. name)
      else
        -- The pocket UI hides this, so a request here is worth a look
        ok, err = false, "No permission"
        secEvent("warn", "Pocket '" .. name .. "' tried '" .. dev.fit(tostring(msg.action), 24)
          .. "' without permission", "perm|" .. name .. "|" .. tostring(msg.action))
      end
      sendSigned(r, name, "c2p", { type = "result", req = msg.req, ok = ok, err = err, info = info })
      if not ok then sendSnapshot(name) end   -- success already broadcast one
    end
    return true
  end

  local function sendHelloRequests()
    for name, d in pairs(db.displays) do sendSigned(d, name, "c2d", { type = "hello_request" }) end
  end

  local secLogTimer          -- saves merged log entries now and then

  -- Flood protection. Rednet sender ids can be faked, so this only stops
  -- floods of *rejected* messages: a sender with more than FLOOD_MAX of
  -- them within 2 s is ignored for 10 s (checking signatures costs time).
  -- Valid messages never count.
  local FLOOD_MAX = 10
  local flood = {}           -- id -> { start, n, until }
  local rejWindow = { start = 0, n = 0 }   -- rejected messages this minute
  local function floodBlocked(id, env)
    local f = flood[id]
    if not (f ~= nil and f["until"] ~= nil and os.epoch("utc") < f["until"]) then return false end
    -- Someone faking the id of a real device must not shut that device out:
    -- its own name from its own computer still gets checked
    local n = type(env) == "table" and type(env.name) == "string" and env.name
    local e = n and (db.displays[n] or db.remotes[n])
    return not (e and e.id == id)
  end
  local function noteRejected(id)
    local now = os.epoch("utc")
    local f = flood[id]
    if not f or now - f.start > 2000 then
      f = { start = now, n = 0 }
      flood[id] = f
    end
    f.n = f.n + 1
    if f.n > FLOOD_MAX then
      f["until"], f.start, f.n = now + 10000, now, 0
      secEvent("warn", "Computer #" .. tostring(id) .. " sent a flood of bad messages - ignored for"
        .. " 10 s at a time", "flood|" .. tostring(id))
    end
    -- Old entries go, so a flood of fake ids can't fill the memory
    local count = 0
    for k, v in pairs(flood) do
      if now - v.start > 20000 and not (v["until"] and now < v["until"]) then flood[k] = nil
      else count = count + 1 end
    end
    if count > 500 then flood = {} end
  end

  local function netLoop()
    secLogTimer = os.startTimer(10)
    while true do
      if not modemName then
        if openModem() then
          sendHelloRequests()
        else
          os.queueEvent("mc_redraw")
          -- (only the chime timer can be lost here, which does not matter)
          repeat local ev = os.pullEvent() until ev == "peripheral"
        end
        secLogTimer = os.startTimer(10)   -- the wait above threw it away
        os.queueEvent("mc_redraw")
      else
        local ev, a, env, proto = os.pullEvent()
        if ev == "rednet_message" and proto == PROTOCOL and not floodBlocked(a, env) then
          local ok, quiet, why = false, false, "malformed"
          local claimed = type(env) == "table" and type(env.name) == "string" and env.name or nil
          if claimed and type(env.body) == "string" then
            local d, r = db.displays[claimed], db.remotes[claimed]
            if d and d.key then
              ok, quiet, why = handleDisplay(a, env, d)
            elseif r and r.key then
              ok, quiet, why = handleRemote(a, env, r)
            else
              why = "unknown or unpaired device"
            end
          end
          if not ok then
            -- Merged per sender and reason, whatever name it claims (see
            -- secEvent); too many in a short time blocks that sender
            local who = claimed and ("'" .. dev.fit(claimed, 20) .. "'") or "?"
            local now = os.epoch("utc")
            if now - rejWindow.start > 60000 then rejWindow.start, rejWindow.n = now, 0 end
            rejWindow.n = rejWindow.n + 1
            if rejWindow.n > 20 then
              -- Many different senders (faked ids): one line for all of them
              secEvent("warn", "Flood of rejected messages from changing computer ids", "rej|flood")
            else
              secEvent("warn", "Rejected message from computer #" .. tostring(a) .. " as " .. who
                .. ": " .. tostring(why or "refused"),
                "rej|" .. tostring(a) .. "|" .. tostring(why))
            end
            noteRejected(a)
          end
          if not quiet then os.queueEvent("mc_redraw") end
        elseif ev == "timer" and a == secLogTimer then
          flushSecLog()
          secLogTimer = os.startTimer(10)
        elseif ev == "timer" and a == chimeTimer then
          chimeTimer = nil
          chimeSecond()
        elseif ev == "peripheral_detach" and a == modemName then
          modemName = nil
          os.queueEvent("mc_redraw")
        end
      end
    end
  end

  -------------------------------------------------------------------------
  -- Pairing
  -------------------------------------------------------------------------
  local function findDisk()
    for _, drv in ipairs({ peripheral.find("drive") }) do
      if drv.isDiskPresent() and drv.getMountPath() then return drv end
    end
  end

  local function nameTaken(name, kind)
    if kind == "display" then return db.remotes[name] ~= nil end
    return db.displays[name] ~= nil
  end

  local PROGRAMS = { display = "mcdisplay.lua", terminal = "mcterminal.lua", status = "mcstatus.lua",
    kitchen = "mckitchen.lua" }

  -- Copy files { {from here, to name on mount}, ... }. Checks that all exist
  -- and fit before writing anything. Returns nil or a problem.
  local function copyFiles(mount, list, extra)
    local needed = extra or 0
    for _, f in ipairs(list) do
      local src = programFile(f[1])
      if not fs.exists(src) then return "Missing " .. f[1] .. " here - run the installer again" end
      needed = needed + fs.getSize(src)
      local dest = fs.combine(mount, f[2])
      if fs.exists(dest) then needed = needed - fs.getSize(dest) end
    end
    if fs.getFreeSpace(mount) < needed then return "Not enough space on the disk" end
    for _, f in ipairs(list) do
      local dest = fs.combine(mount, f[2])
      if fs.exists(dest) then fs.delete(dest) end
      fs.copy(programFile(f[1]), dest)
    end
  end

  -- Display or order terminal: fresh key on a floppy, plus its program and
  -- an installer (mcdisk.lua as the disk's startup.lua), so booting a new
  -- computer next to the disk sets it up. Returns a status message.
  local function pairDisplay(name, kind)
    kind = kind or "display"
    if nameTaken(name, "display") then return "A pocket already uses that name" end
    local existing = db.displays[name]
    if existing and (existing.kind or "display") ~= kind then
      return "'" .. name .. "' is a " .. (existing.kind or "display") .. " - pick another name"
    end
    local drv = findDisk()
    if not drv then return "Put a floppy into a disk drive attached here" end
    local mount = drv.getMountPath()

    -- The disk installer picks the program it finds: remove the other one
    for k, prog in pairs(PROGRAMS) do
      local stale = fs.combine(mount, prog)
      if k ~= kind and fs.exists(stale) then fs.delete(stale) end
    end
    -- A failure here keeps the old key: nothing below has run yet
    local problem = copyFiles(mount, {
      { PROGRAMS[kind], PROGRAMS[kind] },
      { "mcsecure.lua", "mcsecure.lua" },
      { "mcdevice.lua", "mcdevice.lua" },
      { "mcupdate.lua", "mcupdate.lua" },
      { "mcboot.lua", "mcboot.lua" },
      { "mcdisk.lua", "startup.lua" },
    }, 1024)
    if problem then return problem end

    local key = sec.toHex(sec.randomBytes(32))
    local f = fs.open(fs.combine(mount, DISPLAY_KEY), "w")
    if not f then return "Could not write to the disk" end
    f.write(textutils.serialize({
      name = name, key = key, controllerId = os.getComputerID(),   -- no password hash
    }))
    f.close()
    pcall(drv.setDiskLabel, "Pairing: " .. name)

    local d = existing or menu.newDisplay(db, kind)
    d.key, d.id, d.rekey, d.copiedBy = key, nil, nil, nil   -- the old key (if any) stops working now
    db.displays[name] = d
    forgetDevice(name)
    save()
    broadcastSnapshots()
    secEvent("warn", "Pairing disk made for " .. kind .. " '" .. name .. "'" .. (existing and " (old key stopped)" or ""))
    return "Disk ready: boot '" .. name .. "' next to it (or type disk/startup)"
  end

  local POCKET_FILES = {
    { "mcpocket.lua", "mcpocket.lua" },
    { "mcmenu.lua", "mcmenu.lua" },
    { "mcsecure.lua", "mcsecure.lua" },
    { "mcdevice.lua", "mcdevice.lua" },
    { "mcupdate.lua", "mcupdate.lua" },
    { "mcboot.lua", "startup.lua" },
  }

  -- Check a paired pocket in the drive and put it back the way the
  -- controller set it up: its startup file and programs, nothing else that
  -- runs at boot, boot settings as they should be. Its key stays.
  -- Runs by itself when a pocket goes into the drive (diskLoop).
  local POCKET_KEEP = { [POCKET_KEY] = true, ["mcpocket.perms"] = true, [".settings"] = true,
    ["mcupdate.hashes"] = true,
    ["mcupdate.bad"] = true }
  for _, f in ipairs(POCKET_FILES) do POCKET_KEEP[f[2]] = true end

  local function repairPocket(mount)
    if not mount or not fs.exists(fs.combine(mount, POCKET_KEY)) then
      return nil, "That is not a paired pocket - pair it with + Pair device"
    end
    local pair = dev.readTable(fs.combine(mount, POCKET_KEY))
    local name = type(pair) == "table" and type(pair.name) == "string" and pair.name or "?"
    local found = {}   -- signs of tampering

    -- 1. The startup file: updates never change it, so any difference
    --    means it was edited (or it is from an older install)
    local start = fs.combine(mount, "startup.lua")
    local sf = fs.exists(start) and not fs.isDir(start) and fs.open(start, "rb")
    local current = sf and sf.readAll()
    if sf then sf.close() end
    if bootData and current ~= bootData then found[#found + 1] = "startup.lua changed" end

    -- 2. Anything else the shell would run at boot, update leftovers that
    --    mcboot.lua could "restore", and unknown files
    local unknown = {}
    for _, f in ipairs(fs.list(mount)) do
      local p = fs.combine(mount, f)
      if f == "startup" or (f:match("^startup") and f ~= "startup.lua") then
        fs.delete(p); found[#found + 1] = f .. " removed"
      elseif f == "mcupdate.pending" or f:match("%.bak$") or f:match("%.new$") or f:match("%.tmp$") then
        fs.delete(p)
      elseif not POCKET_KEEP[f] then
        unknown[#unknown + 1] = f
      end
    end

    -- 3. Boot settings: startup must run, and never from a disk
    local setPath = fs.combine(mount, ".settings")
    local s = dev.readTable(setPath)
    if type(s) == "table" then
      local changed = false
      if s["shell.allow_startup"] == false then
        found[#found + 1] = "startup switched off"
        s["shell.allow_startup"], changed = nil, true
      end
      if s["shell.allow_disk_startup"] ~= false then s["shell.allow_disk_startup"], changed = false, true end
      if changed then dev.writeTable(setPath, s) end
    elseif fs.exists(setPath) then
      fs.delete(setPath); found[#found + 1] = "broken settings removed"
    end

    -- 4. Fresh programs and startup file (an old version just gets updated)
    local problem = copyFiles(mount, POCKET_FILES)
    if problem then return name, problem end

    if #unknown > 0 then
      secEvent("info", "Pocket '" .. name .. "' has other files: "
        .. dev.fit(table.concat(unknown, ", "), 60))
    end
    if #found > 0 then
      secEvent("alert", "Pocket '" .. name .. "' was tampered with (" .. table.concat(found, ", ")
        .. ") - repaired. Its password may be known: pair it again with a new one.")
      return name, "Pocket '" .. name .. "' was TAMPERED with - repaired, see Security log"
    end
    secEvent("info", "Pocket '" .. name .. "' checked in the drive: OK")
    return name, "Pocket '" .. name .. "' checked: OK. Take it out and reboot it."
  end

  local function checkPocket()
    local drv = findDisk()
    if not drv then return "Put the pocket computer into the disk drive" end
    local _, status = repairPocket(drv.getMountPath())
    return status
  end

  -- Pocket: key wrapped with the pocket password, plus the programs.
  -- Returns a status message.
  local function pairPocket(ui, name)
    if nameTaken(name, "pocket") then return "A display already uses that name" end
    local drv = findDisk()
    if not drv then return "Put the pocket computer into the disk drive" end
    local mount = drv.getMountPath()

    local pw
    while true do
      pw = ui.prompt("Pocket password (8+)", "", "*")
      if pw == "" then return "Cancelled" end
      if #pw < 8 then
        ui.status = "Too short"
      elseif ui.prompt("Repeat password", "", "*") ~= pw then
        ui.status = "Did not match"
      else
        break
      end
      ui.busy(ui.status .. " - try again")
      sleep(1)
    end
    local target = fs.combine(mount, "startup.lua")
    if fs.exists(target) and not ui.confirm("Replace startup.lua on it") then return "Cancelled" end

    ui.busy("Encrypting key...")
    local key = sec.randomBytes(32)
    local wrapped = sec.wrapKey(key, pw)
    pw = nil

    local problem = copyFiles(mount, POCKET_FILES, 2048)
    if problem then return problem end
    local f = fs.open(fs.combine(mount, POCKET_KEY), "w")
    if not f then return "Could not write to the pocket" end
    f.write(textutils.serialize({ name = name, controllerId = os.getComputerID(), wrapped = wrapped }))
    f.close()
    -- Permissions the pocket remembered from an earlier pairing no longer count
    pcall(fs.delete, fs.combine(mount, "mcpocket.perms"))
    -- A pocket in the drive takes the disk label as its computer label
    pcall(drv.setDiskLabel, "Pocket: " .. name)

    -- New pockets may only take orders until you give them more; a pocket
    -- paired again keeps what it had
    local old = db.remotes[name]
    local perms = old and old.perms or (not old and { orders = true }) or nil
    db.remotes[name] = { key = sec.toHex(key), perms = perms }
    forgetDevice(name)
    save()
    secEvent("warn", "Pocket '" .. name .. "' paired")
    return "Pocket '" .. name .. "' paired (" .. (old and "permissions kept" or "Orders only - change in Devices") .. "). Reboot it."
  end

  -------------------------------------------------------------------------
  -- UI
  -------------------------------------------------------------------------
  local store = {
    getDb     = function() return db end,
    getOrders = function() rollDay(); return orders end,
    run       = function(action, args) return applyAction(action, args, "Register") end,
    isOnline = isOnline,
    isPaired = function(name)
      local d = db.displays[name]
      return d ~= nil and d.key ~= nil
    end,
  }

  -- Returns the new password hash, or nil when the prompt timed out (the
  -- screen locked) and `canCancel` is set. Empty input cancels as well.
  local function askNewPassword(title, canCancel)
    local note = ""
    while true do
      ui.blankScreen(title, {
        "Choose the admin password (at least 6 characters).",
        "It protects this computer. It never leaves it.",
        "", note,
      })
      local a = ui.prompt("New password", "", "*")
      if ui.locked or (canCancel and a == "") then
        if canCancel then return nil end
        ui.locked = false     -- first start: nothing to protect yet, ask again
      elseif #a < 6 then
        note = "Too short."
      elseif ui.prompt("Repeat password", "", "*") ~= a then
        note = "The passwords did not match."
      else
        ui.busy("Saving password...")
        return sec.newPassword(a)
      end
    end
  end

  -- Wrong passwords: the wait doubles (2 s .. 60 s) and is kept in a file,
  -- so restarting the controller (anyone can, from a computer next to it)
  -- does not reset it
  local FAIL_FILE = "mccontrol.fail"
  local function failState()
    local f = readTable(FAIL_FILE)
    return type(f) == "table" and tonumber(f.n) or 0, type(f) == "table" and tonumber(f.t) or 0
  end
  local function failWait()
    local n, t = failState()
    if n <= 0 then return 0 end
    local wait = math.min(60, 2 ^ n) - (os.epoch("utc") - t) / 1000
    return math.max(0, math.ceil(wait))
  end

  local function unlock()
    local note = ""
    while true do
      local wait = failWait()
      if wait > 0 then
        ui.busy("Wrong password before. Wait " .. wait .. " s.")
        sleep(wait)
      end
      ui.blankScreen("McDisplay Control - Locked", {
        "Enter the admin password to unlock.",
        "Displays and pockets keep working while locked.",
        "",
        not modemName and "WARNING: no ender modem attached." or "",
        #orders.open > 0 and (#orders.open .. " open order(s) waiting.") or "",
        secUnseen > 0 and (secUnseen .. " new security warning(s) - see Security log.") or "",
        note,
      })
      local pw = ui.prompt("Password", "", "*")
      ui.busy("Checking...")
      if sec.checkPassword(db.admin, pw) then
        if fs.exists(FAIL_FILE) then fs.delete(FAIL_FILE) end
        secEvent("info", "Controller unlocked")
        -- Stored with fewer rounds than now (older version): hash it again
        if (tonumber(db.admin.iter) or 0) < sec.PBKDF2_ITERATIONS then
          ui.busy("Strengthening the password hash...")
          setAdmin(sec.newPassword(pw))
        end
        return
      end
      local n = failState()
      writeTable(FAIL_FILE, { n = n + 1, t = os.epoch("utc") })
      secEvent("warn", "Wrong admin password at the controller", "badpw")
      note = "Wrong password."
    end
  end

  -- Update status of every display, terminal and pocket
  local function updateStatus(name, kind)
    local r = release[kind]
    local online
    if kind == "pocket" then online = remoteOnline(name) else online = isOnline(name) end
    local v, p = devVer[name], devProgress[name]
    if not r then return "release incomplete", colors.red end
    if v == nil then return online and "waiting for hello" or "offline", colors.gray end
    if v == false then return "too old - use New disk", colors.orange end
    if v == r.ver then return "up to date", colors.green end
    if devBad[name] == r.ver then return "failed (rolled back)", colors.red end
    if p and os.epoch("utc") - p.at < 15000 then return "updating " .. p.pct .. "%", colors.yellow end
    return "out of date", colors.orange
  end

  local KIND_LABEL = { display = "menu board", terminal = "terminal", status = "status board",
    kitchen = "kitchen",
    pocket = "pocket" }

  -- Ask for a device name; nil when cancelled or invalid (status says why).
  -- `existing(name)` tells whether re-pairing it needs a confirmation.
  local function askName(label, existing)
    local name = ui.prompt(label, "")
    if name == "" then return nil end
    if #name > 32 then ui.status = "Name too long (max 32)"; return nil end
    if existing(name) and not ui.confirm("'" .. name .. "' exists. Give it a new key") then
      return nil
    end
    return name
  end

  -- Chooser: what kind of device to pair, and how
  local pairScreen = function()
    local function pairWith(label, existing, pair)
      return function()
        local name = askName(label, existing)
        if not name then return end
        ui.status = pair(name)
        ui.popScreen()
      end
    end
    local function isDisplay(name) return db.displays[name] ~= nil end
    local function isPocket(name) return db.remotes[name] ~= nil end
    return { build = function()
      local rows = {}
      local function option(title, how, fn)
        rows[#rows + 1] = { cols = { { t = "> " .. title, w = 28 }, { t = how, rest = true } },
          fg = colors.yellow, onClick = fn }
        rows[#rows + 1] = { text = "" }
      end
      option("Menu board (display)", "makes a floppy disk",
        pairWith("Menu board name", isDisplay, function(n) return pairDisplay(n, "display") end))
      option("Order terminal (touch)", "makes a floppy disk",
        pairWith("Terminal name", isDisplay, function(n) return pairDisplay(n, "terminal") end))
      option("Order status board", "makes a floppy disk",
        pairWith("Status board name", isDisplay, function(n) return pairDisplay(n, "status") end))
      option("Kitchen display (touch)", "makes a floppy disk",
        pairWith("Kitchen name", isDisplay, function(n) return pairDisplay(n, "kitchen") end))
      option("Pocket remote", "pocket goes into the drive",
        pairWith("Pocket name", isPocket, function(n) return pairPocket(ui, n) end))
      for _, line in ipairs({
        "Boards / terminal: put a floppy into the drive",
        "here first. Then put the disk into a drive next to",
        "the new computer and turn it on. The disk is wiped",
        "once the device is set up.",
      }) do
        rows[#rows + 1] = { text = line, fg = colors.lightGray }
      end
      return {
        title = "Pair a new device",
        toolbar = { { "< Back", ui.popScreen } },
        rows = rows,
        help = "Click the kind of device",
      }
    end }
  end

  -- Everything paired with this controller, in one place
  -- One device: kind, connection, program, key, and what can be done
  local deviceScreen = function(name, isPocket)
    return { build = function()
      local entry = isPocket and db.remotes[name] or db.displays[name]
      if not entry then return nil end
      local kind = isPocket and "pocket" or (entry.kind or "display")
      local online = isPocket and remoteOnline(name) or isOnline(name)
      local dir = isPocket and "c2p" or "c2d"
      local s, c = updateStatus(name, kind)
      local keyS, keyC
      if not entry.key then keyS, keyC = "none (not paired)", colors.red
      elseif entry.copiedBy then
        keyS, keyC = "COPIED (used by computer #" .. entry.copiedBy .. ")", colors.red
      elseif entry.rekey then
        keyS, keyC = online and "new key being sent" or "new key waits until online", colors.yellow
      else keyS, keyC = "active", colors.green end

      local function row(label, value, fg)
        return { cols = { { t = label, w = 13 }, { t = value, rest = true } }, fg = fg }
      end
      local rows = {
        row("Type:", KIND_LABEL[kind] or kind),
        row("Connection:", online and "online" or "offline", online and colors.green or colors.gray),
        row("Program:", s, c),
        row("Key:", keyS, keyC),
        { text = "" },
      }
      if entry.copiedBy then
        rows[#rows + 1] = { text = "Someone has a copy of this key. A new key over the air",
          fg = colors.red }
        rows[#rows + 1] = { text = isPocket and "would reach them too: Revoke, then pair it again."
          or "would reach them too: use New disk.", fg = colors.red }
      else
        rows[#rows + 1] = { text = "New key: rotates the key over the air.", fg = colors.lightGray }
      end
      rows[#rows + 1] = { text = isPocket and "Revoke: the pocket stops working at once."
        or "New disk: pairs it again with a floppy disk.", fg = colors.lightGray }
      if not isPocket then
        rows[#rows + 1] = { text = "Allow stop: Ctrl+T works on it for 2 minutes.",
          fg = colors.lightGray }
      end

      -- Pockets: permissions, switched on the fly (the pocket gets them with
      -- its next snapshot, sent right away)
      if isPocket then
        rows[#rows + 1] = { text = "" }
        rows[#rows + 1] = { text = entry.perms and "PERMISSIONS (click to switch)"
          or "PERMISSIONS: full access (paired before permissions)", fg = colors.yellow }
        for _, p in ipairs(menu.PERMS) do
          local on = entry.perms == nil or entry.perms[p] == true
          rows[#rows + 1] = {
            cols = { { t = (on and "[x] " or "[ ] ") .. menu.PERM_LABEL[p], w = 18 },
                     { t = menu.PERM_HELP[p], rest = true } },
            fg = on and colors.white or colors.gray,
            onClick = function()
              -- First change on an old pocket: start from "everything"
              if not entry.perms then
                entry.perms = {}
                for _, q in ipairs(menu.PERMS) do entry.perms[q] = true end
              end
              entry.perms[p] = not on or nil
              save()
              if remoteOnline(name) then sendSnapshot(name) end
              local list = {}
              for _, q in ipairs(menu.PERMS) do
                if entry.perms[q] then list[#list + 1] = menu.PERM_LABEL[q] end
              end
              secEvent("warn", "Permissions of pocket '" .. name .. "': "
                .. (#list > 0 and table.concat(list, ", ") or "none"))
              ui.status = menu.PERM_LABEL[p] .. (on and " removed" or " allowed")
            end,
          }
        end
      end

      local toolbar = { { "< Back", ui.popScreen } }
      if entry.key and not entry.copiedBy then
        toolbar[#toolbar + 1] = { "New key", function()
          rotateKey(entry, name, dir)
          ui.status = "New key for '" .. name .. "' sent"
        end, colors.orange }
      end
      if not isPocket and entry.key then
        toolbar[#toolbar + 1] = { "Allow stop", function()
          if not online then ui.status = "'" .. name .. "' is offline"; return end
          sendSigned(entry, name, "c2d", { type = "allow_stop", seconds = 120 })
          secEvent("info", "Stopping allowed on '" .. name .. "' for 2 minutes")
          ui.status = "Ctrl+T works on '" .. name .. "' for 2 minutes"
        end }
      end
      if isPocket then
        toolbar[#toolbar + 1] = { "Revoke", function()
          if ui.confirm("Revoke pocket '" .. name .. "'") then
            db.remotes[name] = nil
            forgetDevice(name)
            save()
            secEvent("warn", "Pocket '" .. name .. "' revoked")
            ui.status = "Revoked: its messages are now rejected"
          end
        end, colors.red }
      else
        toolbar[#toolbar + 1] = { "New disk", function()
          if ui.confirm("New pairing disk for '" .. name .. "' (old key stops working)") then
            ui.status = pairDisplay(name, kind)
          end
        end }
      end
      return { title = name, toolbar = toolbar, rows = rows, help = "Device details" }
    end }
  end

  local devicesScreen = function()
    return { build = function()
      local rows = {}
      if not okUpd then
        rows[1] = { text = "mcupdate.lua missing - run the installer", fg = colors.red }
      end
      -- Table: name, type, connection, program/key status
      local function cols(a, b, c2, d)
        return { { t = a, w = 17 }, { t = b, w = 13 }, { t = c2, w = 9 }, { t = d, rest = true } }
      end
      rows[#rows + 1] = { cols = cols("NAME", "TYPE", "LINK", "STATUS"), fg = colors.lightGray }
      local function add(name, kind, entry, online, isPocket)
        local s, c = updateStatus(name, kind)
        if entry.rekey then s, c = "new key pending", colors.yellow end
        rows[#rows + 1] = {
          cols = cols(name, KIND_LABEL[kind] or kind, online and "online" or "offline", s),
          fg = (online or entry.rekey) and c or colors.gray,
          onClick = function() ui.pushScreen(deviceScreen(name, isPocket)) end,
        }
      end
      for _, name in ipairs(menu.sortedKeys(db.displays)) do
        local d = db.displays[name]
        add(name, d.kind or "display", d, isOnline(name), false)
      end
      for _, name in ipairs(menu.sortedKeys(db.remotes)) do
        add(name, "pocket", db.remotes[name], remoteOnline(name), true)
      end
      if next(db.displays) == nil and next(db.remotes) == nil then rows = {} end
      if #rows == 0 then
        rows[1] = { text = "Nothing paired yet. Use '+ Pair device'.", fg = colors.lightGray }
      end
      return {
        title = "Devices & pairing",
        toolbar = {
          { "< Back", ui.popScreen },
          { "+ Pair device", function() ui.pushScreen(pairScreen()) end, colors.green },
          { "Check updates", function()
            sendHelloRequests()
            ui.status = "Asked all menu boards and terminals"
          end },
          { "Check pocket", function() ui.status = checkPocket() end },
          { "New keys (all)", function()
            if not ui.confirm("Give every device a new key") then return end
            local n = 0
            for name, d in pairs(db.displays) do
              if rotateKey(d, name, "c2d") then n = n + 1 end
            end
            for name, r in pairs(db.remotes) do
              if rotateKey(r, name, "c2p") then n = n + 1 end
            end
            ui.status = n .. " new keys sent - offline devices get theirs when back"
          end, colors.orange },
        },
        rows = rows,
        help = "Click a device for its key and pairing options",
      }
    end }
  end

  -- Security log: newest first; opening it marks the warnings as seen
  local LEVEL_COLOR = { info = colors.lightGray, warn = colors.orange, alert = colors.red }
  local securityScreen = function()
    return { build = function()
      secUnseen = 0
      local rows = {}
      for _, e in ipairs(secLog) do
        local text = tostring(e.text) .. ((e.count or 1) > 1 and (" (x" .. e.count .. ")") or "")
        rows[#rows + 1] = {
          cols = { { t = os.date("%d.%m %H:%M", math.floor((e.t or 0) / 1000)), w = 12 },
                   { t = text, rest = true } },
          fg = LEVEL_COLOR[e.level] or colors.white,
          onClick = function() ui.status = dev.fit(text, 200) end,
        }
      end
      if #rows == 0 then rows[1] = { text = "Nothing logged yet.", fg = colors.lightGray } end
      return {
        title = "Security log (" .. #secLog .. ")",
        toolbar = {
          { "< Back", ui.popScreen },
          { "Clear log", function()
            if ui.confirm("Clear the security log") then
              secLog, secUnseen = {}, 0
              secEvent("info", "Security log cleared")
              flushSecLog(true)
              ui.status = "Log cleared"
            end
          end, colors.red },
        },
        rows = rows,
        help = "Orange = warning. Click an entry to read it in full.",
      }
    end }
  end

  -------------------------------------------------------------------------
  -- Update from GitHub (what install.lua does, without the questions):
  -- the file list comes from the current install.lua, every file is
  -- downloaded and checked to be valid Lua first, and only then are the
  -- files replaced (the old ones kept as .bak). Then the controller
  -- restarts; the devices update themselves over the air after that.
  -------------------------------------------------------------------------
  local UPDATE_BASE = "https://raw.githubusercontent.com/ReallyMartin/McDisplay/main/"

  local function fetch(name)
    local res, err = http.get(UPDATE_BASE .. name .. "?t=" .. os.epoch("utc"))  -- no stale cache
    if not res then return nil, tostring(err) end
    local code = res.getResponseCode()
    local body = res.readAll()
    res.close()
    if code ~= 200 then return nil, "HTTP " .. code end
    if not body or #body == 0 then return nil, "empty file" end
    return body
  end

  local function updateFromGitHub()
    if not http then return "The http API is disabled on this server" end
    ui.busy("Getting the file list...")
    local installer, err = fetch("install.lua")
    if not installer then return "Download failed: install.lua (" .. err .. ")" end
    -- Only plain program names from the FILES list are taken
    local block = installer:match("local FILES = (%b{})")
    local names = {}
    for name in (block or ""):gmatch('"(mc%w+%.lua)"') do names[#names + 1] = name end
    if #names < 5 then return "Could not read the file list in install.lua" end
    names[#names + 1] = "install.lua"

    local got = {}
    for i, name in ipairs(names) do
      ui.busy("Downloading " .. name .. " (" .. i .. "/" .. #names .. ")...")
      local body = name == "install.lua" and installer or nil
      if not body then
        body, err = fetch(name)
        if not body then return "Download failed: " .. name .. " (" .. err .. ") - nothing changed" end
      end
      -- A file that is not valid Lua would break the controller: stop here
      local fn, perr = load(body, "=" .. name, "t", {})
      if not fn then return name .. " is broken (" .. tostring(perr) .. ") - nothing changed" end
      got[name] = body
    end

    -- Nothing changed yet; now write .new files, then swap them in
    ui.busy("Installing...")
    local changed = 0
    for _, name in ipairs(names) do
      local path = programFile(name)
      local cur = fs.exists(path) and fs.open(path, "rb")
      local old = cur and cur.readAll()
      if cur then cur.close() end
      if old ~= got[name] then
        local f = fs.open(path .. ".new", "wb")
        if not f then return "Could not write " .. name .. " (disk full?)" end
        f.write(got[name])
        f.close()
        changed = changed + 1
      else
        got[name] = nil
      end
    end
    if changed == 0 then return "Already up to date" end
    for _, name in ipairs(names) do
      if got[name] then
        local path = programFile(name)
        if fs.exists(path .. ".bak") then fs.delete(path .. ".bak") end
        if fs.exists(path) then fs.move(path, path .. ".bak") end
        fs.move(path .. ".new", path)
      end
    end
    secEvent("warn", "Controller updated from GitHub (" .. changed .. " file(s)) - restarting")
    flushSecLog(true)
    ui.blankScreen("McDisplay Control - Updated", {
      changed .. " file(s) updated. Restarting...",
      "Devices update themselves over the air afterwards.",
    })
    sleep(2)
    os.reboot()
  end

  ui = menu.newUI(store, {
    title = "McDisplay Control",
    sec = sec,
    idleSeconds = IDLE_LOCK,
    unlock = unlock,
    statusBar = function()
      if not modemName then return "No ender modem - displays not updated" end
      if secUnseen > 0 then return secUnseen .. " new security warning(s) - see Security log" end
    end,
    homeRows = function(u)
      local n, off = 0, 0
      for name in pairs(db.displays) do
        n = n + 1
        if not isOnline(name) then off = off + 1 end
      end
      for name in pairs(db.remotes) do
        n = n + 1
        if not remoteOnline(name) then off = off + 1 end
      end
      return {
        { label = "Devices & pairing",
          info = n .. " paired" .. (off > 0 and (", " .. off .. " offline") or ""),
          onClick = function() u.pushScreen(devicesScreen()) end },
        { label = "Security log",
          info = secUnseen > 0 and (secUnseen .. " new warning(s)") or "no new warnings",
          fg = secUnseen > 0 and colors.orange or nil,
          onClick = function() u.pushScreen(securityScreen()) end },
      }
    end,
    settingsRows = function(u)
      return {
        { text = "" },
        { text = "Change admin password", fg = colors.yellow, onClick = function()
          local old = u.prompt("Current password", "", "*")
          u.busy("Checking...")
          if not sec.checkPassword(db.admin, old) then
            secEvent("warn", "Wrong current password when changing the admin password", "badpw")
            u.status = "Wrong password"
            return
          end
          local admin = askNewPassword("Change admin password", true)
          if not admin then u.status = "Not changed"; return end
          setAdmin(admin)
          secEvent("warn", "Admin password changed")
          u.status = "Password changed"
        end },
        { text = "Order sound: " .. soundLabel(orderSound()), fg = colors.yellow, onClick = function()
          -- Next preset (a custom sound goes back to the first), played at once
          local cur, nextI = orderSound(), 1
          for i, p in ipairs(SOUND_PRESETS) do
            if p[2] == cur then nextI = i % #SOUND_PRESETS + 1 end
          end
          db.global.orderSound = SOUND_PRESETS[nextI][2]
          save()
          local n = chime()
          u.status = "Order sound: " .. SOUND_PRESETS[nextI][1]
            .. (orderSound() ~= "" and n == 0 and " (no speaker attached)" or "")
        end },
        { text = "  Custom sound id...", fg = colors.lightGray, onClick = function()
          local cur = orderSound()
          local s = u.prompt("Sound id", cur ~= "" and cur or ORDER_SOUND)
          if s == "" or s == cur then u.status = "Not changed"; return end
          if not validSound(s) then u.status = "Not a sound id (like minecraft:block.bell.use)"; return end
          db.global.orderSound = s
          save()
          chime()
          u.status = "Order sound: " .. s
        end },
        { text = (function()
            local n = #speakers()
            return "  Test order sound (" .. (n == 0 and "no speaker" or (n .. " speaker" .. (n > 1 and "s" or ""))) .. ")"
          end)(), fg = colors.lightGray, onClick = function()
          if orderSound() == "" then u.status = "The order sound is off"; return end
          local n = chime()
          u.status = n == 0 and "No speaker attached (side or wired modem)"
            or ("Rang on " .. n .. " speaker" .. (n > 1 and "s" or "") .. " - each reaches ~48 blocks")
        end },
        { text = "Update from GitHub", fg = colors.yellow, onClick = function()
          if u.confirm("Download the latest version and restart") then
            local ok, res = pcall(updateFromGitHub)
            u.status = ok and res or ("Update failed: " .. tostring(res))
          end
        end },
        { text = "Quit to shell", fg = colors.orange, onClick = function()
          if u.confirm("Stop and open the shell") then
            secEvent("warn", "Controller stopped (Quit to shell)")
            flushSecLog(true)
            u.quit = true
          end
        end },
      }
    end,
  })

  local function uiLoop()
    if not db.admin then
      -- First run (or a database from before passwords existed)
      setAdmin(askNewPassword("Welcome - set an admin password"))
    else
      ui.locked = true
    end
    ui.run()
  end

  -- A paired pocket put into the drive is checked and repaired right away
  -- (a new one, without a key, is left alone for pairing)
  local function diskLoop()
    while true do
      local _, side = os.pullEvent("disk")
      local mount = disk.getMountPath(side)
      if mount and fs.exists(fs.combine(mount, POCKET_KEY)) then
        local ok, name, status = pcall(repairPocket, mount)
        ui.status = ok and status or ("Pocket check failed: " .. tostring(name))
        os.queueEvent("mc_redraw")
      end
    end
  end

  openModem()
  if modemName then sendHelloRequests() end
  secEvent("info", "Controller started")
  parallel.waitForAny(netLoop, uiLoop, diskLoop)
  flushSecLog(true)
  return "quit"
end

local ok, res = pcall(main)
clearScreen()
if not ok then
  -- Never fall through to an unlocked shell on a crash
  restartAfter("mccontrol crashed: " .. tostring(res))
end
os.pullEvent = oldPullEvent
print("Controller stopped. Run 'mccontrol' to start it again.")
