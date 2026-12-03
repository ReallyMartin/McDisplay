-- mcdisplay.lua
-- Restaurant menu board for an advanced (color) monitor attached to the
-- BOTTOM of the computer. Designed for an 8x2 monitor wall.
--
-- Layout:
--   +--------------------------------------------------------------+
--   | [M] McDonald's                              tagline / hours  |  header
--   |==============================================================|
--   |  BURGERS     o o  |  FRIES & SIDES  o o |  DRINKS            |  section bars
--   |  ~~~~~~~~-------  |  ~~~~~~~~~~-------  |  ~~~~~~~~~~~~~~~~  |  progress bars
--   |  ITEM [NEW] .. $0.00 | ITEM ..... $0.00 | ITEM ....... $0.00 |  large text
--   |  ITEM ........ $0.00 | ITEM ..... $0.00 | ITEM ....... $0.00 |
--   |--------------------------------------------------------------|
--   |                     footer message                           |  footer
--   +--------------------------------------------------------------+
--
-- The menu content (title, texts, sections, items, prices, open/closed) is
-- sent by the control computer running `mccontrol.lua` over rednet (ender or
-- wireless modem). The last received menu is cached on disk, so the board
-- keeps working while the controller is offline.
--
-- Security (needs `mcsecure.lua` next to this file): the display is paired
-- with the controller by a floppy disk holding its own key ("+ Pair" on the
-- controller, then put the disk into a drive attached to this computer). Only
-- messages signed with that key are accepted. Ctrl+T asks for the admin
-- password, and booting from a disk is disabled.
--
-- Each section becomes a column. Each item has a `name`, a `price` and an
-- optional `tag` (a small badge such as "NEW").
--
-- If a section has more items than fit, it is split into pages that rotate
-- every `rotateSeconds`. Rotating sections show page dots in their title bar
-- and a gold progress bar under it. Touching the monitor skips to the next
-- page.
--
-- Closed mode: when the controller says closed, or while a redstone signal is
-- present on `closedSide`, the board only shows the logo and title, centered,
-- with a "closed" message.

---------------------------------------------------------------------------
-- CONFIG (local hardware settings; the content comes from the controller)
---------------------------------------------------------------------------
local PROTOCOL   = "mcdisplay"
local CACHE_FILE = "mcdisplay_state.dat"
local HEARTBEAT  = 30          -- seconds between "hello" messages

local CONFIG = {
  side       = "bottom",
  closedSide = "front",        -- redstone input that switches to closed mode

  -- Monitor palette (slot -> RGB). Slots are reused for the board's colors.
  palette = {
    [colors.red]       = 0xDA291C, -- brand red (header, section bars)
    [colors.yellow]    = 0xFFC72C, -- golden yellow (logo, prices)
    [colors.black]     = 0x1C1C1C, -- board background
    [colors.gray]      = 0x4A4A4A, -- dividers and dot leaders
    [colors.lightGray] = 0xA8A8A8, -- inactive page dots
    [colors.white]     = 0xF7F7F7, -- item names, title
  },
}

-- Color roles
local C_BRAND  = colors.red
local C_GOLD   = colors.yellow
local C_BOARD  = colors.black
local C_LINE   = colors.gray
local C_MUTED  = colors.lightGray
local C_TEXT   = colors.white

---------------------------------------------------------------------------
-- Protection first: Ctrl+T must not drop to a shell (it asks for the admin
-- password instead), and the computer must not boot from a disk next to it.
-- A paired display never ends in a shell on a fault: it shows the problem
-- and waits or restarts.
---------------------------------------------------------------------------
local oldPullEvent = os.pullEvent
os.pullEvent = os.pullEventRaw
if settings.get("shell.allow_disk_startup") ~= false then
  settings.set("shell.allow_disk_startup", false)
  settings.save()
end

local KEY_FILE = "mcdisplay.key"

local function restartAfter(msg)
  term.setBackgroundColor(colors.black)
  term.setTextColor(colors.white)
  term.clear()
  term.setCursorPos(1, 1)
  printError(msg)
  print("Restarting in 15 seconds...")
  sleep(15)
  os.reboot()
end

-- Unpaired displays hold no secrets and may stop with an error
local function fail(msg)
  if fs.exists(KEY_FILE) then restartAfter(msg) end
  os.pullEvent = oldPullEvent
  error(msg, 0)
end

local DIR = fs.getDir(shell.getRunningProgram())
local okSec, sec = pcall(dofile, fs.combine(DIR, "mcsecure.lua"))
if not okSec then fail("Security module missing or broken: " .. tostring(sec)) end

-- Automatic updates (optional: without mcupdate.lua the display just works)
local okUpd, upd = pcall(dofile, fs.combine(DIR, "mcupdate.lua"))
if not okUpd then upd = nil end

---------------------------------------------------------------------------
-- Monitor and modem (both may be missing; checked again when attached)
---------------------------------------------------------------------------
local SIDE = CONFIG.side
local mon            -- set by findMonitor()
local modemName      -- open ender/wireless modem, or nil

-- Returns nil when the monitor is fine, otherwise the problem
local function findMonitor()
  local m = peripheral.wrap(SIDE)
  if not m or peripheral.getType(SIDE) ~= "monitor" then
    return "No monitor on side '" .. SIDE .. "'"
  end
  if not m.isColor() then
    return "Monitor on '" .. SIDE .. "' is not an advanced (color) monitor"
  end
  mon = m
end

local function openModem()
  local m = peripheral.find("modem", function(_, p) return p.isWireless() end)
  modemName = m and peripheral.getName(m) or nil
  if modemName then rednet.open(modemName) end
  return modemName ~= nil
end

local function readTable(path)
  if not fs.exists(path) then return nil end
  local f = fs.open(path, "r")
  local data = textutils.unserialize(f.readAll())
  f.close()
  return type(data) == "table" and data or nil
end

local function writeTable(path, data)
  local f = fs.open(path, "w")
  f.write(textutils.serialize(data))
  f.close()
end

-- Pairing data written by the controller onto a floppy:
-- { name, key (hex), controllerId, admin = { salt, iter, hash } }
local PAIR
local NAME, KEY, CONTROLLER   -- display name, raw key, controller computer ID

local function validPairing(d)
  return type(d) == "table" and type(d.name) == "string" and d.name ~= ""
    and type(d.key) == "string" and #d.key == 64 and sec.fromHex(d.key) ~= nil
    and type(d.controllerId) == "number"
end

local function applyPairing(d)
  PAIR = d
  NAME, KEY, CONTROLLER = d.name, sec.fromHex(d.key), d.controllerId
end

local function loadPairing()
  local d = readTable(KEY_FILE)
  if validPairing(d) then applyPairing(d); return true end
  return false
end

-- Take the key from a pairing disk in any attached drive and delete it from
-- the disk. Only used while unpaired, so nobody can re-pair a running display
-- by putting a drive next to it.
local function importPairingDisk()
  for _, drv in ipairs({ peripheral.find("drive") }) do
    local mount = drv.isDiskPresent() and drv.getMountPath()
    if mount then
      local path = fs.combine(mount, KEY_FILE)
      local d = readTable(path)
      if validPairing(d) then
        writeTable(KEY_FILE, d)
        fs.delete(path)
        applyPairing(d)
        return true
      end
    end
  end
  return false
end

-- The menu currently shown (from the controller or the cache).
-- `nil` until the first menu arrives.
local MENU

local function loadCache()
  if not fs.exists(CACHE_FILE) then return end
  local f = fs.open(CACHE_FILE, "r")
  local data = textutils.unserialize(f.readAll())
  f.close()
  return data
end

local function saveCache()
  local f = fs.open(CACHE_FILE, "w")
  f.write(textutils.serialize(MENU))
  f.close()
end

-- Status screens shown before any menu was received
local function infoMenu(text, subtext)
  return { title = "Menu", closed = true, rotateSeconds = 8, currency = "$",
           sections = {}, closedText = text, closedSubtext = subtext }
end

-- `M` is what the renderer draws: the current menu, or a status screen
local M = infoMenu("Not paired", "Insert a pairing disk from the controller")
local menuVersion = 0   -- bumped on every new menu (invalidates the layout)

local function setMenu(menu)
  if type(menu) ~= "table" then return false end
  menuVersion = menuVersion + 1
  menu.title         = tostring(menu.title or "")
  menu.currency      = menu.currency or "$"
  menu.rotateSeconds = math.max(1, tonumber(menu.rotateSeconds) or 8)
  menu.sections      = menu.sections or {}
  MENU, M = menu, menu
  return true
end

local function toBlit(c)
  if colors.toBlit then return colors.toBlit(c) end
  local i = math.floor(math.log(c) / math.log(2) + 0.5)
  return ("0123456789abcdef"):sub(i + 1, i + 1)
end

---------------------------------------------------------------------------
-- Canvas: a sub-pixel buffer (2x3 sub-pixels per character cell, rendered
-- with teletext characters) plus a text layer drawn on top of it.
--
-- Edge buffer: the outermost ring of sub-pixels (and the outermost ring of
-- character cells for text) only ever shows the board background.
---------------------------------------------------------------------------
local COLS, ROWS, PW, PH
local pix, overlay

local function newCanvas(bg)
  COLS, ROWS = mon.getSize()
  PW, PH = COLS * 2, ROWS * 3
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

-- Fill whole character cells (col/row are 1-based character coordinates)
local function fillCells(col, row, w, h, c)
  fillPx(col * 2 - 1, row * 3 - 2, w * 2, h * 3, c)
end

-- Sub-pixel coordinates of the top-left of a character cell
local function cellX(col) return col * 2 - 1 end
local function cellY(row) return row * 3 - 2 end

-- Write normal (small) text. Background defaults to what is painted below.
local function text(col, row, str, fg, bg)
  if row < 2 or row > ROWS - 1 then return end                  -- edge buffer
  overlay[row] = overlay[row] or {}
  for i = 1, #str do
    local c = col + i - 1
    if c >= 2 and c <= COLS - 1 then
      overlay[row][c] = { str:sub(i, i), fg, bg or pix[cellY(row)][cellX(c)] }
    end
  end
end

local BITS = { 1, 2, 4, 8, 16 }

local function flush()
  for row = 1, ROWS do
    local chars, fgs, bgs = {}, {}, {}
    local ov = overlay[row] or {}
    for col = 1, COLS do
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
        -- Teletext chars always draw the bottom-right sub-pixel in the
        -- background color, so that pixel decides the cell background.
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
-- Logo (golden arches), drawn from two parabolic arches
---------------------------------------------------------------------------
local ARCH_OUTER  = 0.60  -- outer half-width of one arch at the baseline
local ARCH_INNER  = 0.34  -- inner half-width at the baseline (stroke width)
local ARCH_HOLE   = 0.72  -- height of the inner opening
local ARCH_SPAN   = 2 * (0.5 + ARCH_OUTER)
local LOGO_ASPECT = 1.15  -- width : height

local function inArch(x, y, c)
  if y < 0 or y > 1 then return false end
  local dx = math.abs(x - c)
  if dx > ARCH_OUTER * math.sqrt(1 - y) then return false end
  if y >= ARCH_HOLE then return true end
  return dx >= ARCH_INNER * math.sqrt(1 - y / ARCH_HOLE)
end

-- Draw the logo with its top-left corner at sub-pixel (x, y), h tall.
-- Returns the width it used.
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
-- Bitmap fonts
--   FONT_TITLE: 5x7 with lowercase, for the header and section titles
--   FONT_ITEM : 3x5 uppercase, for item names and prices (about 2x the
--               height of normal monitor text at this resolution)
---------------------------------------------------------------------------
local TITLE_SRC = { -- one number per row, bit 0x10 = leftmost column
  A={0x0E,0x11,0x11,0x1F,0x11,0x11,0x11}, B={0x1E,0x11,0x11,0x1E,0x11,0x11,0x1E},
  C={0x0E,0x11,0x10,0x10,0x10,0x11,0x0E}, D={0x1E,0x11,0x11,0x11,0x11,0x11,0x1E},
  E={0x1F,0x10,0x10,0x1E,0x10,0x10,0x1F}, F={0x1F,0x10,0x10,0x1E,0x10,0x10,0x10},
  G={0x0E,0x11,0x10,0x17,0x11,0x11,0x0F}, H={0x11,0x11,0x11,0x1F,0x11,0x11,0x11},
  I={0x0E,0x04,0x04,0x04,0x04,0x04,0x0E}, J={0x07,0x02,0x02,0x02,0x02,0x12,0x0C},
  K={0x11,0x12,0x14,0x18,0x14,0x12,0x11}, L={0x10,0x10,0x10,0x10,0x10,0x10,0x1F},
  M={0x11,0x1B,0x15,0x15,0x11,0x11,0x11}, N={0x11,0x11,0x19,0x15,0x13,0x11,0x11},
  O={0x0E,0x11,0x11,0x11,0x11,0x11,0x0E}, P={0x1E,0x11,0x11,0x1E,0x10,0x10,0x10},
  Q={0x0E,0x11,0x11,0x11,0x15,0x12,0x0D}, R={0x1E,0x11,0x11,0x1E,0x14,0x12,0x11},
  S={0x0F,0x10,0x10,0x0E,0x01,0x01,0x1E}, T={0x1F,0x04,0x04,0x04,0x04,0x04,0x04},
  U={0x11,0x11,0x11,0x11,0x11,0x11,0x0E}, V={0x11,0x11,0x11,0x11,0x11,0x0A,0x04},
  W={0x11,0x11,0x11,0x15,0x15,0x15,0x0A}, X={0x11,0x11,0x0A,0x04,0x0A,0x11,0x11},
  Y={0x11,0x11,0x11,0x0A,0x04,0x04,0x04}, Z={0x1F,0x01,0x02,0x04,0x08,0x10,0x1F},
  a={0x00,0x00,0x0E,0x01,0x0F,0x11,0x0F}, b={0x10,0x10,0x16,0x19,0x11,0x11,0x1E},
  c={0x00,0x00,0x0E,0x10,0x10,0x11,0x0E}, d={0x01,0x01,0x0D,0x13,0x11,0x11,0x0F},
  e={0x00,0x00,0x0E,0x11,0x1F,0x10,0x0E}, f={0x06,0x09,0x08,0x1C,0x08,0x08,0x08},
  g={0x00,0x0F,0x11,0x11,0x0F,0x01,0x0E}, h={0x10,0x10,0x16,0x19,0x11,0x11,0x11},
  i={0x04,0x00,0x0C,0x04,0x04,0x04,0x0E}, j={0x02,0x00,0x06,0x02,0x02,0x12,0x0C},
  k={0x10,0x10,0x12,0x14,0x18,0x14,0x12}, l={0x0C,0x04,0x04,0x04,0x04,0x04,0x0E},
  m={0x00,0x00,0x1A,0x15,0x15,0x11,0x11}, n={0x00,0x00,0x16,0x19,0x11,0x11,0x11},
  o={0x00,0x00,0x0E,0x11,0x11,0x11,0x0E}, p={0x00,0x00,0x1E,0x11,0x1E,0x10,0x10},
  q={0x00,0x00,0x0D,0x13,0x0F,0x01,0x01}, r={0x00,0x00,0x16,0x19,0x10,0x10,0x10},
  s={0x00,0x00,0x0E,0x10,0x0E,0x01,0x1E}, t={0x08,0x08,0x1C,0x08,0x08,0x09,0x06},
  u={0x00,0x00,0x11,0x11,0x11,0x13,0x0D}, v={0x00,0x00,0x11,0x11,0x11,0x0A,0x04},
  w={0x00,0x00,0x11,0x11,0x15,0x15,0x0A}, x={0x00,0x00,0x11,0x0A,0x04,0x0A,0x11},
  y={0x00,0x00,0x11,0x11,0x0F,0x01,0x0E}, z={0x00,0x00,0x1F,0x02,0x04,0x08,0x1F},
  ["0"]={0x0E,0x11,0x13,0x15,0x19,0x11,0x0E}, ["1"]={0x04,0x0C,0x04,0x04,0x04,0x04,0x0E},
  ["2"]={0x0E,0x11,0x01,0x02,0x04,0x08,0x1F}, ["3"]={0x1F,0x02,0x04,0x02,0x01,0x11,0x0E},
  ["4"]={0x02,0x06,0x0A,0x12,0x1F,0x02,0x02}, ["5"]={0x1F,0x10,0x1E,0x01,0x01,0x11,0x0E},
  ["6"]={0x06,0x08,0x10,0x1E,0x11,0x11,0x0E}, ["7"]={0x1F,0x01,0x02,0x04,0x08,0x08,0x08},
  ["8"]={0x0E,0x11,0x11,0x0E,0x11,0x11,0x0E}, ["9"]={0x0E,0x11,0x11,0x0F,0x01,0x02,0x0C},
  ["'"]={0x04,0x04,0x08,0x00,0x00,0x00,0x00}, ["."]={0x00,0x00,0x00,0x00,0x00,0x0C,0x0C},
  ["!"]={0x04,0x04,0x04,0x04,0x04,0x00,0x04}, ["-"]={0x00,0x00,0x00,0x1F,0x00,0x00,0x00},
  ["&"]={0x0C,0x12,0x14,0x08,0x15,0x12,0x0D}, [","]={0x00,0x00,0x00,0x00,0x0C,0x04,0x08},
}

local ITEM_SRC = { -- rows separated by spaces, "1" = pixel
  A="010 101 111 101 101", B="110 101 110 101 110", C="011 100 100 100 011",
  D="110 101 101 101 110", E="111 100 110 100 111", F="111 100 110 100 100",
  G="011 100 101 101 011", H="101 101 111 101 101", I="111 010 010 010 111",
  J="001 001 001 101 010", K="101 101 110 101 101", L="100 100 100 100 111",
  M="10001 11011 10101 10001 10001", N="1001 1101 1011 1001 1001",
  O="010 101 101 101 010", P="110 101 110 100 100", Q="010 101 101 101 011",
  R="110 101 110 101 101", S="011 100 010 001 110", T="111 010 010 010 010",
  U="101 101 101 101 111", V="101 101 101 101 010",
  W="10001 10001 10101 11011 10001", X="101 101 010 101 101",
  Y="101 101 010 010 010", Z="111 001 010 100 111",
  ["0"]="111 101 101 101 111", ["1"]="010 110 010 010 111", ["2"]="110 001 010 100 111",
  ["3"]="110 001 010 001 110", ["4"]="101 101 111 001 001", ["5"]="111 100 110 001 110",
  ["6"]="011 100 111 101 111", ["7"]="111 001 010 010 010", ["8"]="111 101 111 101 111",
  ["9"]="111 101 111 001 110",
  ["."]="0 0 0 0 1", [","]="0 0 0 1 1", ["'"]="1 1 0 0 0", ["!"]="1 1 1 0 1",
  [":"]="0 1 0 1 0", ["-"]="000 000 111 000 000", ["+"]="000 010 111 010 000",
  ["/"]="001 001 010 100 100", ["("]="01 10 10 10 01", [")"]="10 01 01 01 10",
  ["%"]="101 001 010 100 101", ["&"]="0110 1001 0110 1010 0101",
  ["$"]="011 110 010 011 110",
}

-- Normalize both sources into { rows = {"0101", ...}, w = width }
local function buildTitleFont()
  local g = {}
  for ch, rows in pairs(TITLE_SRC) do
    local lo, hi = 6, 0
    for _, v in ipairs(rows) do
      for col = 1, 5 do
        if math.floor(v / 2 ^ (5 - col)) % 2 == 1 then
          if col < lo then lo = col end
          if col > hi then hi = col end
        end
      end
    end
    if hi > 0 then
      local out = {}
      for r, v in ipairs(rows) do
        local s = ""
        for col = lo, hi do
          s = s .. ((math.floor(v / 2 ^ (5 - col)) % 2 == 1) and "1" or "0")
        end
        out[r] = s
      end
      g[ch] = { rows = out, w = hi - lo + 1 }
    end
  end
  return { glyphs = g, height = 7, space = 3 }
end

local function buildItemFont()
  local g = {}
  for ch, src in pairs(ITEM_SRC) do
    local rows = {}
    for r in src:gmatch("%S+") do rows[#rows + 1] = r end
    g[ch] = { rows = rows, w = #rows[1] }
  end
  return { glyphs = g, height = 5, space = 2, upper = true }
end

local FONT_TITLE = buildTitleFont()
local FONT_ITEM  = buildItemFont()

local function findGlyph(font, ch)
  return font.glyphs[ch] or font.glyphs[ch:upper()]
end

local function textWidth(font, str, scale)
  scale = scale or 1
  if font.upper then str = str:upper() end
  local w = 0
  for i = 1, #str do
    local g = findGlyph(font, str:sub(i, i))
    w = w + ((g and g.w or font.space) + 1) * scale
  end
  return math.max(0, w - scale)
end

-- Draw text at sub-pixel (x, y); returns the width in sub-pixels
local function drawText(font, str, x, y, c, scale)
  scale = scale or 1
  if font.upper then str = str:upper() end
  local cx = x
  for i = 1, #str do
    local g = findGlyph(font, str:sub(i, i))
    if g then
      for r = 1, #g.rows do
        local row = g.rows[r]
        for k = 1, g.w do
          if row:sub(k, k) == "1" then
            fillPx(cx + (k - 1) * scale, y + (r - 1) * scale, scale, scale, c)
          end
        end
      end
      cx = cx + (g.w + 1) * scale
    else
      cx = cx + (font.space + 1) * scale
    end
  end
  return math.max(0, cx - x - scale)
end

-- Shorten a string until it fits in maxW sub-pixels
local function fitFont(font, str, maxW, scale)
  if textWidth(font, str, scale) <= maxW then return str end
  while #str > 0 and textWidth(font, str .. "..", scale) > maxW do
    str = str:sub(1, -2)
  end
  return str .. ".."
end

---------------------------------------------------------------------------
-- Formatting helpers
---------------------------------------------------------------------------
local function fit(str, w)
  if w <= 0 then return "" end
  if #str <= w then return str end
  if w <= 2 then return str:sub(1, w) end
  return str:sub(1, w - 2) .. ".."
end

---------------------------------------------------------------------------
-- Layout
--
-- All sizes are worked out from the monitor size and the menu, so the board
-- fits any monitor:
--   * a chrome tier decides header/footer size (smaller on low monitors),
--   * the item text scale `k` (1..MAX_SCALE) is the largest at which every
--     item fits on one page without losing a column ("balanced"),
--   * when not all sections fit side by side, they are split into groups of
--     columns that rotate like item pages.
---------------------------------------------------------------------------
local MARGIN, GAP = 3, 4   -- outer margin and gap between columns (cells)
local MAX_SCALE   = 4      -- largest item text scale

-- Rows (cells) for one line of item text at scale k: 1x 2, 2x 4, 3x 5, 4x 7
local function itemRowsFor(k) return math.ceil(FONT_ITEM.height * k / 3) end
-- Rows of the red section title bar for title scale ts: 1x 3, 2x 6
local function barRowsFor(ts) return math.ceil((FONT_TITLE.height * ts + 2) / 3) end

-- From 2x on, the currency is drawn in the item font (if it has glyphs for it)
local function currencyInFont(k)
  if k < 2 then return false end
  for i = 1, #M.currency do
    if not findGlyph(FONT_ITEM, M.currency:sub(i, i)) then return false end
  end
  return true
end

-- Width in cells of the currency part in front of a price
local function currencyCells(k)
  if currencyInFont(k) then
    return math.ceil((textWidth(FONT_ITEM, M.currency, k - 1) + k) / 2)
  end
  return #M.currency
end

local function numberCells(value, k)
  return math.ceil(textWidth(FONT_ITEM, string.format("%.2f", value), k) / 2)
end

-- Header/footer variants, tried in order: the first one where at least one
-- 1x item fits under a section head is used
local TIERS = {
  { footer = true,  space = true,  logo = true  },             -- full
  { footer = true,  space = false, logo = true,  header = 4 }, -- compact
  { footer = false, space = false, logo = false, header = 3 }, -- minimal
  { footer = false, space = false, logo = false, header = 0 }, -- bare
}

local layoutKey, layoutCache

local function computeLayout()
  local key = COLS .. "x" .. ROWS .. ":" .. menuVersion
  if key == layoutKey then return layoutCache end

  local sections = M.sections or {}
  local n = #sections
  local maxItems, maxPrice = 0, 0
  for _, s in ipairs(sections) do
    local items = s.items or {}
    maxItems = math.max(maxItems, #items)
    for _, it in ipairs(items) do maxPrice = math.max(maxPrice, it.price or 0) end
  end

  -- Chrome tier
  local L
  for _, tier in ipairs(TIERS) do
    local headerRows = tier.header
      or math.max(6, math.min(12, math.floor(ROWS * 0.18)))
    L = {
      headerRows = headerRows,
      logo       = tier.logo,
      footer     = tier.footer,
      space      = tier.space,
      top        = headerRows > 0 and headerRows + 2 or 2,
      -- Without a footer, the last row is kept free for the group dots
      maxRow     = tier.footer and ROWS - 3 or ROWS - 2,
    }
    local headRows = barRowsFor(1) + 1 + (tier.space and 1 or 0)
    if L.maxRow - (L.top + headRows) + 1 >= itemRowsFor(1) then break end
  end

  -- Item scale and columns
  local usable = COLS - 2 * MARGIN
  local function fitFor(k)
    local ts = k >= 3 and 2 or 1
    local headRows = barRowsFor(ts) + 1 + (L.space and 1 or 0)
    local itemRows = itemRowsFor(k)
    local avail = L.maxRow - (L.top + headRows) + 1
    local minW = 4 + numberCells(maxPrice, k) + currencyCells(k)
      + math.ceil(textWidth(FONT_ITEM, "ABCDEFGH", k) / 2)
    return {
      k = k, ts = ts, headRows = headRows, itemRows = itemRows,
      perPage = math.max(0, math.floor((avail + 1) / (itemRows + 1))),
      cols = math.max(1, math.min(n, math.floor((usable + GAP) / (minW + GAP)))),
    }
  end

  local chosen = fitFor(1)
  for k = MAX_SCALE, 2, -1 do
    local f = fitFor(k)
    if f.cols == chosen.cols and f.perPage >= math.max(1, maxItems) then
      chosen = f
      break
    end
  end
  for field, v in pairs(chosen) do L[field] = v end
  L.perPage = math.max(1, L.perPage)
  L.colW = math.floor((usable - GAP * (L.cols - 1)) / L.cols)

  -- Section groups; each is shown long enough for all its item pages
  L.groups, L.cycle = {}, 0
  for i = 1, n, L.cols do
    local g = { sections = {}, duration = M.rotateSeconds }
    for j = i, math.min(i + L.cols - 1, n) do
      local s = sections[j]
      g.sections[#g.sections + 1] = s
      local pages = math.max(1, math.ceil(#(s.items or {}) / L.perPage))
      g.duration = math.max(g.duration, pages * M.rotateSeconds)
    end
    L.groups[#L.groups + 1] = g
    L.cycle = L.cycle + g.duration
  end

  layoutKey, layoutCache = key, L
  return L
end

---------------------------------------------------------------------------
-- Menu items: one line of large text at scale k, 1 blank row between.
--   ITEM NAME [NEW] . . . . . . $4.99
---------------------------------------------------------------------------

-- Large price, right-aligned so its last cell is `rightCol`. At 1x the
-- currency symbol is drawn small, superscript-style.
-- Returns the column where the price starts.
local function drawPriceRight(value, rightCol, row, k)
  local num = string.format("%.2f", value)
  local numCol = rightCol - numberCells(value, k) + 1
  local curCol = numCol - currencyCells(k)
  if currencyInFont(k) then
    drawText(FONT_ITEM, M.currency, cellX(curCol), cellY(row), C_GOLD, k - 1)
  else
    text(curCol, row, M.currency, C_GOLD)
  end
  drawText(FONT_ITEM, num, cellX(numCol), cellY(row), C_GOLD, k)
  return curCol
end

local function drawItem(item, x, w, row, k)
  local y0 = cellY(row)
  local left = cellX(x)

  local curCol = drawPriceRight(item.price or 0, x + w - 1, row, k)

  -- Badge: red box around the text (2px left/right, 1px above/below)
  local tag = item.tag
  local badgeW = tag and (textWidth(FONT_ITEM, tag, k) + 4) or 0

  local nameMax = (curCol - 2 - x) * 2 - (tag and (badgeW + 4) or 0)
  local name = fitFont(FONT_ITEM, item.name or "?", nameMax, k)
  local after = left + drawText(FONT_ITEM, name, left, y0, C_TEXT, k)

  if tag then
    local bx = cellX(math.ceil((after - 1) / 2) + 2)
    fillPx(bx, y0 - 1, badgeW, FONT_ITEM.height * k + 2, C_BRAND)
    drawText(FONT_ITEM, tag, bx + 2, y0, C_TEXT, k)
    after = bx + badgeW
  end

  -- Dot leaders on the text baseline (dots grow with the text)
  local d = math.ceil(k / 2)
  local base = y0 + FONT_ITEM.height * k - d
  for px = after + 3 * d, cellX(curCol) - 3 * d, 3 * d do
    fillPx(px, base, d, d, C_LINE)
  end
end

-- Split items into evenly filled pages that fit in `avail` rows
local function paginate(items, avail, itemRows)
  local perPage = math.max(1, math.floor((avail + 1) / (itemRows + 1)))
  local nPages = math.ceil(#items / perPage)
  if nPages == 0 then return {} end
  local per = math.ceil(#items / nPages)
  local pages = {}
  for i = 1, #items, per do
    local page = {}
    for j = i, math.min(i + per - 1, #items) do page[#page + 1] = items[j] end
    pages[#pages + 1] = page
  end
  return pages
end

---------------------------------------------------------------------------
-- Board sections
---------------------------------------------------------------------------
local function drawHeader(L)
  if L.headerRows == 0 then return end
  local hp = L.headerRows * 3
  fillPx(2, 2, PW - 2, hp, C_BRAND)             -- red band (y 2 .. hp)
  fillPx(2, hp + 1, PW - 2, 1, C_GOLD)          -- thin gold rule

  -- Area for logo + title
  local logoX, areaY, areaH, titleX = 5, 4, hp - 4, 5
  if L.logo then
    titleX = logoX + math.floor(areaH * LOGO_ASPECT + 0.5) + 5
  else
    areaY, areaH = 2, hp - 1
  end

  -- Subtitle lines that fit right of a title ending at sub-pixel `titleEnd`
  local lines = L.logo and (M.subtitle or {}) or {}
  local maxLines = math.min(#lines, L.headerRows - 2)
  local function linesFit(titleEnd)
    local endCol = math.ceil(titleEnd / 2)
    local count = 0
    for i = 1, maxLines do
      if COLS - 2 - #lines[i] < endCol + 3 then break end
      count = i
    end
    return count
  end

  -- Largest title scale that fits the band, preferring one that leaves room
  -- for all subtitle lines
  local title, scale, nLines, fallback = M.title, nil, 0, nil
  for s = math.max(1, math.floor(areaH / FONT_TITLE.height)), 1, -1 do
    local tw = textWidth(FONT_TITLE, title, s)
    if titleX + tw <= PW - 4 then
      local nl = linesFit(titleX + tw)
      fallback = fallback or { s, nl }
      if nl == maxLines then scale, nLines = s, nl; break end
    end
  end
  if not scale then
    if fallback then
      scale, nLines = fallback[1], fallback[2]
    else
      scale = 1
      title = fitFont(FONT_TITLE, title, PW - 4 - titleX, 1)
    end
  end

  if L.logo then drawLogo(logoX, areaY, areaH, C_GOLD) end
  local titleY = areaY + math.floor((areaH - FONT_TITLE.height * scale) / 2)
  drawText(FONT_TITLE, title, titleX, titleY, C_TEXT, scale)

  -- Subtitle lines, right-aligned and vertically centered in the band
  local first = math.floor((L.headerRows - nLines) / 2) + 1
  for i = 1, nLines do
    local line = lines[i]
    text(COLS - 2 - #line, first + i - 1, line, i == 1 and C_GOLD or C_TEXT)
  end
end

-- `reserve`: cells kept free at the right end (for the group dots)
local function drawFooter(reserve)
  -- Red band 2px above and 2px below the text row, so the text is centered
  -- (the bottom stops 1px above the screen edge)
  local row = ROWS - 1
  fillPx(2, cellY(row) - 2, PW - 2, 7, C_BRAND)
  local msg = fit(M.footer or "", COLS - 6 - reserve)
  text(math.floor((COLS - reserve - #msg) / 2) + 1, row, msg, C_GOLD)
end

-- Section block (rows relative to L.top):
--   red title bar (3 rows at title scale 1, 6 at 2)
--   1 row with the progress line (1px below the bar)
--   1 spacing row (only in the full tier)
--   items
local function drawSection(section, x, w, L, t)
  local top, barRows = L.top, barRowsFor(L.ts)
  fillCells(x, top, w, barRows, C_BRAND)
  local bx, by = cellX(x), cellY(top)

  local itemsTop = top + L.headRows
  local pages = paginate(section.items or {}, L.maxRow - itemsTop + 1, L.itemRows)
  local nPages = #pages

  -- Title in the large font, shortened to leave room for the page dots
  local dotsW = nPages > 1 and (nPages * 2 + 1) * 2 or 0
  local title = fitFont(FONT_TITLE, section.title or "", w * 2 - 8 - dotsW, L.ts)
  local ty = by + math.floor((barRows * 3 - FONT_TITLE.height * L.ts) / 2)
  drawText(FONT_TITLE, title, bx + 4, ty, C_GOLD, L.ts)

  if nPages == 0 then return end

  local page, progress = 1, 1
  if nPages > 1 then
    local cycle = t / M.rotateSeconds
    page = math.floor(cycle) % nPages + 1
    progress = cycle - math.floor(cycle)
  end

  -- Line under the title bar, 1px below it: full gold for static sections,
  -- a gold progress bar on a gray track for rotating ones
  local lineY = by + barRows * 3 + 1
  if nPages > 1 then fillPx(bx, lineY, w * 2, 1, C_LINE) end
  fillPx(bx, lineY, math.floor(w * progress + 0.5) * 2, 1, C_GOLD) -- whole cells

  -- Page dots in the title bar
  if nPages > 1 then
    local dotCol = x + w - 1 - nPages * 2
    local dotRow = top + math.floor((barRows - 1) / 2)
    for p = 1, nPages do
      text(dotCol + (p - 1) * 2, dotRow, "\7", p == page and C_GOLD or C_MUTED)
    end
  end

  for i, item in ipairs(pages[page]) do
    drawItem(item, x + 1, w - 2, itemsTop + (i - 1) * (L.itemRows + 1), L.k)
  end
end

---------------------------------------------------------------------------
-- Main
---------------------------------------------------------------------------
local function setup()
  mon.setTextScale(0.5)
  for slot, rgb in pairs(CONFIG.palette) do mon.setPaletteColor(slot, rgb) end
  mon.setBackgroundColor(C_BOARD)
  mon.clear()
end

-- Closed screen: gold logo + white title centered, message below
local function renderClosed()
  newCanvas(C_BOARD)

  local title = M.title
  local msg = M.closedText or "Closed"
  local sub = M.closedSubtext or ""
  local subH = sub ~= "" and 8 or 0        -- spacing + one text row

  -- Largest title scale where logo + title fit the width, and the whole
  -- block (logo/title, gap, 1x message, subtext) fits the height
  local scale, logoW, gap, titleW
  for s = 10, 1, -1 do
    scale = s
    logoW = math.floor(FONT_TITLE.height * s * LOGO_ASPECT + 0.5)
    gap = 3 * s
    titleW = textWidth(FONT_TITLE, title, s)
    if logoW + gap + titleW <= PW - 8
        and FONT_TITLE.height * s + 8 + FONT_ITEM.height + subH <= PH - 4 then
      break
    end
  end
  if logoW + gap + titleW > PW - 8 then
    title = fitFont(FONT_TITLE, title, PW - 8 - logoW - gap, 1)
    titleW = textWidth(FONT_TITLE, title, 1)
  end
  local logoH = FONT_TITLE.height * scale

  -- Largest message scale (at most about half the title scale) that fits
  local msgScale = 1
  for m = math.min(4, math.ceil(scale / 2)), 1, -1 do
    msgScale = m
    if textWidth(FONT_ITEM, msg, m) <= PW - 8
        and logoH + 8 + FONT_ITEM.height * m + subH <= PH - 4 then
      break
    end
  end
  if textWidth(FONT_ITEM, msg, msgScale) > PW - 8 then
    msg = fitFont(FONT_ITEM, msg, PW - 8, msgScale)
  end
  local msgH = FONT_ITEM.height * msgScale

  -- Vertical stack: logo/title, 8px gap, message, 5px gap, 1 text row
  local blockH = logoH + 8 + msgH + subH
  local y = math.floor((PH - blockH) / 2) + 1

  local x = math.floor((PW - (logoW + gap + titleW)) / 2) + 1
  drawLogo(x, y, logoH, C_GOLD)
  drawText(FONT_TITLE, title, x + logoW + gap, y, C_TEXT, scale)

  local msgY = y + logoH + 8
  local msgW = textWidth(FONT_ITEM, msg, msgScale)
  drawText(FONT_ITEM, msg, math.floor((PW - msgW) / 2) + 1, msgY, C_TEXT, msgScale)

  if sub ~= "" then
    -- First full text row below the message (plus spacing)
    sub = fit(sub, COLS - 4)
    local row = math.ceil((msgY + msgH - 1 + 5) / 3) + 1
    text(math.floor((COLS - #sub) / 2) + 1, row, sub, C_MUTED)
  end

  flush()
end

local function isClosed()
  return M.closed == true or redstone.getInput(CONFIG.closedSide)
end

local function renderMenu(t)
  newCanvas(C_BOARD)
  local L = computeLayout()
  local nGroups = #L.groups

  drawHeader(L)
  if L.footer then drawFooter(nGroups > 1 and nGroups * 2 + 1 or 0) end
  if nGroups == 0 then flush(); return end

  -- Current section group, and the time since it appeared
  local g, lt = 1, t
  if nGroups > 1 then
    lt = t % L.cycle
    g = nGroups
    for i, grp in ipairs(L.groups) do
      if lt < grp.duration then g = i; break end
      lt = lt - grp.duration
    end
    -- Group dots at the right end of the bottom row
    for i = 1, nGroups do
      text(COLS - 1 - 2 * (nGroups - i + 1), ROWS - 1, "\7", i == g and C_GOLD or C_MUTED)
    end
  end

  -- The group's columns, centered
  local secs = L.groups[g].sections
  local m = #secs
  local x0 = math.floor((COLS - (m * L.colW + (m - 1) * GAP)) / 2) + 1
  local itemsTop = L.top + L.headRows

  for i, section in ipairs(secs) do
    local x = x0 + (i - 1) * (L.colW + GAP)
    drawSection(section, x, L.colW, L, lt)

    -- Thin vertical divider in the middle of the gap
    if i < m then
      local dx = (x + L.colW + GAP / 2 - 1) * 2
      fillPx(dx, cellY(itemsTop), 1, (L.maxRow - itemsTop + 1) * 3 - 1, C_LINE)
    end
  end

  flush()
end

local STEP = 0.5   -- seconds between frames (progress bar animation)
local t = 0
local shownClosed = nil  -- which screen is currently drawn

-- Draw the right screen. The closed screen is static, so it is only drawn
-- when needed (`force`) or when switching to it.
local function render(force)
  local closed = isClosed()
  if closed then
    if force or shownClosed ~= true then renderClosed() end
  else
    renderMenu(t)
  end
  shownClosed = closed
end

---------------------------------------------------------------------------
-- Controller connection: every message is signed with this display's key
-- (see mcsecure.lua). Anything not signed by the paired controller is
-- ignored.
---------------------------------------------------------------------------
local lastSeq = 0     -- highest message number accepted from the controller
local updater         -- mcupdate client, or nil
local confirmed = false

local function sendSigned(msg)
  if KEY and modemName then
    rednet.send(CONTROLLER, sec.seal(KEY, NAME, "d2c", msg), PROTOCOL)
    return true
  end
  return false
end

local function sendHello()
  sendSigned({ type = "hello", ver = updater and updater.version, bad = updater and updater.bad })
end

-- A downloaded update replaces the files and restarts the computer
local function applyUpdate()
  term.setBackgroundColor(colors.black)
  term.clear()
  term.setCursorPos(1, 1)
  print("Installing an update from the controller...")
  updater.apply()
end

local function printStatus()
  term.setBackgroundColor(colors.black)
  term.setTextColor(colors.white)
  term.clear()
  term.setCursorPos(1, 1)
  if PAIR then
    print("Menu board '" .. NAME .. "' on monitor (" .. SIDE .. ").")
    print("Paired with controller #" .. CONTROLLER .. ".")
  else
    print("Not paired. On the controller choose '+ Pair',")
    print("then put the pairing disk into a disk drive")
    print("attached to this computer.")
  end
  if not modemName then printError("No ender modem attached - not updating.") end
  print("Redstone on '" .. CONFIG.closedSide .. "' shows the closed screen.")
  print("Ctrl+T asks for the admin password to stop.")
end

-- Ctrl+T: stopping needs the admin password once the display is paired
local failDelay = 2
local function allowStop()
  if not (PAIR and PAIR.admin) then return true end
  print()
  write("Admin password: ")
  local pw = read("*")
  print("Checking...")
  if sec.checkPassword(PAIR.admin, pw) then return true end
  print("Wrong password. Wait " .. failDelay .. " s.")
  sleep(failDelay)
  failDelay = math.min(60, failDelay * 2)
  return false
end

-- Wait until a usable monitor is attached. Unpaired displays just stop.
-- Returns false when the user stopped the program (with the password).
local function waitForMonitor()
  while true do
    local problem = findMonitor()
    if not problem then return true end
    if not PAIR then fail(problem) end
    printStatus()
    printError(problem)
    print("Waiting for it to be attached...")
    local ev = os.pullEventRaw()
    if ev == "terminate" and allowStop() then return false end
  end
end

local function run()
  if not loadPairing() then importPairingDisk() end
  openModem()
  if upd then
    local ok, u = pcall(upd.client, { sec = sec, kind = "display", dir = DIR, send = sendSigned })
    if ok then updater = u end
  end
  if PAIR then
    setMenu(loadCache())
    if not MENU then
      M = infoMenu("Waiting for controller", "Display: " .. NAME)
    end
  end
  if not waitForMonitor() then return "stopped" end
  setup()
  render(true)
  printStatus()
  sendHello()

  local timer = os.startTimer(STEP)
  local heartbeat = os.startTimer(HEARTBEAT)
  while true do
    local ev, a, b, c = os.pullEventRaw()
    if ev == "terminate" then
      if allowStop() then return "stopped" end
      printStatus()
      -- The password check swallowed our timers: start them again
      timer = os.startTimer(STEP)
      heartbeat = os.startTimer(HEARTBEAT)
      if updater then updater.resume() end
    elseif ev == "timer" and updater and updater.onTimer(a) then
      -- an update chunk did not arrive: retried or given up
    elseif ev == "timer" and a == timer then
      t = t + STEP
      render(false)
      timer = os.startTimer(STEP)
    elseif ev == "timer" and a == heartbeat then
      sendHello()
      heartbeat = os.startTimer(HEARTBEAT)
    elseif ev == "peripheral" then
      -- A modem (or the monitor) came back
      if not modemName and openModem() then
        printStatus()
        sendHello()
      end
      if a == SIDE and not findMonitor() then
        setup()
        render(true)
      end
    elseif ev == "peripheral_detach" then
      if a == modemName then
        modemName = nil
        printStatus()
      end
      if a == SIDE then
        if not waitForMonitor() then return "stopped" end
        setup()
        render(true)
        printStatus()
        timer = os.startTimer(STEP)
        heartbeat = os.startTimer(HEARTBEAT)
      end
    elseif ev == "disk" and not PAIR then
      if importPairingDisk() then
        M = infoMenu("Waiting for controller", "Display: " .. NAME)
        menuVersion = menuVersion + 1
        printStatus()
        print("Paired. The key was removed from the disk; take it out.")
        sendHello()
        render(true)
      end
    elseif ev == "rednet_message" and c == PROTOCOL and KEY and a == CONTROLLER
        and type(b) == "table" and b.name == NAME then
      local msg = sec.open(KEY, b, "c2d", lastSeq)
      if msg then
        lastSeq = msg.seq
        -- A signed message got through: this version works (keep it)
        if updater and not confirmed then updater.confirm(); confirmed = true end
        if updater and updater.handle(msg) then
          if updater.state == "ready" then applyUpdate() end
        elseif msg.type == "state" then
          -- Keep the admin password hash current (for Ctrl+T)
          local admin = msg.admin
          if type(admin) == "table" and (not PAIR.admin or PAIR.admin.hash ~= admin.hash) then
            PAIR.admin = admin
            writeTable(KEY_FILE, PAIR)
          end
          if setMenu(msg.menu) then
            saveCache()
            render(true)
          end
        elseif msg.type == "hello_request" then
          sendHello()
        end
      end
    elseif ev == "redstone" then
      render(false)
    elseif ev == "monitor_touch" and a == SIDE then
      -- Skip to the next page
      t = (math.floor(t / M.rotateSeconds) + 1) * M.rotateSeconds
      render(false)
    elseif ev == "monitor_resize" and a == SIDE then
      setup()
      render(true)
    end
  end
end

-- Everything runs inside pcall: a paired display restarts on any error
-- instead of ending in an unlocked shell
local ok, err = pcall(run)
if not ok then fail("mcdisplay crashed: " .. tostring(err)) end
os.pullEvent = oldPullEvent
printStatus()
print("Display stopped.")
