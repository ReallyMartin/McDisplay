-- mckitchen.lua
-- Kitchen display for an advanced computer with an ADVANCED (touch) monitor
-- attached on any side. Recommended monitor: 3 wide x 2 high.
--
-- Shows the open orders of the control computer (`mccontrol.lua`) with all
-- their items. Staff go through the orders (tap one, or Prev/Next) and move
-- each along: received -> preparing -> ready -> collected. Step back undoes
-- a mis-tap; "collected" needs a second tap. Every change goes to the
-- controller, which updates the status boards, pockets and other kitchens.
--
-- Security (needs `mcsecure.lua` and `mcdevice.lua`): paired with the
-- controller by a floppy disk ("Devices & pairing" on the controller). Every
-- message is signed with this display's own key. Ctrl+T only works
-- after "Allow stop" on the controller, and booting from a disk is disabled.

---------------------------------------------------------------------------
-- CONFIG
---------------------------------------------------------------------------
local PROTOCOL      = "mcdisplay"
local HEARTBEAT     = 30     -- seconds between "hello" messages
local STALE         = 90     -- no news from the controller for this long = warning
local REPLY_SECONDS = 5      -- wait for the controller's answer
local CONFIRM_SECS  = 3      -- second tap on COLLECTED within this time
local LATE_MINUTES  = 5      -- orders older than this show their age in red

local CONFIG = {
  side  = nil,               -- monitor side; nil = first advanced monitor found
  chime = true,              -- speaker (if attached) plays for new orders

  palette = {
    [colors.red]       = 0xDA291C, -- brand red (header)
    [colors.yellow]    = 0xFFC72C, -- golden yellow (selection, quantities)
    [colors.black]     = 0x1C1C1C, -- background
    [colors.gray]      = 0x4A4A4A, -- bars, inactive buttons
    [colors.lightGray] = 0xA8A8A8, -- muted text
    [colors.white]     = 0xF7F7F7, -- text
    [colors.green]     = 0x2E9E44, -- ready
    [colors.orange]    = 0xF28C28, -- preparing
  },
}

local C_BRAND = colors.red
local C_GOLD  = colors.yellow
local C_BOARD = colors.black
local C_LINE  = colors.gray
local C_MUTED = colors.lightGray
local C_TEXT  = colors.white
local C_GO    = colors.green
local C_PREP  = colors.orange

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

-- Unpaired kitchens hold no secrets and may stop with an error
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

-- Automatic updates. Without mcupdate.lua the kitchen still works, but a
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
-- Orders (from the controller)
---------------------------------------------------------------------------
local ORDERS = nil          -- { {no, status, terminal, time, items = {{name, qty}}} }
local CLOSED = false        -- closed on the controller: no orders, no buttons
local lastNews = 0
local message = "Not paired"
local subMessage = "Insert a pairing disk from the controller"

local STATUS_LABEL = { open = "NEW", preparing = "PREPARING", ready = "READY" }
local STATUS_COLOR = { open = C_TEXT, preparing = C_PREP, ready = C_GO }
local NEXT_STEP    = { open = "preparing", preparing = "ready", ready = "done" }
local PREV_STEP    = { preparing = "open", ready = "preparing" }

local function validNo(no)
  return type(no) == "number" and no == math.floor(no) and no >= 1 and no <= 999
end

-- Keep only what the kitchen can draw; returns the set of order numbers
local function setOrders(k)
  if type(k) ~= "table" or type(k.orders) ~= "table" then return nil end
  local list, nos = {}, {}
  for _, o in ipairs(k.orders) do
    if type(o) == "table" and validNo(o.no) then
      local items = {}
      for _, it in ipairs(type(o.items) == "table" and o.items or {}) do
        if type(it) == "table" then
          items[#items + 1] = { name = tostring(it.name or "?"), qty = tonumber(it.qty) or 1 }
        end
      end
      list[#list + 1] = {
        no = o.no,
        status = STATUS_LABEL[o.status] and o.status or "open",
        terminal = tostring(o.terminal or "?"),
        time = tonumber(o.time) or 0,
        items = items,
      }
      nos[o.no] = true
    end
  end
  ORDERS, lastNews = list, os.epoch("utc")
  CLOSED = k.closed == true
  return nos
end

---------------------------------------------------------------------------
-- UI state
---------------------------------------------------------------------------
local selNo                -- selected order number (kept across updates)
local listScroll, itemScroll = 0, 0
local pending              -- { req, no, status } while an action is on its way
local replyTimer
local confirmNo, confirmUntil   -- COLLECTED tapped once
local notice, noticeUntil

local function setNotice(s)
  notice, noticeUntil = s, os.epoch("utc") + 4000
end

-- Index of the selected order; picks a neighbour when it is gone
local function selectedIndex()
  if not ORDERS or #ORDERS == 0 then selNo = nil; return nil end
  for i, o in ipairs(ORDERS) do
    if o.no == selNo then return i end
  end
  return nil
end

local prevIndex = 1        -- where the selection was (for picking a neighbour)

local function ensureSelection()
  local i = selectedIndex()
  if i then prevIndex = i; return i end
  if not ORDERS or #ORDERS == 0 then return nil end
  i = math.max(1, math.min(prevIndex, #ORDERS))
  selNo, itemScroll, prevIndex = ORDERS[i].no, 0, i
  return i
end

local function selectOrder(i)
  if not ORDERS or not ORDERS[i] then return end
  if ORDERS[i].no ~= selNo then itemScroll = 0 end
  selNo, prevIndex, confirmNo = ORDERS[i].no, i, nil
end

---------------------------------------------------------------------------
-- Drawing
---------------------------------------------------------------------------
local W, H = 0, 0
local MIN_W, MIN_H = 36, 14
local hits = {}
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

local function center(y, s, fg, bg)
  s = fit(s, W - 2)
  text(math.floor((W - #s) / 2) + 1, y, s, fg, bg)
end

local function onTouch(x1, y1, x2, y2, fn) hits[#hits + 1] = { x1, y1, x2, y2, fn } end

-- A filled button with a centered label; fn = nil draws it disabled
local function button(x, y, w, h, label, bg, fg, fn)
  fill(x, y, w, h, bg)
  label = fit(label, w - 2)
  text(x + math.floor((w - #label) / 2), y + math.floor((h - 1) / 2), label, fg, bg)
  if fn then onTouch(x, y, x + w - 1, y + h - 1, fn) end
end

local function ageMinutes(o)
  if o.time <= 0 then return nil end
  return math.max(0, math.floor((os.epoch("utc") - o.time) / 60000))
end

local sendAction   -- defined with the network code

local function drawHeader()
  fill(1, 1, W, 1, C_BRAND)
  text(2, 1, "KITCHEN", C_GOLD, C_BRAND)
  local clock = os.date("%H:%M")
  text(W - #clock, 1, clock, C_TEXT, C_BRAND)
  local info
  if notice and os.epoch("utc") < noticeUntil then
    info = notice
  elseif ORDERS then
    local n = { open = 0, preparing = 0, ready = 0 }
    for _, o in ipairs(ORDERS) do n[o.status] = n[o.status] + 1 end
    info = #ORDERS .. " open: " .. n.open .. " new, " .. n.preparing .. " preparing, "
      .. n.ready .. " ready"
  else
    info = ""
  end
  info = fit(info, W - 20)
  text(math.floor((W - #info) / 2) + 1, 1, info,
    (notice and os.epoch("utc") < noticeUntil) and C_GOLD or C_TEXT, C_BRAND)
end

-- Two small scroll buttons on one row
local function scrollButtons(x, y, w, canUp, canDown, up, down)
  local half = math.floor((w - 1) / 2)
  button(x, y, half, 1, "\30", canUp and C_LINE or C_BOARD, canUp and C_TEXT or C_LINE,
    canUp and up or nil)
  button(x + half + 1, y, w - half - 1, 1, "\31", canDown and C_LINE or C_BOARD,
    canDown and C_TEXT or C_LINE, canDown and down or nil)
end

local function drawList(LW, top, bottom)
  text(2, top, fit("ORDERS", LW - 2), C_MUTED, C_BOARD)
  local first = top + 1
  local rows = bottom - first + 1
  local n = #ORDERS
  local needScroll = n > rows
  local cap = needScroll and rows - 1 or rows
  -- Keep the selection visible
  local si = selectedIndex() or 1
  if si <= listScroll then listScroll = si - 1 end
  if si > listScroll + cap then listScroll = si - cap end
  listScroll = math.max(0, math.min(listScroll, math.max(0, n - cap)))

  for r = 1, cap do
    local i = r + listScroll
    local o = ORDERS[i]
    if not o then break end
    local y = first + r - 1
    local sel = o.no == selNo
    local bg = sel and C_GOLD or C_BOARD
    fill(1, y, LW, 1, bg)
    local age = ageMinutes(o)
    local ageS = age and (age .. "m") or ""
    local left = "#" .. o.no .. " " .. STATUS_LABEL[o.status]
    text(2, y, fit(left, LW - #ageS - 3), sel and C_BOARD or STATUS_COLOR[o.status], bg)
    text(LW - #ageS, y, ageS,
      sel and C_BOARD or ((age or 0) >= LATE_MINUTES and C_BRAND or C_MUTED), bg)
    onTouch(1, y, LW, y, function() selectOrder(i) end)
  end
  if needScroll then
    scrollButtons(2, bottom, LW - 2, listScroll > 0, listScroll + cap < n,
      function() listScroll = math.max(0, listScroll - cap) end,
      function() listScroll = listScroll + cap end)
  end
end

local function drawDetail(x0, top, bottom)
  local o = ORDERS[selectedIndex()]
  if not o then return end
  local w = W - x0
  -- Number + status badge
  local numS = "#" .. o.no
  text(x0 + 1, top, numS, C_GOLD, C_BOARD)
  local badge = " " .. (STATUS_LABEL[o.status] == "NEW" and "RECEIVED" or STATUS_LABEL[o.status]) .. " "
  local bx = x0 + 2 + #numS
  text(bx, top, badge, o.status == "open" and C_BOARD or C_TEXT,
    o.status == "open" and C_TEXT or STATUS_COLOR[o.status])
  local age = ageMinutes(o)
  local info = o.terminal .. "  " .. os.date("%H:%M", math.floor(o.time / 1000))
    .. (age and ("  " .. age .. " min") or "")
  text(x0 + 1, top + 1, fit(info, w - 1), (age or 0) >= LATE_MINUTES and C_BRAND or C_MUTED, C_BOARD)
  fill(x0 + 1, top + 2, w - 1, 1, C_BOARD)
  mon.setCursorPos(x0 + 1, top + 2)
  mon.setTextColor(C_LINE)
  mon.write(string.rep("\140", w - 1))

  -- Items: 2 rows apart when there is room, else 1
  local first = top + 3
  local rows = bottom - first + 1
  local n = #o.items
  local per = (n * 2 - 1 <= rows) and 2 or 1
  local cap = math.floor((rows + per - 1) / per)
  local needScroll = n > cap
  if needScroll then
    per = 1
    cap = rows - 1
  end
  itemScroll = math.max(0, math.min(itemScroll, math.max(0, n - cap)))
  local qW = 0
  for _, it in ipairs(o.items) do qW = math.max(qW, #(it.qty .. "x")) end
  for r = 1, cap do
    local it = o.items[r + itemScroll]
    if not it then break end
    local y = first + (r - 1) * per
    local q = it.qty .. "x"
    text(x0 + 1 + qW - #q, y, q, C_GOLD, C_BOARD)
    text(x0 + 3 + qW, y, fit(it.name, w - qW - 3), C_TEXT, C_BOARD)
  end
  if needScroll then
    scrollButtons(x0 + 1, bottom, w - 1, itemScroll > 0, itemScroll + cap < n,
      function() itemScroll = math.max(0, itemScroll - cap) end,
      function() itemScroll = itemScroll + cap end)
  end
end

local function drawButtons()
  local y = H - 2
  local si = selectedIndex()
  local o = si and ORDERS[si]
  local n = ORDERS and #ORDERS or 0
  local busy = pending ~= nil

  -- Main button: the next step for the selected order
  local mainLabel, mainBg, mainFg, mainFn = "-", C_LINE, C_MUTED, nil
  if o then
    local nxt = NEXT_STEP[o.status]
    if busy then
      mainLabel, mainBg, mainFg = "...", C_LINE, C_TEXT
    elseif nxt == "preparing" then
      mainLabel, mainBg, mainFg = "START", C_PREP, C_BOARD
      mainFn = function() sendAction(o.no, "preparing") end
    elseif nxt == "ready" then
      mainLabel, mainBg, mainFg = "READY", C_GO, C_TEXT
      mainFn = function() sendAction(o.no, "ready") end
    else
      local armed = confirmNo == o.no and os.epoch("utc") < (confirmUntil or 0)
      mainLabel = armed and "TAP AGAIN: COLLECTED" or "COLLECTED"
      mainBg, mainFg = C_GOLD, C_BOARD
      mainFn = function()
        if confirmNo == o.no and os.epoch("utc") < (confirmUntil or 0) then
          confirmNo = nil
          sendAction(o.no, "done")
        else
          confirmNo, confirmUntil = o.no, os.epoch("utc") + CONFIRM_SECS * 1000
        end
      end
    end
  end

  local back = o and not busy and PREV_STEP[o.status]
  local spec = {
    { "< Prev", C_LINE, (si and si > 1) and function() selectOrder(si - 1) end or nil, 1 },
    { "Next >", C_LINE, (si and si < n) and function() selectOrder(si + 1) end or nil, 1 },
    { "Step back", C_BRAND, back and function() sendAction(o.no, back) end or nil, 1 },
  }
  local weights = 5
  local x, free = 1, W - #spec
  for _, b in ipairs(spec) do
    local w = math.floor(free * b[4] / weights)
    button(x, y, w, 3, b[1], b[3] and b[2] or C_BOARD, b[3] and C_TEXT or C_LINE, b[3])
    x = x + w + 1
  end
  button(x, y, W - x + 1, 3, mainLabel, mainFn and mainBg or (busy and C_LINE or C_BOARD),
    mainFn and mainFg or (busy and C_TEXT or C_LINE), mainFn)
end

local function draw()
  if not mon then return end
  hits = {}
  mon.setBackgroundColor(C_BOARD)
  mon.clear()
  if W < MIN_W or H < MIN_H then
    center(math.floor(H / 2), "Monitor too small", C_TEXT, C_BOARD)
    return
  end
  drawHeader()

  if not ORDERS then
    center(math.floor(H / 2) - 1, message, C_GOLD, C_BOARD)
    center(math.floor(H / 2) + 1, subMessage, C_MUTED, C_BOARD)
    return
  end

  if CLOSED then
    center(math.floor(H / 2) - 1, "Kitchen closed", C_GOLD, C_BOARD)
    center(math.floor(H / 2) + 1, "Open it on the controller or a pocket", C_MUTED, C_BOARD)
    return
  end

  local top, bottom = 3, H - 4
  if os.epoch("utc") - lastNews > STALE * 1000 then
    center(2, "No connection to the controller - may be out of date", C_BRAND, C_BOARD)
  end
  ensureSelection()
  if #ORDERS == 0 then
    center(math.floor(H / 2), "No open orders", C_MUTED, C_BOARD)
  else
    local LW = math.max(16, math.floor(W * 0.32))
    drawList(LW, top, bottom)
    fill(LW + 1, top, 1, bottom - top + 1, C_LINE)
    drawDetail(LW + 1, top, bottom)
  end
  drawButtons()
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

local chimeTimer
local function chime()
  local sp = CONFIG.chime and peripheral.find("speaker")
  if sp then
    pcall(sp.playNote, "bell", 2, 18)
    chimeTimer = os.startTimer(0.25)
  end
end

---------------------------------------------------------------------------
-- Controller connection
---------------------------------------------------------------------------
local updater
local reqCounter = 0

local function send(msg) return link ~= nil and link.send(msg) end

local function sendHello()
  send({
    type = "hello",
    ver = updater and updater.version, bad = updater and updater.bad,
    boot = dev.bootHash(sec), fixed = dev.takeBootFixed(),
  })
end

sendAction = function(no, status)
  if pending then return end
  reqCounter = reqCounter + 1
  local req = os.epoch("utc") * 10 + reqCounter % 10
  if not send({ type = "kitchen_action", req = req, no = no, status = status }) then
    setNotice("Offline - not changed")
    return
  end
  pending = { req = req, no = no, status = status }
  replyTimer = os.startTimer(REPLY_SECONDS)
end

local function onResult(msg)
  if not pending or msg.req ~= pending.req then return end
  if not msg.ok then setNotice(tostring(msg.err or "Not changed")) end
  pending, replyTimer = nil, nil
end

---------------------------------------------------------------------------
-- Status on the computer itself, Ctrl+T
---------------------------------------------------------------------------
local function printStatus()
  dev.clearScreen()
  if PAIR then
    print("Kitchen display '" .. NAME .. "' on monitor (" .. tostring(SIDE) .. ").")
    print("Paired with controller #" .. CONTROLLER .. ".")
  else
    print("Not paired. On the controller: Devices & pairing")
    print("> + Pair device > Kitchen display. Then put")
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
    local ok, u = pcall(upd.client, { sec = sec, kind = "kitchen", dir = DIR, send = send })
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

  local known = nil          -- order numbers on the last state (nil = none yet)
  local heartbeat = os.startTimer(HEARTBEAT)
  local tick = os.startTimer(1)
  local function restartTimers()
    heartbeat, tick = os.startTimer(HEARTBEAT), os.startTimer(1)
    if pending then replyTimer = os.startTimer(REPLY_SECONDS) end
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
    elseif ev == "monitor_touch" and a == SIDE then
      for i = #hits, 1, -1 do
        local h = hits[i]
        if b >= h[1] and b <= h[3] and c >= h[2] and c <= h[4] then
          h[5]()
          break
        end
      end
      redraw = true
    elseif ev == "timer" then
      if a == heartbeat then
        sendHello()
        heartbeat = os.startTimer(HEARTBEAT)
      elseif a == tick then
        -- Clock, ages, the "tap again" window and notices run out
        tick = os.startTimer(5)
        if confirmNo and os.epoch("utc") >= (confirmUntil or 0) then confirmNo = nil end
        redraw = true
      elseif a == replyTimer then
        replyTimer = nil
        if pending then
          pending = nil
          setNotice("No answer from the controller - try again")
          redraw = true
        end
      elseif a == chimeTimer then
        chimeTimer = nil
        local sp = peripheral.find("speaker")
        if sp then pcall(sp.playNote, "bell", 2, 22) end
      end
    elseif ev == "rednet_message" and link then
      local msg = link.receive(a, b, c)
      if not msg then
        -- not for us, or not signed by the controller: ignored
      elseif updater and updater.handle(msg) then
        if updater.state == "ready" and not pending then
          mon.setBackgroundColor(C_BOARD)
          mon.clear()
          dev.clearScreen()
          print("Installing an update from the controller...")
          updater.apply()
        end
      elseif msg.type == "state" then
        local nos = setOrders(msg.kitchen)
        if nos and CLOSED then
          known = nil            -- reopening must not chime for old orders
          pending, confirmNo = nil, nil
          redraw = true
        elseif nos then
          if known then
            for no in pairs(nos) do
              if not known[no] then chime(); break end
            end
          end
          known = nos
          redraw = true
        end
      elseif msg.type == "kitchen_result" then
        onResult(msg)
        redraw = true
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
if not ok then fail("mckitchen crashed: " .. tostring(err)) end
os.pullEvent = oldPullEvent
printStatus()
print("Kitchen display stopped.")
