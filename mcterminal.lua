-- mcterminal.lua
-- Self-order terminal (kiosk) for an advanced computer with an ADVANCED
-- (touch) monitor attached on any side. Recommended monitor: 3 wide x 2 high
-- or bigger (minimum 2 x 2).
--
-- Customers tap products on the monitor, review their order and place it.
-- The order goes to the control computer (`mccontrol.lua`), which checks and
-- prices it and answers with an order number that is shown big on screen.
--
-- What this terminal offers (sections, hidden items, open/closed) is set on
-- the controller like for a menu board: a terminal is a "display" of kind
-- "terminal" there. Sold-out items can't be ordered.
--
-- Security (needs `mcsecure.lua` and `mcdevice.lua`): paired with the
-- controller by a floppy disk ("Devices & pairing" on the controller). Every message
-- is signed with this terminal's own key and replay-protected; the controller
-- never trusts names or prices from the terminal. Ctrl+T only works
-- after "Allow stop" on the controller, and booting from a disk is disabled.
--
-- Closed: when the controller says closed, or while a redstone signal is
-- present on `closedSide`, ordering is not available.

---------------------------------------------------------------------------
-- CONFIG
---------------------------------------------------------------------------
local PROTOCOL      = "mcdisplay"
local CACHE_FILE    = "mcterminal_state.dat"
local HEARTBEAT     = 30     -- seconds between "hello" messages
local IDLE_RESET    = 60     -- seconds without a touch before the order is dropped
local DONE_SECONDS  = 15     -- how long the order number stays on screen
local REPLY_SECONDS = 5      -- wait for the controller (one resend, then give up)
local MAX_LINES     = 20     -- different products per order (controller limit)
local MAX_QTY       = 20     -- of one product (controller limit)

local CONFIG = {
  side       = nil,          -- monitor side; nil = first advanced monitor found
  closedSide = "front",      -- redstone input that switches to closed mode

  palette = {
    [colors.red]       = 0xDA291C, -- brand red (header, remove buttons)
    [colors.yellow]    = 0xFFC72C, -- golden yellow (prices, highlights)
    [colors.black]     = 0x1C1C1C, -- background
    [colors.gray]      = 0x4A4A4A, -- bars, inactive buttons
    [colors.lightGray] = 0xA8A8A8, -- muted text
    [colors.white]     = 0xF7F7F7, -- text
    [colors.green]     = 0x2E9E44, -- add / place order buttons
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

-- Unpaired terminals hold no secrets and may stop with an error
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

-- Automatic updates. Without mcupdate.lua the terminal still works, but a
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
local SIDE          -- monitor side, set by findMonitor()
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
local link               -- signed channel to the controller

local function applyPairing(d)
  PAIR, NAME, CONTROLLER = d, d.name, d.controllerId
  link = dev.channel({
    sec = sec, key = sec.fromHex(d.key), name = NAME, peer = CONTROLLER,
    outDir = "d2c", inDir = "c2d", protocol = PROTOCOL,
  })
end

-- From the key file, or (while unpaired) from a pairing disk
local function loadPairing()
  local d = dev.loadPairing(sec, KEY_FILE) or dev.importPairingDisk(sec, KEY_FILE)
  if d then applyPairing(d) end
  return d ~= nil
end

---------------------------------------------------------------------------
-- Menu (what this terminal offers) and the customer's order
---------------------------------------------------------------------------
local MENU   -- from the controller or the cache; nil until the first one

local function infoMenu(text, sub)
  return { title = "Order here", closed = true, currency = "$", subtitle = {},
           sections = {}, closedText = text, closedSubtext = sub }
end

local VIEW = infoMenu("Not paired", "Insert a pairing disk from the controller")

local cart = {}      -- { {id, name, price, qty}, ... } in the order added
local notice         -- short message on the summary bar (until the next touch)

-- Keep only items with what an order needs
local function setMenu(menu)
  if type(menu) ~= "table" then return false end
  local sections = {}
  for _, s in ipairs(type(menu.sections) == "table" and menu.sections or {}) do
    local items = {}
    for _, it in ipairs(type(s.items) == "table" and s.items or {}) do
      if type(it.id) == "string" and type(it.price) == "number" then
        items[#items + 1] = { id = it.id, name = tostring(it.name or "?"), price = it.price,
          soldOut = it.soldOut == true }
      end
    end
    if #items > 0 then
      sections[#sections + 1] = { title = tostring(s.title or ""), items = items }
    end
  end
  menu.sections = sections
  menu.title    = tostring(menu.title or "")
  menu.currency = menu.currency or "$"
  menu.subtitle = type(menu.subtitle) == "table" and menu.subtitle or {}
  MENU, VIEW = menu, menu
  return true
end

local function loadCache()
  local data = dev.readTable(CACHE_FILE)
  if data then setMenu(data) end
end

local function saveCache() dev.writeTable(CACHE_FILE, MENU) end

local function closedNow()
  return MENU == nil or VIEW.closed == true or redstone.getInput(CONFIG.closedSide)
end

local function money(v)
  return (VIEW.currency or "$") .. string.format("%.2f", v or 0)
end

-- Same rounding as the controller
local function cartTotals()
  local n, t = 0, 0
  for _, l in ipairs(cart) do
    n = n + l.qty
    t = t + l.price * l.qty
  end
  return n, dev.roundCents(t)
end

-- After a new menu: drop what is no longer offered, take the new prices
local function reconcileCart()
  local avail = {}
  for _, s in ipairs(VIEW.sections) do
    for _, it in ipairs(s.items) do
      if not it.soldOut then avail[it.id] = it end   -- sold out: out of the cart
    end
  end
  local kept, changed = {}, false
  for _, l in ipairs(cart) do
    local it = avail[l.id]
    if it then
      if it.price ~= l.price or it.name ~= l.name then changed = true end
      l.price, l.name = it.price, it.name
      kept[#kept + 1] = l
    else
      changed = true
    end
  end
  cart = kept
  if changed then notice = "Your order was updated (menu changed)" end
end

---------------------------------------------------------------------------
-- Drawing
---------------------------------------------------------------------------
local W, H = 0, 0
local MIN_W, MIN_H = 26, 14
local hits = {}

local screen = "welcome"  -- welcome, menu, review, sending, done, message
local tab, scroll = 1, 0
local doneNo
local msgText, msgBack
local lastOrder         -- { req, sig } of the last order sent (for retries)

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

local C_DIAMOND = colors.lightBlue

-- Colour -> blit hex digit (colors.toBlit is missing in older versions)
local function blitHex(c)
  local i = 0
  while c > 1 do c, i = c / 2, i + 1 end
  return ("0123456789abcdef"):sub(i + 1, i + 1)
end

local function text(x, y, s, fg, bg)
  mon.setCursorPos(x, y)
  if s:find("\4", 1, true) then
    -- The diamond currency icon (character 4) in diamond blue
    local f, d = blitHex(fg), blitHex(C_DIAMOND)
    local fgs = {}
    for i = 1, #s do fgs[i] = s:byte(i) == 4 and d or f end
    mon.blit(s, table.concat(fgs), blitHex(bg):rep(#s))
    return
  end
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

-- Big digits for the order number (each pixel is 2 characters wide)
local FONT = {
  ["0"] = { "###", "# #", "# #", "# #", "###" }, ["1"] = { " # ", "## ", " # ", " # ", "###" },
  ["2"] = { "###", "  #", "###", "#  ", "###" }, ["3"] = { "###", "  #", "###", "  #", "###" },
  ["4"] = { "# #", "# #", "###", "  #", "  #" }, ["5"] = { "###", "#  ", "###", "  #", "###" },
  ["6"] = { "###", "#  ", "###", "# #", "###" }, ["7"] = { "###", "  #", "  #", "  #", "  #" },
  ["8"] = { "###", "# #", "###", "# #", "###" }, ["9"] = { "###", "# #", "###", "  #", "###" },
}

local function bigNumber(n, y)
  local s = tostring(n)
  local total = #s * 8 - 2
  if total > W - 2 then
    center(y + 2, "#" .. s, C_GOLD, C_BOARD)
    return
  end
  local x0 = math.floor((W - total) / 2) + 1
  for i = 1, #s do
    local g = FONT[s:sub(i, i)]
    for r = 1, 5 do
      for c = 1, 3 do
        if g[r]:sub(c, c) == "#" then fill(x0 + (i - 1) * 8 + (c - 1) * 2, y + r - 1, 2, 1, C_GOLD) end
      end
    end
  end
end

-- Logo: the same two parabolic arches as on the menu board (mcdisplay.lua),
-- drawn with 2x3 sub-pixel block characters
local ARCH_OUTER  = 0.60  -- outer half-width of one arch at the baseline
local ARCH_INNER  = 0.34  -- inner half-width at the baseline (stroke width)
local ARCH_HOLE   = 0.72  -- height of the inner opening
local ARCH_SPAN   = 2 * (0.5 + ARCH_OUTER)
local LOGO_ASPECT = 1.15  -- width : height
local BITS = { 1, 2, 4, 8, 16 }

local function inArch(x, y, c)
  if y < 0 or y > 1 then return false end
  local dx = math.abs(x - c)
  if dx > ARCH_OUTER * math.sqrt(1 - y) then return false end
  if y >= ARCH_HOLE then return true end
  return dx >= ARCH_INNER * math.sqrt(1 - y / ARCH_HOLE)
end

local function blitColor(c) return string.format("%x", math.floor(math.log(c) / math.log(2) + 0.5)) end

-- Draws the logo `rows` character rows tall, top-left cell at (col, row);
-- returns its width in characters
local function drawLogo(col, row, rows, fg, bg)
  local h = rows * 3
  local w = math.floor(h * LOGO_ASPECT + 0.5)
  local cells = math.ceil(w / 2)
  local function on(px, py)   -- sub-pixel, 0-based
    if px >= w then return false end
    local lx = ((px + 0.5) - w / 2) / w * ARCH_SPAN
    local ly = (h - (py + 0.5)) / h
    return inArch(lx, ly, -0.5) or inArch(lx, ly, 0.5)
  end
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
  return cells
end

-- Red header with the logo; returns the first row below it.
-- big (welcome screen): large logo with the title underneath.
-- Otherwise (order pages) only the title.
local function headerBar(title, big)
  if big and H >= 24 then
    fill(1, 1, W, 9, C_BRAND)
    local lw = math.ceil(math.floor(15 * LOGO_ASPECT + 0.5) / 2)   -- 5 rows tall
    drawLogo(math.floor((W - lw) / 2) + 1, 2, 5, C_GOLD, C_BRAND)
    center(8, title, C_TEXT, C_BRAND)
    return 10
  elseif H >= 20 then
    -- Order pages: just the title (the logo is only on the welcome screen)
    fill(1, 1, W, 3, C_BRAND)
    center(2, title, C_TEXT, C_BRAND)
    return 4
  end
  fill(1, 1, W, 1, C_BRAND)
  center(1, title, C_TEXT, C_BRAND)
  return 2
end

-- Splits text into lines of at most w characters, at spaces where possible
local function wrap(s, w)
  local lines, line = {}, ""
  for word in tostring(s):gmatch("%S+") do
    while #word > w do        -- a word longer than a line is cut
      if line ~= "" then lines[#lines + 1] = line; line = "" end
      lines[#lines + 1] = word:sub(1, w)
      word = word:sub(w + 1)
    end
    if line == "" then line = word
    elseif #line + 1 + #word <= w then line = line .. " " .. word
    else lines[#lines + 1] = line; line = word end
  end
  if line ~= "" then lines[#lines + 1] = line end
  return lines
end

-- Scrolling list between rows top..bottom; rowFn(index, y) draws one entry
local function list(n, top, bottom, rowFn)
  local per = H >= 20 and 2 or 1
  local cap = math.floor((bottom - top + 1) / per)
  local needScroll = n > cap
  if needScroll then cap = math.max(1, math.floor((bottom - top) / per)) end
  scroll = math.max(0, math.min(scroll, math.max(0, n - cap)))
  for i = 1, cap do
    local idx = i + scroll
    if idx > n then break end
    rowFn(idx, top + (i - 1) * per)
  end
  if needScroll then
    local half = math.floor((W - 2) / 2)
    local canUp, canDown = scroll > 0, scroll + cap < n
    button(2, bottom, half - 1, 1, "\30 Back", canUp and C_LINE or C_BOARD, canUp and C_TEXT or C_LINE,
      canUp and function() scroll = math.max(0, scroll - cap) end or nil)
    button(2 + half, bottom, W - 2 - half, 1, "More \31", canDown and C_LINE or C_BOARD,
      canDown and C_TEXT or C_LINE, canDown and function() scroll = scroll + cap end or nil)
  end
end

-- Summary line plus a row of buttons ({label, bg, fn, weight}) at the bottom
local function bottomBar(summary, summaryFg, buttons)
  fill(1, H - 3, W, 1, C_LINE)
  text(2, H - 3, fit(summary, W - 2), summaryFg, C_LINE)
  local weights = 0
  for _, b in ipairs(buttons) do weights = weights + b[4] end
  local x, free = 1, W - (#buttons - 1)
  for i, b in ipairs(buttons) do
    local w = i == #buttons and (W - x + 1) or math.floor(free * b[4] / weights)
    button(x, H - 2, w, 3, b[1], b[3] and b[2] or C_LINE, b[3] and C_TEXT or C_MUTED, b[3])
    x = x + w + 1
  end
end

local function resetOrder()
  cart, notice, tab, scroll, lastOrder = {}, nil, 1, 0, nil
  screen = "welcome"
end

local function addToCart(it)
  if it.soldOut then notice = "Sorry, that is sold out"; return end
  for _, l in ipairs(cart) do
    if l.id == it.id then
      if l.qty >= MAX_QTY then notice = "At most " .. MAX_QTY .. " of one item"; return end
      l.qty = l.qty + 1
      return
    end
  end
  if #cart >= MAX_LINES then notice = "At most " .. MAX_LINES .. " different items"; return end
  cart[#cart + 1] = { id = it.id, name = it.name, price = it.price, qty = 1 }
end

local function changeQty(line, delta)
  if delta > 0 and line.qty >= MAX_QTY then notice = "At most " .. MAX_QTY .. " of one item"; return end
  line.qty = line.qty + delta
  if line.qty <= 0 then
    for i, l in ipairs(cart) do
      if l == line then table.remove(cart, i); break end
    end
    if #cart == 0 then screen, scroll = "menu", 0 end
  end
end

local placeOrder   -- defined with the network code

local function drawWelcome()
  local top = headerBar(VIEW.title, true)
  -- Footer (slogan): wrapped onto up to 3 lines at the bottom
  local foot = VIEW.footer and wrap(VIEW.footer, W - 2) or {}
  while #foot > 3 do foot[#foot] = nil end
  local footTop = H - #foot + 1
  for i, line in ipairs(foot) do center(footTop + i - 1, line, C_MUTED, C_BOARD) end

  local mid = math.floor((top + footTop - 1) / 2)
  if closedNow() then
    center(mid - 1, VIEW.closedText or "Closed", C_GOLD, C_BOARD)
    center(mid + 1, VIEW.closedSubtext or "", C_TEXT, C_BOARD)
    center(mid + 3, "Ordering is not available", C_MUTED, C_BOARD)
  else
    local start = function() screen, tab, scroll = "menu", 1, 0 end
    onTouch(1, 1, W, H, start)    -- anywhere
    local y = top + 1
    for _, s in ipairs(VIEW.subtitle) do
      for _, line in ipairs(wrap(s, W - 2)) do
        if y < mid - 2 then center(y, line, C_MUTED, C_BOARD); y = y + 1 end
      end
    end
    local bw = math.min(W - 4, 30)
    button(math.floor((W - bw) / 2) + 1, mid - 1, bw, 3, "Touch to order", C_GOLD, C_BOARD, start)
  end
end

local function drawMenu()
  local top = headerBar(VIEW.title)
  local sections = VIEW.sections
  tab = math.max(1, math.min(tab, #sections))

  -- Section tabs (whole titles, one space of padding each side), wrapping
  -- onto more rows when they don't fit next to each other
  local x, y = 2, top + 1
  for i, s in ipairs(sections) do
    local label = fit(s.title, W - 4)
    local w = #label + 2
    if x > 2 and x + w - 1 > W - 1 then x, y = 2, y + 1 end
    local active = i == tab
    button(x, y, w, 1, label, active and C_GOLD or C_LINE, active and C_BOARD or C_TEXT,
      function() tab, scroll = i, 0 end)
    x = x + w + 1
  end

  local items = sections[tab] and sections[tab].items or {}
  if #sections == 0 then center(y + 3, "Nothing to order right now", C_MUTED, C_BOARD) end
  local qtyOf = {}
  for _, l in ipairs(cart) do qtyOf[l.id] = l.qty end

  list(#items, math.min(y + 2, H - 5), H - 5, function(idx, ry)
    local it = items[idx]
    if it.soldOut then
      -- Crossed out: grey name with a line (\140) through every gap and
      -- past both ends, "SOLD OUT" in red where price and buttons would be
      local nameW = W - 2 - 9 - 1
      local name = fit(it.name, nameW - 2):gsub(" ", "\140")
      text(2, ry, "\140" .. name .. "\140", C_MUTED, C_BOARD)
      text(W - 8, ry, "SOLD OUT", C_BRAND, C_BOARD)
      return
    end
    local add = function() addToCart(it) end
    local priceS = money(it.price)
    local q = qtyOf[it.id]
    local prefix = q and (q .. "x ") or ""
    -- Right side: price, then [-] (only once it is in the cart) and [+];
    -- the space for [-] is always kept so the prices stay in one column
    local nameW = W - 2 - 12 - 1 - #priceS - 1
    text(2, ry, prefix, C_GOLD, C_BOARD)
    text(2 + #prefix, ry, fit(it.name, nameW - #prefix), C_TEXT, C_BOARD)
    text(W - 13 - #priceS, ry, priceS, C_GOLD, C_BOARD)
    onTouch(1, ry, W - 13, ry, add)
    if q then
      local remove = function()
        for _, l in ipairs(cart) do
          if l.id == it.id then changeQty(l, -1); break end
        end
      end
      button(W - 11, ry, 5, 1, "-", C_BRAND, C_TEXT, remove)
    end
    button(W - 5, ry, 5, 1, "+", C_GO, C_TEXT, add)
  end)

  local n, total = cartTotals()
  bottomBar(notice or (n == 0 and "Tap + to add items" or (n .. " item(s)   " .. money(total))),
    notice and C_GOLD or C_TEXT, {
      { "Cancel", C_BRAND, resetOrder, 1 },
      { "Review order", C_GO, n > 0 and function() screen, scroll = "review", 0 end or nil, 2 },
    })
end

local function drawReview()
  local top = headerBar("Your order")
  list(#cart, top + 1, H - 5, function(idx, ry)
    local l = cart[idx]
    local lineS = money(l.price * l.qty)
    local plusX = W - #lineS - 5
    button(2, ry, 3, 1, "-", C_BRAND, C_TEXT, function() changeQty(l, -1) end)
    text(6, ry, fit(l.qty .. "x " .. l.name, plusX - 7), C_TEXT, C_BOARD)
    button(plusX, ry, 3, 1, "+", C_GO, C_TEXT, function() changeQty(l, 1) end)
    text(W - #lineS, ry, lineS, C_GOLD, C_BOARD)
  end)
  local _, total = cartTotals()
  bottomBar(notice or ("Total: " .. money(total)), C_GOLD, {
    { "< More", C_LINE, function() screen, scroll = "menu", 0 end, 1 },
    { "Clear", C_BRAND, function() cart, screen, scroll = {}, "menu", 0 end, 1 },
    { "Place order", C_GO, #cart > 0 and function() placeOrder() end or nil, 2 },
  })
end

local function drawDone()
  local mid = math.floor(H / 2)
  headerBar("Thank you!")
  center(mid - 5, "Your order number", C_TEXT, C_BOARD)
  bigNumber(doneNo, mid - 3)
  center(mid + 3, "Please wait at the counter", C_TEXT, C_BOARD)
  center(H, "Touch to continue", C_MUTED, C_BOARD)
  onTouch(1, 1, W, H, resetOrder)
end

local function drawMessage()
  local mid = math.floor(H / 2)
  headerBar(VIEW.title)
  center(mid - 1, msgText or "", C_GOLD, C_BOARD)
  center(mid + 1, "Touch to go back", C_MUTED, C_BOARD)
  onTouch(1, 1, W, H, function() screen, scroll = msgBack or "welcome", 0 end)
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
  -- Closing (controller or redstone) ends an order in progress
  if (screen == "menu" or screen == "review") and closedNow() then resetOrder() end
  if screen == "welcome" then drawWelcome()
  elseif screen == "menu" then drawMenu()
  elseif screen == "review" then drawReview()
  elseif screen == "sending" then
    headerBar(VIEW.title)
    center(math.floor(H / 2), "Sending your order...", C_TEXT, C_BOARD)
  elseif screen == "done" then drawDone()
  else drawMessage() end
end

-- Text scale: 1 on big monitors, 0.5 otherwise. Changing the scale fires
-- monitor_resize, so the scale is only set when it changes and the resize
-- handler ignores events where the size stayed the same.
local function setup()
  local w, h = mon.getSize()
  local scale = mon.getTextScale()
  -- Size at scale 1, worked out from the current size
  local w1, h1 = w * scale, h * scale
  local want = (w1 < 36 or h1 < 16) and 0.5 or 1
  if want ~= scale then mon.setTextScale(want) end
  W, H = mon.getSize()
  for slot, rgb in pairs(CONFIG.palette) do mon.setPaletteColor(slot, rgb) end
end

---------------------------------------------------------------------------
-- Controller connection
---------------------------------------------------------------------------
local pending           -- { req, msg, tries } while an order is on its way

local replyTimer, doneTimer
local updater           -- mcupdate client, or nil

local function send(msg) return link ~= nil and link.send(msg) end

local function sendHello()
  send({
    type = "hello",
    ver = updater and updater.version, bad = updater and updater.bad,
    boot = dev.bootHash(sec), fixed = dev.takeBootFixed(),
  })
end

-- Install a downloaded update, but never in the middle of an order
local function maybeApplyUpdate()
  if updater and updater.state == "ready" and screen == "welcome" and not pending then
    mon.setBackgroundColor(C_BOARD)
    mon.clear()
    dev.clearScreen()
    print("Installing an update from the controller...")
    updater.apply()
  end
end

local function showMessage(textLine, back)
  msgText, msgBack, screen = textLine, back, "message"
end

local function showDone(no)
  doneNo, lastOrder = no, nil
  cart, notice, screen = {}, nil, "done"
  doneTimer = os.startTimer(DONE_SECONDS)
end

placeOrder = function()
  if closedNow() or #cart == 0 then return end
  local items = {}
  for _, l in ipairs(cart) do items[#items + 1] = { id = l.id, qty = l.qty } end
  local _, total = cartTotals()
  -- The same cart sent again (after "could not reach") keeps its request id,
  -- so the controller answers with the order it may already have
  local sig = textutils.serialize(items) .. total
  if not (lastOrder and lastOrder.sig == sig) then
    lastOrder = { req = os.epoch("utc"), sig = sig }
  end
  local msg = { type = "order", req = lastOrder.req, items = items, total = total }
  pending = { req = msg.req, msg = msg, tries = 1 }
  screen = "sending"
  if not send(msg) then
    pending = nil
    showMessage("Ordering is offline - please order at the counter", "review")
    return
  end
  replyTimer = os.startTimer(REPLY_SECONDS)
end

local function onReplyTimeout()
  if not pending then return end
  if pending.tries < 2 then
    pending.tries = pending.tries + 1
    send(pending.msg)
    replyTimer = os.startTimer(REPLY_SECONDS)
  else
    pending = nil
    showMessage("Could not reach the counter - please try again", "review")
  end
end

local function validNo(no)
  return type(no) == "number" and no == math.floor(no) and no >= 1 and no <= 999
end

local function onOrderResult(msg)
  if not pending or msg.req ~= pending.req then
    -- A late answer to the order the customer is still looking at
    if lastOrder and msg.req == lastOrder.req and msg.ok and validNo(msg.no)
        and (screen == "message" or screen == "review") then
      showDone(msg.no)
    end
    return
  end
  pending, replyTimer = nil, nil
  if msg.ok and validNo(msg.no) then
    showDone(msg.no)
  else
    showMessage(tostring(msg.err or "The order was not accepted"), "review")
  end
end

---------------------------------------------------------------------------
-- Status on the computer itself, Ctrl+T
---------------------------------------------------------------------------
local function printStatus()
  dev.clearScreen()
  if PAIR then
    print("Order terminal '" .. NAME .. "' on monitor (" .. tostring(SIDE) .. ").")
    print("Paired with controller #" .. CONTROLLER .. ".")
  else
    print("Not paired. On the controller: Devices & pairing")
    print("> + Pair device > Order terminal. Then put the disk")
    print("into a disk drive attached to this computer")
    print("and restart it.")
  end
  if not modemName then printError("No ender/wireless modem - can't send orders.") end
  print("Redstone on '" .. CONFIG.closedSide .. "' stops ordering.")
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
    local ok, u = pcall(upd.client, { sec = sec, kind = "terminal", dir = DIR, send = send })
    if ok then updater = u end
  end
  if PAIR then
    loadCache()
    if not MENU then VIEW = infoMenu("Starting...", "Waiting for the controller") end
  end
  if not waitForMonitor() then return "stopped" end
  setup()
  draw()
  printStatus()
  -- Running and drawing: this version works, keep it (see mcboot.lua)
  if updater then updater.confirm() end
  sendHello()

  local lastTouch = os.epoch("utc")
  local heartbeat = os.startTimer(HEARTBEAT)
  local tick = os.startTimer(5)
  -- Some waits throw our timers away: start them again
  local function restartTimers()
    heartbeat, tick = os.startTimer(HEARTBEAT), os.startTimer(5)
    if pending then replyTimer = os.startTimer(REPLY_SECONDS) end
    if screen == "done" then doneTimer = os.startTimer(1) end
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
      if screen ~= "sending" then
        lastTouch = os.epoch("utc")
        notice = nil
        for i = #hits, 1, -1 do
          local h = hits[i]
          if b >= h[1] and b <= h[3] and c >= h[2] and c <= h[4] then
            h[5]()
            break
          end
        end
        redraw = true
      end
    elseif ev == "timer" then
      if a == heartbeat then
        sendHello()
        heartbeat = os.startTimer(HEARTBEAT)
      elseif a == replyTimer then
        replyTimer = nil
        onReplyTimeout()
        redraw = true
      elseif a == doneTimer then
        doneTimer = nil
        if screen == "done" then resetOrder(); redraw = true end
      elseif a == tick then
        tick = os.startTimer(5)
        -- An abandoned order is dropped after a while
        if (screen == "menu" or screen == "review" or screen == "message")
            and os.epoch("utc") - lastTouch > IDLE_RESET * 1000 then
          resetOrder()
          redraw = true
        end
      end
    elseif ev == "rednet_message" and link then
      local msg = link.receive(a, b, c)
      if not msg then
        -- not for us, or not signed by the controller: ignored
      elseif updater and updater.handle(msg) then
        -- update offer/chunk: installed below once the screen is idle
      elseif msg.type == "state" then
        if setMenu(msg.menu) then
          saveCache()
          reconcileCart()
          if #cart == 0 and screen == "review" then screen = "menu" end
          redraw = true
        end
      elseif msg.type == "order_result" then
        onOrderResult(msg)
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
        VIEW = infoMenu("Starting...", "Waiting for the controller")
        printStatus()
        print("Paired. The key was removed from the disk; take it out.")
        sendHello()
        redraw = true
      end
    elseif ev == "redstone" then
      redraw = true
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
      -- Our own scale change also fires this: only react to a real change
      local w, h = mon.getSize()
      if w ~= W or h ~= H then
        setup()
        redraw = true
      end
    end
    if redraw then draw() end
    maybeApplyUpdate()
  end
end

local ok, err = pcall(run)
-- A stop the controller allowed: mcboot.lua lets the shell open
if ok then _G.mcStopAllowed = true end
if not ok then fail("mcterminal crashed: " .. tostring(err)) end
os.pullEvent = oldPullEvent
printStatus()
print("Terminal stopped.")
