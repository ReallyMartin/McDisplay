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
-- messages signed with this board's own key are accepted. Ctrl+T only works
-- after "Allow stop" on the controller, and booting from a disk is disabled.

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
-- Only startup.lua may start anything (see mcdevice.guardBoot)
if dev.guardBoot then dev.guardBoot() end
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
  BOARD = { title = tostring(b.title or ""), note = b.note and tostring(b.note) or nil,
    closed = b.closed == true, orders = list }
  lastNews = os.epoch("utc")
  local ready = {}
  for _, o in ipairs(list) do
    if o.status == "ready" then ready[o.no] = true end
  end
  return ready
end

---------------------------------------------------------------------------
-- Canvas (same as mcdisplay.lua): a sub-pixel buffer, 2x3 sub-pixels per
-- character cell drawn with block characters, plus a text layer on top.
-- The outermost ring of sub-pixels/cells only shows the background.
---------------------------------------------------------------------------
local W, H = 0, 0            -- monitor size in characters
local PW, PH                 -- in sub-pixels
local MIN_W, MIN_H = 29, 12
local pix, overlay
local fit = dev.fit

local function toBlit(c)
  if colors.toBlit then return colors.toBlit(c) end
  local i = math.floor(math.log(c) / math.log(2) + 0.5)
  return ("0123456789abcdef"):sub(i + 1, i + 1)
end

local function newCanvas(bg)
  W, H = mon.getSize()
  PW, PH = W * 2, H * 3
  pix, overlay = {}, {}
  for y = 1, PH do
    local r = {}
    for x = 1, PW do r[x] = bg end
    pix[y] = r
  end
end

local function setPx(x, y, c)
  if x < 2 or x > PW - 1 or y < 2 or y > PH - 1 then return end -- edge buffer
  pix[y][x] = c
end

local function fillPx(x, y, w, h, c)
  for yy = y, y + h - 1 do
    for xx = x, x + w - 1 do setPx(xx, yy, c) end
  end
end

local function cellX(col) return col * 2 - 1 end
local function cellY(row) return row * 3 - 2 end

-- Normal (small) text on top of the canvas
local function text(col, row, str, fg, bg)
  if row < 2 or row > H - 1 then return end
  overlay[row] = overlay[row] or {}
  for i = 1, #str do
    local c = col + i - 1
    if c >= 2 and c <= W - 1 then
      overlay[row][c] = { str:sub(i, i), fg, bg or pix[cellY(row)][cellX(c)] }
    end
  end
end

local function centerText(row, str, fg, bg)
  str = fit(str, W - 6)
  text(math.floor((W - #str) / 2) + 1, row, str, fg, bg)
end

local BITS = { 1, 2, 4, 8, 16 }

local function flush()
  for row = 1, H do
    local chars, fgs, bgs = {}, {}, {}
    local ov = overlay[row] or {}
    for col = 1, W do
      local o = ov[col]
      if o then
        chars[col], fgs[col], bgs[col] = o[1], toBlit(o[2]), toBlit(o[3])
      else
        local x0, y0 = cellX(col), cellY(row)
        local p = {
          pix[y0][x0],     pix[y0][x0 + 1],
          pix[y0 + 1][x0], pix[y0 + 1][x0 + 1],
          pix[y0 + 2][x0], pix[y0 + 2][x0 + 1],
        }
        -- Block characters always draw the bottom-right sub-pixel in the
        -- background color, so that pixel decides the cell background
        local bg, fg, code = p[6], p[6], 128
        for i = 1, 5 do
          if p[i] ~= bg then
            fg = p[i]
            code = code + BITS[i]
          end
        end
        chars[col], fgs[col], bgs[col] = string.char(code), toBlit(fg), toBlit(bg)
      end
    end
    mon.setCursorPos(1, row)
    mon.blit(table.concat(chars), table.concat(fgs), table.concat(bgs))
  end
end

---------------------------------------------------------------------------
-- Logo (golden arches), same shape as on the menu board
---------------------------------------------------------------------------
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

-- Top-left corner at sub-pixel (x, y), h tall; returns the width
local function drawLogo(x, y, h, c)
  local w = math.floor(h * LOGO_ASPECT + 0.5)
  local cx, bottom = (x - 1) + w / 2, (y - 1) + h
  for py = y, y + h - 1 do
    for px = x, x + w - 1 do
      local lx = ((px - 0.5) - cx) / w * ARCH_SPAN
      local ly = (bottom - (py - 0.5)) / h
      if inArch(lx, ly, -0.5) or inArch(lx, ly, 0.5) then setPx(px, py, c) end
    end
  end
  return w
end

---------------------------------------------------------------------------
-- Pixel font: the menu board's 3x5 item font (only what the board needs)
---------------------------------------------------------------------------
local FONT_SRC = { -- rows separated by spaces, "1" = pixel
  A="010 101 111 101 101", C="011 100 100 100 011", D="110 101 101 101 110",
  E="111 100 110 100 111", G="011 100 101 101 011", I="111 010 010 010 111",
  N="1001 1101 1011 1001 1001", P="110 101 110 100 100", R="110 101 110 101 101",
  V="101 101 101 101 010", Y="101 101 010 010 010",
  ["0"]="111 101 101 101 111", ["1"]="010 110 010 010 111", ["2"]="110 001 010 100 111",
  ["3"]="110 001 010 001 110", ["4"]="101 101 111 001 001", ["5"]="111 100 110 001 110",
  ["6"]="011 100 111 101 111", ["7"]="111 001 010 010 010", ["8"]="111 101 111 101 111",
  ["9"]="111 101 111 001 110", ["+"]="000 010 111 010 000", ["-"]="000 000 111 000 000",
}
local FONT = {}
for ch, src in pairs(FONT_SRC) do
  local rows = {}
  for r in src:gmatch("%S+") do rows[#rows + 1] = r end
  FONT[ch] = { rows = rows, w = #rows[1] }
end
local FONT_H, FONT_SPACE = 5, 2

local function textWidth(str, k)
  local w = 0
  for i = 1, #str do
    local g = FONT[str:sub(i, i)]
    w = w + ((g and g.w or FONT_SPACE) + 1) * k
  end
  return math.max(0, w - k)
end

-- Draw at sub-pixel (x, y) with each font pixel k x k sub-pixels
local function drawText(str, x, y, c, k)
  local cx = x
  for i = 1, #str do
    local g = FONT[str:sub(i, i)]
    if g then
      for r = 1, #g.rows do
        local row = g.rows[r]
        for j = 1, g.w do
          if row:sub(j, j) == "1" then fillPx(cx + (j - 1) * k, y + (r - 1) * k, k, k, c) end
        end
      end
      cx = cx + (g.w + 1) * k
    else
      cx = cx + (FONT_SPACE + 1) * k
    end
  end
end

---------------------------------------------------------------------------
-- Board
---------------------------------------------------------------------------
-- Header like the menu board's (same height, red band, gold rule), with
-- only the logo, centered. Returns the first free row below it.
local function drawHeader()
  local rows = math.max(6, math.min(12, math.floor(H * 0.18)))
  local hp = rows * 3
  fillPx(2, 2, PW - 2, hp, C_BRAND)
  fillPx(2, hp + 1, PW - 2, 1, C_GOLD)
  local h = hp - 4
  local w = math.floor(h * LOGO_ASPECT + 0.5)
  drawLogo(math.floor((PW - w) / 2) + 1, 4, h, C_GOLD)
  return rows + 2
end

-- Footer like the menu board's: red band, gold text centered. Long notes
-- fall back to shorter ones instead of being cut off.
local function drawFooter(notes, fg)
  local row = H - 1
  fillPx(2, cellY(row) - 2, PW - 2, 7, C_BRAND)
  local msg = notes[#notes]
  for _, n in ipairs(notes) do
    if #n <= W - 6 then msg = n; break end
  end
  centerText(row, msg, fg)
end

-- Order numbers: pixel font at scale 2 or 1, the same scale in every
-- column. A column too full even at 1 switches to normal text; when that is
-- full too, the last spot shows "+N" (how many more). Slots are sized for
-- 3 digits, so numbers never move around as they change.
local MAX_SCALE = 2
local TEXT_MODE = 0

-- Numbers per row and rows of numbers that fit in `w` cells x `rows` rows
local function capacity(w, rows, k)
  if k == TEXT_MODE then return math.floor((w + 1) / 4), rows end
  local numW, gapX, gapY = textWidth("000", k), 2 * k + 2, 3 * k
  return math.floor((w * 2 + gapX) / (numW + gapX)),
         math.floor((rows * 3 + gapY) / (FONT_H * k + gapY))
end

local function fits(list, w, rows, k)
  local perRow, nRows = capacity(w, rows, k)
  return #list <= perRow * nRows
end

-- One column: a title bar, then the numbers at scale k (or TEXT_MODE)
local function drawColumn(col, w, top, bottom, title, barColor, list, fg, k)
  local x, xw = cellX(col), w * 2
  -- Title bar: 3 rows, title in the pixel font when it fits
  fillPx(x, cellY(top), xw, 9, barColor)
  if textWidth(title, 1) <= xw - 4 then
    drawText(title, x + math.floor((xw - textWidth(title, 1)) / 2), cellY(top) + 2, C_TEXT, 1)
  else
    text(col + math.floor((w - math.min(#title, w)) / 2), top + 1, fit(title, w), C_TEXT, barColor)
  end

  local first = top + 4
  local rows = bottom - first + 1
  if #list == 0 or rows < 1 then return end
  local perRow, nRows = capacity(w, rows, k)
  if perRow < 1 or nRows < 1 then return end
  local cap = perRow * nRows
  for i, o in ipairs(list) do
    if i > cap then break end
    local r, c = math.floor((i - 1) / perRow), (i - 1) % perRow
    local s, color = tostring(o.no), fg
    if i == cap and #list > cap then s, color = "+" .. (#list - cap + 1), C_MUTED end
    if k == TEXT_MODE then
      local slot = math.floor(w / perRow)
      text(col + c * slot + math.floor((slot - #s) / 2), first + r, s, color, C_BOARD)
    else
      local slot = math.floor(xw / perRow)
      drawText(s, x + c * slot + math.floor((slot - textWidth(s, k)) / 2),
        cellY(first) + r * (FONT_H * k + 3 * k), color, k)
    end
  end
end

local function draw()
  if not mon then return end
  newCanvas(C_BOARD)
  if W < MIN_W or H < MIN_H then
    centerText(math.floor(H / 2), "Monitor too small", C_TEXT)
    flush()
    return
  end

  -- Closed: only the logo, centered, as large as fits (about 60% high)
  if BOARD and BOARD.closed then
    local h = math.floor(PH * 0.6)
    h = math.min(h, math.floor((PW - 8) / LOGO_ASPECT))
    local w = math.floor(h * LOGO_ASPECT + 0.5)
    drawLogo(math.floor((PW - w) / 2) + 1, math.floor((PH - h) / 2) + 1, h, C_GOLD)
    flush()
    return
  end

  local top = drawHeader()

  if not BOARD then
    local mid = math.floor((top + H - 2) / 2)
    centerText(mid - 1, message, C_GOLD)
    centerText(mid + 1, subMessage, C_MUTED)
    drawFooter({ "" }, C_GOLD)
    flush()
    return
  end

  local stale = os.epoch("utc") - lastNews > STALE * 1000
  if stale then
    drawFooter({ "No connection to the counter - numbers may be out of date",
      "No connection to the counter", "Offline" }, C_TEXT)
  else
    drawFooter(BOARD.note and { BOARD.note } or {
      "Your order is ready when your number is shown under READY",
      "Your order is ready when its number is under READY",
      "Collect your order when it is READY",
      "Watch for your number",
    }, C_GOLD)
  end

  local received, preparing, ready = {}, {}, {}
  for _, o in ipairs(BOARD.orders) do
    if o.status == "ready" then ready[#ready + 1] = o
    elseif o.status == "preparing" then preparing[#preparing + 1] = o
    else received[#received + 1] = o end
  end

  -- Columns: RECEIVED and PREPARING 30% each, READY the rest
  local MARGIN, GAP = 2, 2
  local bottom = H - 4
  local usable = W - 2 * MARGIN - 2 * GAP
  local w1 = math.floor(usable * 0.3)
  local w3 = usable - 2 * w1
  local c1 = MARGIN + 1
  local c2 = c1 + w1 + GAP
  local c3 = c2 + w1 + GAP
  local cols = {
    { c1, w1, "RECEIVED", C_LINE, received, C_TEXT },
    { c2, w1, "PREPARING", C_LINE, preparing, C_TEXT },
    { c3, w3, "READY", C_GO, ready, C_GOLD },
  }
  -- One scale for all columns: the largest at which every column fits
  local rows = bottom - (top + 4) + 1
  local k = 1
  for s = MAX_SCALE, 1, -1 do
    local all = true
    for _, c in ipairs(cols) do
      if not fits(c[5], c[2], rows, s) then all = false; break end
    end
    if all then k = s; break end
  end
  for _, c in ipairs(cols) do
    -- Too many for the pixel font even at 1: normal text for this column
    local ck = fits(c[5], c[2], rows, k) and k or TEXT_MODE
    drawColumn(c[1], c[2], top, bottom, c[3], c[4], c[5], c[6], ck)
  end
  flush()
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
    boot = dev.bootHash(sec), fixed = dev.takeBootFixed(),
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
  print("Ctrl+T: first Allow stop on the controller (Devices).")
end

local function allowStop() return dev.allowStop(PAIR ~= nil) end

local function waitForMonitor()
  return dev.waitUntil(findMonitor, function(problem)
    if not PAIR then fail(problem) end
    printStatus()
    printError(problem)
    print("Waiting for it to be attached...")
  end, PAIR ~= nil, link)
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
        local ready = setBoard(msg.board)
        if ready and BOARD.closed then
          readyBefore = nil       -- reopening must not chime for old orders
          redraw = true
        elseif ready then
          if readyBefore then
            for no in pairs(ready) do
              if not readyBefore[no] then chime(); break end
            end
          end
          readyBefore = ready
          redraw = true
        end
      elseif msg.type == "rekey" then
        -- New key from the controller (key rotation)
        if dev.acceptRekey(sec, link, PAIR, KEY_FILE, msg) then printStatus() end
      elseif dev.handleControl(sec, msg) then
        -- Allowed stop, or the startup file put back
        printStatus()
        if dev.note then print(dev.note) end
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
-- A stop the controller allowed: mcboot.lua lets the shell open
if ok then _G.mcStopAllowed = true end
if not ok then fail("mcstatus crashed: " .. tostring(err)) end
os.pullEvent = oldPullEvent
printStatus()
print("Order status board stopped.")
