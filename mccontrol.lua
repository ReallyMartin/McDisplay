-- mccontrol.lua
-- Control computer for mcdisplay.lua menu boards and mcpocket.lua remotes.
--
-- Holds one shared product catalog (sections -> items with prices) and the
-- board texts, and decides per display which sections/items are shown and
-- whether the display is closed. Displays and pocket remotes talk to it over
-- rednet (ender or wireless modem).
--
-- Needs an advanced computer, an ender/wireless modem, a disk drive (for
-- pairing) and `mcsecure.lua`, `mcmenu.lua` (and `mcpocket.lua` to install on
-- pockets) next to this file. Data: `mccontrol.db`, password: `mccontrol.auth`.
--
-- Security:
--   * Admin password (PBKDF2 hash only), lock screen at start, on [Lock] and
--     after IDLE_LOCK seconds without input. Waits grow after wrong guesses.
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

local PROGRAM_DIR = fs.getDir(shell.getRunningProgram())
local function programFile(name) return fs.combine(PROGRAM_DIR, name) end

local function readTable(path)
  if not fs.exists(path) then return nil end
  local f = fs.open(path, "r")
  if not f then return nil end
  local data = textutils.unserialize(f.readAll())
  f.close()
  return type(data) == "table" and data or nil
end

local function writeTable(path, data)
  local tmp = path .. ".tmp"
  local f = fs.open(tmp, "w")
  f.write(textutils.serialize(data))
  f.close()
  if fs.exists(path) then fs.delete(path) end
  fs.move(tmp, path)
end

local function clearScreen()
  term.setBackgroundColor(colors.black)
  term.setTextColor(colors.white)
  term.clear()
  term.setCursorPos(1, 1)
end

local function restartAfter(msg)
  clearScreen()
  printError(msg)
  print("Restarting in 15 seconds...")
  sleep(15)
  os.reboot()
end

-- Is there anything to protect yet? (true when unsure)
local function passwordWasSet()
  if fs.exists(AUTH_FILE) then return true end
  if not fs.exists(DB_FILE) then return false end
  local d = readTable(DB_FILE)
  return d == nil or d.admin ~= nil
end

---------------------------------------------------------------------------
-- Security module
---------------------------------------------------------------------------
local okSec, sec = pcall(dofile, programFile("mcsecure.lua"))
if not okSec then
  if passwordWasSet() then
    -- Can't check a password without it: treat as tampering, never a shell
    restartAfter("Security module missing or broken: " .. tostring(sec))
  end
  clearScreen()
  printError("mcsecure.lua missing or broken: " .. tostring(sec))
  os.pullEvent = oldPullEvent
  return
end

-- Fault screen: shows a problem; Enter/Ctrl+T opens the shell only with the
-- admin password. Returns "retry" (a peripheral changed) or "shell".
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

  local function save() writeTable(DB_FILE, db) end
  local function setAdmin(admin)
    db.admin = admin
    writeTable(AUTH_FILE, admin)
    save()
  end

  -------------------------------------------------------------------------
  -- Network state
  -------------------------------------------------------------------------
  local modemName = nil
  local lastSeen, lastSeq = {}, {}     -- displays
  local remoteSeen, remoteSeq = {}, {} -- pockets
  local rejected = 0

  local function openModem()
    local m = peripheral.find("modem", function(_, p) return p.isWireless() end)
    modemName = m and peripheral.getName(m) or nil
    if modemName then rednet.open(modemName) end
    return modemName ~= nil
  end

  local function isOnline(name)
    local t = lastSeen[name]
    return t ~= nil and os.epoch("utc") - t < ONLINE_SECONDS * 1000
  end

  local function remoteOnline(name)
    local t = remoteSeen[name]
    return t ~= nil and os.epoch("utc") - t < REMOTE_SECONDS * 1000
  end

  -- Signed message to a display or pocket
  local function sendSigned(entry, name, dir, msg)
    if modemName and entry and entry.id and entry.key then
      rednet.send(entry.id, sec.seal(sec.fromHex(entry.key), name, dir, msg), PROTOCOL)
    end
  end

  -- The state also carries the admin password hash (displays use it to
  -- protect Ctrl+T)
  local function pushTo(name)
    local d = db.displays[name]
    if d then
      sendSigned(d, name, "c2d", { type = "state", menu = menu.resolve(db, d), admin = db.admin })
    end
  end

  local function pushAll()
    for name in pairs(db.displays) do pushTo(name) end
  end

  -- What pockets see: everything except keys and the password hash
  local function snapshot()
    local copy = textutils.unserialize(textutils.serialize(db))
    copy.admin, copy.remotes = nil, nil
    local online = {}
    for name, d in pairs(copy.displays) do
      d.paired = d.key ~= nil
      d.key, d.id = nil, nil
      online[name] = isOnline(name)
    end
    return { type = "snapshot", db = copy, online = online, rejected = rejected }
  end

  local function sendSnapshot(name)
    sendSigned(db.remotes[name], name, "c2p", snapshot())
  end

  local function broadcastSnapshots()
    for name in pairs(db.remotes) do
      if remoteOnline(name) then sendSnapshot(name) end
    end
  end

  -- The one place where data changes: run an action, save, update everyone
  local function applyAction(action, args)
    local fn = menu.actions[action]
    if type(action) ~= "string" or not fn or type(args) ~= "table" then
      return false, "Unknown action"
    end
    local ok, target = fn(db, args)
    if not ok then return false, target end
    save()
    if target == "all" then pushAll() elseif target ~= "none" then pushTo(target) end
    if action == "forget" then lastSeen[args.name], lastSeq[args.name] = nil, nil end
    broadcastSnapshots()
    os.queueEvent("mc_redraw")
    return true
  end

  -------------------------------------------------------------------------
  -- Network loop: only signed messages from paired displays/pockets count
  -------------------------------------------------------------------------
  local function handleDisplay(id, env, d)
    if #env.body > 1024 then return false end   -- display messages are tiny
    local msg = sec.open(sec.fromHex(d.key), env, "d2c", lastSeq[env.name])
    if not msg then return false end
    local name = env.name
    lastSeq[name] = msg.seq
    if msg.type == "hello" then
      local wasOnline = isOnline(name)
      if d.id ~= id then d.id = id; save() end
      lastSeen[name] = os.epoch("utc")
      pushTo(name)
      if not wasOnline then broadcastSnapshots() end
    end
    return true
  end

  local function handleRemote(id, env, r)
    if #env.body > 4096 then return false end   -- actions are small
    local msg = sec.open(sec.fromHex(r.key), env, "p2c", remoteSeq[env.name])
    if not msg then return false end
    local name = env.name
    remoteSeq[name] = msg.seq
    if r.id ~= id then r.id = id; save() end
    remoteSeen[name] = os.epoch("utc")
    if msg.type == "hello" then
      sendSnapshot(name)
    elseif msg.type == "action" then
      local ok, err = applyAction(msg.action, msg.args)
      sendSigned(r, name, "c2p", { type = "result", req = msg.req, ok = ok, err = err })
      if not ok then sendSnapshot(name) end   -- success already broadcast one
    end
    return true
  end

  local function sendHelloRequests()
    for name, d in pairs(db.displays) do sendSigned(d, name, "c2d", { type = "hello_request" }) end
  end

  local function netLoop()
    while true do
      if not modemName then
        if openModem() then
          sendHelloRequests()
        else
          os.queueEvent("mc_redraw")
          repeat local ev = os.pullEvent() until ev == "peripheral"
        end
        os.queueEvent("mc_redraw")
      else
        local ev, a, env, proto = os.pullEvent()
        if ev == "rednet_message" and proto == PROTOCOL then
          local ok = false
          if type(env) == "table" and type(env.name) == "string" and type(env.body) == "string" then
            local d, r = db.displays[env.name], db.remotes[env.name]
            if d and d.key then
              ok = handleDisplay(a, env, d)
            elseif r and r.key then
              ok = handleRemote(a, env, r)
            end
          end
          if not ok then rejected = rejected + 1 end
          os.queueEvent("mc_redraw")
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

  -- Display: fresh key on a floppy, plus the display program and an
  -- installer (mcdisk.lua as the disk's startup.lua), so booting a new
  -- computer next to the disk sets it up. Returns a status message.
  local DISK_FILES = { -- file on the controller -> name on the disk
    { "mcdisplay.lua", "mcdisplay.lua" },
    { "mcsecure.lua", "mcsecure.lua" },
    { "mcdisk.lua", "startup.lua" },
  }

  local function pairDisplay(name)
    if nameTaken(name, "display") then return "A pocket already uses that name" end
    local drv = findDisk()
    if not drv then return "Put a floppy into a disk drive attached here" end
    local mount = drv.getMountPath()

    -- Check everything before writing anything, so a failure keeps the old key
    local needed = 1024   -- key file
    for _, f in ipairs(DISK_FILES) do
      local src = programFile(f[1])
      if not fs.exists(src) then return "Missing " .. f[1] .. " here - run the installer again" end
      needed = needed + fs.getSize(src)
      local dest = fs.combine(mount, f[2])
      if fs.exists(dest) then needed = needed - fs.getSize(dest) end
    end
    if fs.getFreeSpace(mount) < needed then return "Disk too full - use an empty floppy" end

    for _, f in ipairs(DISK_FILES) do
      local dest = fs.combine(mount, f[2])
      if fs.exists(dest) then fs.delete(dest) end
      fs.copy(programFile(f[1]), dest)
    end

    local key = sec.toHex(sec.randomBytes(32))
    local f = fs.open(fs.combine(mount, DISPLAY_KEY), "w")
    if not f then return "Could not write to the disk" end
    f.write(textutils.serialize({
      name = name, key = key, controllerId = os.getComputerID(), admin = db.admin,
    }))
    f.close()
    pcall(drv.setDiskLabel, "Pairing: " .. name)

    local d = db.displays[name] or menu.newDisplay(db)
    d.key, d.id = key, nil     -- the old key (if any) stops working now
    db.displays[name] = d
    lastSeq[name], lastSeen[name] = nil, nil
    save()
    broadcastSnapshots()
    return "Disk ready: put it in a drive next to '" .. name .. "' and turn it on"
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

    for _, file in ipairs({ "mcpocket.lua", "mcmenu.lua", "mcsecure.lua" }) do
      if not fs.exists(programFile(file)) then return "Missing " .. file .. " here" end
      local dest = fs.combine(mount, file)
      if fs.exists(dest) then fs.delete(dest) end
      fs.copy(programFile(file), dest)
    end
    local f = fs.open(target, "w")
    f.write('shell.run("mcpocket")\n')
    f.close()
    f = fs.open(fs.combine(mount, POCKET_KEY), "w")
    if not f then return "Could not write to the pocket" end
    f.write(textutils.serialize({ name = name, controllerId = os.getComputerID(), wrapped = wrapped }))
    f.close()

    db.remotes[name] = { key = sec.toHex(key), id = nil }
    remoteSeq[name], remoteSeen[name] = nil, nil
    save()
    return "Pocket '" .. name .. "' paired. Take it out and reboot it."
  end

  -------------------------------------------------------------------------
  -- UI
  -------------------------------------------------------------------------
  local store = {
    getDb    = function() return db end,
    run      = applyAction,
    isOnline = isOnline,
    isPaired = function(name)
      local d = db.displays[name]
      return d ~= nil and d.key ~= nil
    end,
  }

  local ui

  local function askNewPassword(title)
    local note = ""
    while true do
      ui.blankScreen(title, {
        "Choose the admin password (at least 6 characters).",
        "It protects this computer and stopping displays.",
        "", note,
      })
      local a = ui.prompt("New password", "", "*")
      if #a < 6 then
        note = "Too short."
      elseif ui.prompt("Repeat password", "", "*") ~= a then
        note = "The passwords did not match."
      else
        ui.busy("Saving password...")
        return sec.newPassword(a)
      end
    end
  end

  local failDelay = 2
  local function unlock()
    local note = ""
    while true do
      ui.blankScreen("McDisplay Control - Locked", {
        "Enter the admin password to unlock.",
        "Displays and pockets keep working while locked.",
        "",
        not modemName and "WARNING: no ender modem attached." or "",
        rejected > 0 and (rejected .. " rejected network messages since start.") or "",
        note,
      })
      local pw = ui.prompt("Password", "", "*")
      ui.busy("Checking...")
      if sec.checkPassword(db.admin, pw) then
        failDelay = 2
        return
      end
      note = "Wrong password. Wait " .. failDelay .. " s."
      ui.busy(note)
      sleep(failDelay)
      failDelay = math.min(60, failDelay * 2)
    end
  end

  local remotesScreen = function()
    return { build = function()
      local rows = {}
      for _, name in ipairs(menu.sortedKeys(db.remotes)) do
        rows[#rows + 1] = {
          cols = { { t = name, w = 20 }, { t = remoteOnline(name) and "online" or "offline", w = 9 } },
          fg = remoteOnline(name) and colors.white or colors.gray,
          buttons = { { "Revoke", function()
            if ui.confirm("Revoke pocket '" .. name .. "'") then
              db.remotes[name] = nil
              remoteSeen[name], remoteSeq[name] = nil, nil
              save()
              ui.status = "Revoked: its messages are now rejected"
            end
          end } },
        }
      end
      if #rows == 0 then
        rows[1] = { text = "No pockets yet. Use '+ Pair pocket'.", fg = colors.lightGray }
      end
      return {
        title = "Pocket remotes",
        toolbar = {
          { "< Back", ui.popScreen },
          { "+ Pair pocket", function()
            local name = ui.prompt("Pocket name", "")
            if name == "" then return end
            if #name > 32 then ui.status = "Name too long (max 32)"; return end
            if db.remotes[name] and not ui.confirm("'" .. name .. "' exists. New key") then return end
            ui.status = pairPocket(ui, name)
          end },
        },
        rows = rows,
        help = "Put the pocket into the drive to pair it",
      }
    end }
  end

  ui = menu.newUI(store, {
    title = "McDisplay Control",
    sec = sec,
    idleSeconds = IDLE_LOCK,
    unlock = unlock,
    statusBar = function()
      if not modemName then return "No ender modem - displays not updated" end
      if rejected > 0 then return rejected .. " rejected (forged/replayed) messages" end
    end,
    homeToolbar = function(u)
      return { { "+ Pair", function()
        local name = u.prompt("Display name", "")
        if name == "" then return end
        if #name > 32 then u.status = "Name too long (max 32)"; return end
        if db.displays[name] and not u.confirm("'" .. name .. "' exists. New key") then return end
        u.status = pairDisplay(name)
      end } }
    end,
    displayToolbar = function(u, name)
      return { { "Pair", function()
        if u.confirm("New key for '" .. name .. "' on the disk") then
          u.status = pairDisplay(name)
        end
      end } }
    end,
    settingsRows = function(u)
      return {
        { text = "Pocket remotes...", fg = colors.yellow,
          onClick = function() u.pushScreen(remotesScreen()) end },
        { text = "Change admin password", fg = colors.yellow, onClick = function()
          local old = u.prompt("Current password", "", "*")
          u.busy("Checking...")
          if not sec.checkPassword(db.admin, old) then
            u.status = "Wrong password"
            return
          end
          setAdmin(askNewPassword("Change admin password"))
          pushAll()               -- displays get the new hash for Ctrl+T
          u.status = "Password changed"
        end },
        { text = "Quit to shell", fg = colors.orange, onClick = function()
          if u.confirm("Stop and open the shell") then u.quit = true end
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

  openModem()
  if modemName then sendHelloRequests() end
  parallel.waitForAny(netLoop, uiLoop)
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
