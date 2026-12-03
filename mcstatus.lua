-- mcstatus.lua
-- Order status board for an advanced computer with an ADVANCED (color)
-- monitor attached on any side. Recommended monitor: 3 wide x 2 high.
--
-- Shows the open orders of the control computer (`mccontrol.lua`) in three
-- columns: RECEIVED (just placed), PREPARING and READY (big numbers). The
-- status of an order is changed on the controller or a pocket remote
-- (Orders screen); the board only shows it.
--
-- Security (needs `mcsecure.lua` and `mcdevice.lua`): paired with the
-- controller by a floppy disk ("Devices & pairing" on the controller). Only
-- messages signed with this board's own key are accepted. Ctrl+T asks for
-- the admin password, and booting from a disk is disabled.

---------------------------------------------------------------------------
-- CONFIG
---------------------------------------------------------------------------
local PROTOCOL  = "mcdisplay"
local HEARTBEAT = 30     -- seconds between "hello" messages
local STALE     = 90     -- no news from the controller for this long = warning

local CONFIG = {
  side  = nil,           -- monitor side; nil = first advanced monitor found
  chime = true,          -- speaker (if attached) plays when an order is ready

  palette = {
    [colors.red]       = 0xDA291C, -- brand red (header)
    [colors.yellow]    = 0xFFC72C, -- golden yellow (logo, ready numbers)
    [colors.black]     = 0x1C1C1C, -- background
    [colors.gray]      = 0x4A4A4A, -- column titles, dividers
    [colors.lightGray] = 0xA8A8A8, -- muted text
    [colors.white]     = 0xF7F7F7, -- text
    [colors.green]     = 0x2E9E44, -- READY title
  },
}

local C_BRAND = colors.red
local C_GOLD  = colors.yellow
local C_BOARD = colors.black
local C_LINE  = colors.gray
local C_MUTED = colors.lightGray
local C_TEXT  = colors.white
local C_GO    = colors.green

---------------------------------------------------------------------------
-- Protection first (same as mcdisplay.lua)
---------------------------------------------------------------------------
local oldPullEvent = os.pullEvent
os.pullEvent = os.pullEventRaw
if settings.get("shell.allow_disk_startup") ~= false then
  settings.set("shell.allow_disk_startup", false)
  settings.save()
end

local KEY_FILE = "mcdisplay.key"   -- same key file format as displays
local DIR = fs.getDir(shell.getRunningProgram())

-- Unpaired boards hold no secrets and may stop with an error
local function fail(msg)
  if fs.exists(KEY_FILE) then
    term.clear()
    term.setCursorPos(1, 1)
    printError(msg)
    print("Restarting in 15 seconds...")
    sleep(15)
    os.reboot()
  end
  os.pullEvent = oldPullEvent
  error(msg, 0)
end

local okDev, dev = pcall(dofile, fs.combine(DIR, "mcdevice.lua"))
if not okDev then fail("mcdevice.lua missing or broken: " .. tostring(dev)) end
local okSec, sec = pcall(dofile, fs.combine(DIR, "mcsecure.lua"))
if not okSec then fail("Security module missing or broken: " .. tostring(sec)) end

-- Automatic updates. Without mcupdate.lua the board still works, but a
-- pending (unconfirmed) update must not survive that: restart so mcboot
-- rolls it back.
local okUpd, upd = pcall(dofile, fs.combine(DIR, "mcupdate.lua"))
if not okUpd then
  if fs.exists("mcupdate.pending") then fail("mcupdate.lua broken: " .. tostring(upd)) end
  upd = nil
end

---------------------------------------------------------------------------
-- Monitor and modem
---------------------------------------------------------------------------
local SIDE
local mon
local modemName

local function findMonitor()
  local m
  if CONFIG.side then
    if peripheral.getType(CONFIG.side) == "monitor" then m = peripheral.wrap(CONFIG.side) end
    if not m then return "No monitor on side '" .. CONFIG.side .. "'" end
  else
    m = peripheral.find("monitor", function(_, p) return p.isColor() end)
    if not m then return "No advanced (color) monitor attached" end
  end
  if not m.isColor() then return "The monitor is not an advanced (color) monitor" end
  mon, SIDE = m, peripheral.getName(m)
end

---------------------------------------------------------------------------
-- Pairing (key file written by the controller, see mcdevice.lua)
---------------------------------------------------------------------------
local PAIR
local NAME, CONTROLLER
local link

local function applyPairing(d)
  PAIR, NAME, CONTROLLER = d, d.name, d.controllerId
  link = dev.channel({
    sec = sec, key = sec.fromHex(d.key), name = NAME, peer = CONTROLLER,
    outDir = "d2c", inDir = "c2d", protocol = PROTOCOL,
  })
end

local function loadPairing()
  local d = dev.loadPairing(sec, KEY_FILE) or dev.importPairingDisk(sec, KEY_FILE)
  if d then applyPairing(d) end
  return d ~= nil
end

---------------------------------------------------------------------------
-- What the board shows
---------------------------------------------------------------------------
-- { title, note, orders = { {no, status}, ... } } from the controller
local BOARD = nil
local lastNews = 0          -- when the controller last sent the board
local message = "Not paired"
local subMessage = "Insert a pairing disk from the controller"

local function validNo(no)
  return type(no) == "number" and no == math.floor(no) and no >= 1 and no <= 999
end

-- Keep only what the board can draw; returns the set of ready numbers
local function setBoard(b)
  if type(b) ~= "table" then return nil end
  local list = {}
  for _, o in ipairs(type(b.orders) == "table" and b.orders or {}) do
    if type(o) == "table" and validNo(o.no) then
      local s = o.status
      if s ~= "preparing" and s ~= "ready" then s = "open" end
      list[#list + 1] = { no = o.no, status = s }
    end
  end
  BOARD = { title = tostring(b.title or ""), note = b.note and tostring(b.note) or nil, orders = list }
  lastNews = os.epoch("utc")
  local ready = {}
  for _, o in ipairs(list) do
    if o.status == "ready" then ready[o.no] = true end
  end
  return ready
end

---------------------------------------------------------------------------
-- Drawing
---------------------------------------------------------------------------
local W, H = 0, 0
local MIN_W, MIN_H = 29, 12
local fit = dev.fit

local function fill(x, y, w, h, bg)
  if w <= 0 or h <= 0 then return end
  mon.setBackgroundColor(bg)
  local s = string.rep(" ", w)
  for yy = y, y + h - 1 do
    mon.setCursorPos(x, yy)
    mon.write(s)
  end
end

local function text(x, y, s, fg, bg)
  mon.setCursorPos(x, y)
  mon.setTextColor(fg)
  mon.setBackgroundColor(bg)
  mon.write(s)
end

-- Centered in the columns x .. x+w-1
local function centerIn(x, w, y, s, fg, bg)
  s = fit(s, w - 2)
  text(x + math.floor((w - #s) / 2), y, s, fg, bg)
end

local function blitColor(c) return string.format("%x", math.floor(math.log(c) / math.log(2) + 0.5)) end
local BITS = { 1, 2, 4, 8, 16 }

-- Draw a grid of sub-pixels (on(px, py), 0-based, 2x3 per character) as
-- block characters, `cells` wide and `rows` tall, top-left at (col, row)
local function blitPixels(col, row, cells, rows, on, fg, bg)
  local fgB, bgB = blitColor(fg), blitColor(bg)
  for r = 0, rows - 1 do
    local chars, fgs, bgs = {}, {}, {}
    for c = 0, cells - 1 do
      local p = {}
      for i = 0, 5 do p[i + 1] = on(c * 2 + i % 2, r * 3 + math.floor(i / 2)) end
      -- Block characters always draw the bottom-right sub-pixel in the
      -- background color, so that pixel decides which color is the background
      local inv, code = p[6], 128
      for i = 1, 5 do
        if p[i] ~= inv then code = code + BITS[i] end
      end
      chars[#chars + 1] = string.char(code)
      fgs[#fgs + 1] = inv and bgB or fgB
      bgs[#bgs + 1] = inv and fgB or bgB
    end
    mon.setCursorPos(col, row + r)
    mon.blit(table.concat(chars), table.concat(fgs), table.concat(bgs))
  end
end

-- Logo: the same two parabolic arches as on the menu board (mcdisplay.lua)
local ARCH_OUTER  = 0.60
local ARCH_INNER  = 0.34
local ARCH_HOLE   = 0.72
local ARCH_SPAN   = 2 * (0.5 + ARCH_OUTER)
local LOGO_ASPECT = 1.15

local function inArch(x, y, c)
  if y < 0 or y > 1 then return false end
  local dx = math.abs(x - c)
  if dx > ARCH_OUTER * math.sqrt(1 - y) then return false end
  if y >= ARCH_HOLE then return true end
  return dx >= ARCH_INNER * math.sqrt(1 - y / ARCH_HOLE)
end

local function drawLogo(col, row, rows, fg, bg)
  local h = rows * 3
  local w = math.floor(h * LOGO_ASPECT + 0.5)
  blitPixels(col, row, math.ceil(w / 2), rows, function(px, py)
    if px >= w then return false end
    local lx = ((px + 0.5) - w / 2) / w * ARCH_SPAN
    local ly = (h - (py + 0.5)) / h
    return inArch(lx, ly, -0.5) or inArch(lx, ly, 0.5)
  end, fg, bg)
  return math.ceil(w / 2)
end

-- Big digits: 3x5 font, 2x2 sub-pixels per font pixel, 1 font pixel apart.
-- A number of n digits is 4n-1 characters wide and 4 rows tall.
local FONT = {
  ["0"] = { "###", "# #", "# #", "# #", "###" }, ["1"] = { " # ", "## ", " # ", " # ", "###" },
  ["2"] = { "###", "  #", "###", "#  ", "###" }, ["3"] = { "###", "  #", "###", "  #", "###" },
  ["4"] = { "# #", "# #", "###", "  #", "  #" }, ["5"] = { "###", "#  ", "###", "  #", "###" },
  ["6"] = { "###", "#  ", "###", "# #", "###" }, ["7"] = { "###", "  #", "  #", "  #", "  #" },
  ["8"] = { "###", "# #", "###", "# #", "###" }, ["9"] = { "###", "# #", "###", "  #", "###" },
}
local BIG_ROWS = 4

local function bigWidth(no) return 4 * #tostring(no) - 1 end

local function bigNumber(col, row, no, fg, bg)
  local s = tostring(no)
  blitPixels(col, row, bigWidth(no), BIG_ROWS, function(px, py)
    py = py - 1                       -- one sub-pixel of space on top
    if py < 0 or py >= 10 then return false end
    local digit = math.floor(px / 8) + 1
    local fx = math.floor((px % 8) / 2) + 1
    if fx > 3 or digit > #s then return false end
    local g = FONT[s:sub(digit, digit)]
    return g[math.floor(py / 2) + 1]:sub(fx, fx) == "#"
  end, fg, bg)
end

-- One column: a title bar, then the numbers. Big numbers when they all fit,
-- otherwise a grid of normal-size numbers (and "+N" when even that is full).
local function drawColumn(x, w, top, bottom, title, titleBg, list, fg)
  fill(x, top, w, 1, titleBg)
  centerIn(x, w, top, title, C_TEXT, titleBg)
  local y0 = top + 2
  local avail = bottom - y0 + 1
  if avail < 1 then return end
  if #list == 0 then
    centerIn(x, w, y0, "-", C_MUTED, C_BOARD)
    return
  end

  -- Big: slots 11 wide (3 digits) plus a gap, BIG_ROWS + 1 tall
  local perRow = math.max(1, math.floor((w - 1) / 13))
  local bigRows = math.floor((avail + 1) / (BIG_ROWS + 1))
  if w >= 13 and #list <= perRow * bigRows then
    local slotW = math.floor(w / perRow)
    for i, o in ipairs(list) do
      local r, c = math.floor((i - 1) / perRow), (i - 1) % perRow
      local bw = bigWidth(o.no)
      bigNumber(x + c * slotW + math.floor((slotW - bw) / 2), y0 + r * (BIG_ROWS + 1), o.no, fg, C_BOARD)
    end
    return
  end

  -- Small: "123" in cells 5 wide, one row apart
  local cellW = 5
  perRow = math.max(1, math.floor((w - 1) / cellW))
  local cap = perRow * avail
  local x0 = x + math.floor((w - perRow * cellW) / 2) + 1
  for i, o in ipairs(list) do
    local r, c = math.floor((i - 1) / perRow), (i - 1) % perRow
    if i == cap and #list > cap then
      text(x0 + c * cellW, y0 + r, "+" .. (#list - cap + 1), C_MUTED, C_BOARD)
      break
    end
    text(x0 + c * cellW, y0 + r, tostring(o.no), fg, C_BOARD)
  end
end

local function draw()
  if not mon then return end
  mon.setBackgroundColor(C_BOARD)
  mon.clear()
  if W < MIN_W or H < MIN_H then
    centerIn(1, W, math.floor(H / 2), "Monitor too small", C_TEXT, C_BOARD)
    return
  end

  -- Header: logo + title
  fill(1, 1, W, 3, C_BRAND)
  drawLogo(2, 1, 3, C_GOLD, C_BRAND)
  local title = BOARD and BOARD.title ~= "" and BOARD.title or "Orders"
  centerIn(8, W - 14, 2, title, C_TEXT, C_BRAND)

  if not BOARD then
    local mid = math.floor((H + 3) / 2)
    centerIn(1, W, mid - 1, message, C_GOLD, C_BOARD)
    centerIn(1, W, mid + 1, subMessage, C_MUTED, C_BOARD)
    return
  end

  -- Bottom line: a hint for customers (or a warning)
  local bottom = H
  local stale = os.epoch("utc") - lastNews > STALE * 1000
  if H >= 16 then
    local note = stale and "No connection to the counter - numbers may be out of date"
      or BOARD.note or "Your order is ready when your number is shown under READY"
    centerIn(1, W, H, note, stale and C_BRAND or C_MUTED, C_BOARD)
    bottom = H - 2
  end

  local received, preparing, ready = {}, {}, {}
  for _, o in ipairs(BOARD.orders) do
    if o.status == "ready" then ready[#ready + 1] = o
    elseif o.status == "preparing" then preparing[#preparing + 1] = o
    else received[#received + 1] = o end
  end

  -- Columns: RECEIVED and PREPARING 30% each, READY the rest, 1-wide dividers
  local top = 5
  local w1 = math.floor((W - 2) * 0.3)
  local w2 = w1
  local w3 = W - 2 - w1 - w2
  drawColumn(1, w1, top, bottom, "RECEIVED", C_LINE, received, C_TEXT)
  fill(w1 + 1, top, 1, bottom - top + 1, C_LINE)
  drawColumn(w1 + 2, w2, top, bottom, "PREPARING", C_LINE, preparing, C_TEXT)
  fill(w1 + w2 + 2, top, 1, bottom - top + 1, C_LINE)
  drawColumn(w1 + w2 + 3, w3, top, bottom, "READY", C_GO, ready, C_GOLD)
end

-- Text scale: 1 on big monitors, 0.5 otherwise. Changing the scale fires
-- monitor_resize, so the scale is only set when it changes.
local function setup()
  local w, h = mon.getSize()
  local scale = mon.getTextScale()
  local w1, h1 = w * scale, h * scale
  local want = (w1 < 50 or h1 < 20) and 0.5 or 1
  if want ~= scale then mon.setTextScale(want) end
  W, H = mon.getSize()
  for slot, rgb in pairs(CONFIG.palette) do mon.setPaletteColor(slot, rgb) end
end

-- Two rising notes when an order turns ready
local chimeTimer
local function chime()
  local sp = CONFIG.chime and peripheral.find("speaker")
  if sp then
    pcall(sp.playNote, "chime", 2, 12)
    chimeTimer = os.startTimer(0.3)
  end
end

---------------------------------------------------------------------------
-- Controller connection
---------------------------------------------------------------------------
local updater

local function send(msg) return link ~= nil and link.send(msg) end

local function sendHello()
  send({
    type = "hello",
    ver = updater and updater.version, bad = updater and updater.bad,
    adminTag = PAIR and dev.adminTag(sec, PAIR.admin),
  })
end

---------------------------------------------------------------------------
-- Status on the computer itself, Ctrl+T
---------------------------------------------------------------------------
local function printStatus()
  dev.clearScreen()
  if PAIR then
    print("Order status board '" .. NAME .. "' on monitor (" .. tostring(SIDE) .. ").")
    print("Paired with controller #" .. CONTROLLER .. ".")
  else
    print("Not paired. On the controller: Devices & pairing")
    print("> + Pair device > Order status board. Then put")
    print("the disk into a disk drive attached to this")
    print("computer and restart it.")
  end
  if not modemName then printError("No ender/wireless modem attached - offline.") end
  print("Ctrl+T asks for the admin password to stop.")
end

local function allowStop() return dev.allowStop(sec, PAIR and PAIR.admin) end

local function waitForMonitor()
  return dev.waitUntil(findMonitor, function(problem)
    if not PAIR then fail(problem) end
    printStatus()
    printError(problem)
    print("Waiting for it to be attached...")
  end, sec, PAIR and PAIR.admin)
end

---------------------------------------------------------------------------
-- Main loop
---------------------------------------------------------------------------
local function run()
  loadPairing()
  modemName = dev.openModem()
  if upd then
    local ok, u = pcall(upd.client, { sec = sec, kind = "status", dir = DIR, send = send })
    if ok then updater = u end
  end
  if PAIR then message, subMessage = "Starting...", "Waiting for the controller" end
  if not waitForMonitor() then return "stopped" end
  setup()
  draw()
  printStatus()
  -- Running and drawing: this version works, keep it (see mcboot.lua)
  if updater then updater.confirm() end
  sendHello()

  local readyBefore = nil     -- ready numbers on the last board (nil = none yet)
  local heartbeat = os.startTimer(HEARTBEAT)
  local tick = os.startTimer(10)
  local function restartTimers()
    heartbeat, tick = os.startTimer(HEARTBEAT), os.startTimer(10)
    if updater then updater.resume() end
  end

  while true do
    local ev, a, b, c = os.pullEventRaw()
    local redraw = false
    if ev == "terminate" then
      if allowStop() then return "stopped" end
      printStatus()
      restartTimers()
      redraw = true
    elseif ev == "timer" and updater and updater.onTimer(a) then
      -- an update chunk did not arrive: retried or given up
    elseif ev == "timer" then
      if a == heartbeat then
        sendHello()
        heartbeat = os.startTimer(HEARTBEAT)
      elseif a == tick then
        tick = os.startTimer(10)
        redraw = true          -- the "no connection" warning
      elseif a == chimeTimer then
        chimeTimer = nil
        local sp = peripheral.find("speaker")
        if sp then pcall(sp.playNote, "chime", 2, 17) end
      end
    elseif ev == "rednet_message" and link then
      local msg = link.receive(a, b, c)
      if not msg then
        -- not for us, or not signed by the controller: ignored
      elseif updater and updater.handle(msg) then
        if updater.state == "ready" then
          mon.setBackgroundColor(C_BOARD)
          mon.clear()
          dev.clearScreen()
          print("Installing an update from the controller...")
          updater.apply()
        end
      elseif msg.type == "state" then
        local admin = msg.admin
        if type(admin) == "table" and (not PAIR.admin or PAIR.admin.hash ~= admin.hash) then
          PAIR.admin = admin
          dev.writeTable(KEY_FILE, PAIR)
        end
        local ready = setBoard(msg.board)
        if ready then
          if readyBefore then
            for no in pairs(ready) do
              if not readyBefore[no] then chime(); break end
            end
          end
          readyBefore = ready
          redraw = true
        end
      elseif msg.type == "hello_request" then
        sendHello()
      end
    elseif ev == "disk" and not PAIR then
      if loadPairing() then
        message, subMessage = "Starting...", "Waiting for the controller"
        printStatus()
        print("Paired. The disk was wiped; take it out.")
        sendHello()
        redraw = true
      end
    elseif ev == "peripheral" then
      if not modemName then
        modemName = dev.openModem()
        if modemName then
          printStatus()
          sendHello()
        end
      end
    elseif ev == "peripheral_detach" then
      if a == modemName then
        modemName = nil
        printStatus()
      end
      if a == SIDE then
        if not waitForMonitor() then return "stopped" end
        setup()
        printStatus()
        restartTimers()
        redraw = true
      end
    elseif ev == "monitor_resize" and a == SIDE then
      local w, h = mon.getSize()
      if w ~= W or h ~= H then
        setup()
        redraw = true
      end
    end
    if redraw then draw() end
  end
end

local ok, err = pcall(run)
if not ok then fail("mcstatus crashed: " .. tostring(err)) end
os.pullEvent = oldPullEvent
printStatus()
print("Order status board stopped.")
