-- mcmenu.lua
-- Shared by mccontrol.lua (control computer) and mcpocket.lua (pocket remote):
--   * data helpers and the starting menu,
--   * ACTIONS: the only functions that change the data. They check their
--     arguments and use IDs, never list positions, so a change sent from a
--     pocket stays correct even if the list changed in between,
--   * the menu editor UI, which adapts to the terminal size (51x19 computer,
--     26x20 pocket).
--
-- The UI works on a "store":
--   store.getDb()          data to show (nil while not loaded yet)
--   store.run(action, a)   -> ok, err, info   apply an action (locally or
--                          remotely; info = order number for placeOrder)
--   store.isOnline(name)   display seen recently
--   store.isPaired(name)   display has a key
--   store.getOrders()      optional: { open, history, dayCount, dayRevenue }
--                          (order actions placeOrder/finishOrder/clearHistory/
--                          resetOrders/setOrderStatus
--                          go through store.run)

local M = {}

---------------------------------------------------------------------------
-- Data helpers
---------------------------------------------------------------------------
function M.findSection(db, sid)
  for i, s in ipairs(db.sections) do
    if s.id == sid then return s, i end
  end
end

function M.findItem(s, iid)
  if not s then return nil end
  for i, it in ipairs(s.items) do
    if it.id == iid then return it, i end
  end
end

local function indexOf(list, v)
  for i, x in ipairs(list) do if x == v then return i end end
end
M.indexOf = indexOf

function M.sortedKeys(t)
  local keys = {}
  for k in pairs(t or {}) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end

function M.newId(db, prefix)
  db.nextId = (db.nextId or 0) + 1
  return prefix .. db.nextId
end

-- kind: "display" (menu board, the default), "terminal" (order kiosk),
-- "status" (order status board) or "kitchen" (kitchen display); the last two
-- show orders, not the menu
-- New boards and terminals follow the shared product selection (db.shared);
-- their own sections/hidden are only used once they get `own = true`
function M.newDisplay(db, kind)
  kind = kind or "display"
  return { closed = false, sections = {}, hidden = {}, kind = kind }
end

function M.isTerminal(d) return d ~= nil and d.kind == "terminal" end
function M.isStatusBoard(d) return d ~= nil and d.kind == "status" end
function M.isKitchen(d) return d ~= nil and d.kind == "kitchen" end
-- Menu boards and terminals show (part of) the menu; the others show orders
function M.showsMenu(d) return d ~= nil and not M.isStatusBoard(d) and not M.isKitchen(d) end

-- Order status: "open" (received) -> "preparing" -> "ready"
M.ORDER_STATUS = { open = "RECEIVED", preparing = "PREPARING", ready = "READY" }
M.NEXT_STATUS  = { open = "preparing", preparing = "ready" }

-- Currency "diamond": stored as character 4, which the ComputerCraft font
-- draws as a diamond; the menu board and kiosk draw it in light blue
M.DIAMOND = "\4"

function M.money(db, v)
  return db.global.currency .. string.format("%.2f", v or 0)
end

-- Starting data (the menu that used to be hard-coded in mcdisplay.lua)
function M.seed()
  local db = {
    nextId = 0,
    global = {
      title         = "McDonald's",
      subtitle      = { "Fresh food, served fast", "Open daily  6:00 - 23:00" },
      footer        = "Prices include tax   \183   Ask about our meal deals   \183   Thank you for visiting!",
      currency      = "$",
      rotateSeconds = 8,
      closedText    = "Sorry, we're closed",
      closedSubtext = "Please come back soon!",
    },
    sections = {},
    displays = {},
    remotes  = {},
  }
  local src = {
    { "BURGERS", { { "Hamburger", 2.49 }, { "Cheeseburger", 2.99 }, { "Veggie Burger", 3.99 } } },
    { "FRIES & SIDES", { { "Fries", 2.29 }, { "4x Chicken Nuggets", 2.99 }, { "8x Chicken Nuggets", 4.99 } } },
    { "DRINKS", { { "Water", 1.29 }, { "Lemonade", 1.99 }, { "Cola", 1.99 } } },
  }
  for _, s in ipairs(src) do
    local items = {}
    for _, it in ipairs(s[2]) do
      items[#items + 1] = { id = M.newId(db, "i"), name = it[1], price = it[2], soldOut = false }
    end
    db.sections[#db.sections + 1] = { id = M.newId(db, "s"), title = s[1], items = items }
  end
  return db
end

-- What a board or terminal shows: its own selection (d.own), or the shared
-- one that all others follow. Both are { sections = {sid...}, hidden = {iid=true} }.
function M.layoutOf(db, d)
  if d.own then return d end
  return db.shared or { sections = {}, hidden = {} }
end

-- One-time switch to the shared selection (databases from before it):
-- taken from the first menu board, else the first terminal, else every
-- section; every device then follows it. Returns true when it changed db.
function M.migrate(db)
  if type(db.shared) == "table" and type(db.shared.sections) == "table"
      and type(db.shared.hidden) == "table" then
    return false
  end
  local from
  for _, kind in ipairs({ "display", "terminal" }) do
    for _, name in ipairs(M.sortedKeys(db.displays)) do
      local d = db.displays[name]
      if not from and (d.kind or "display") == kind and type(d.sections) == "table" then from = d end
    end
  end
  local shared = { sections = {}, hidden = {} }
  if from then
    for _, sid in ipairs(from.sections) do
      if M.findSection(db, sid) then shared.sections[#shared.sections + 1] = sid end
    end
    for iid, v in pairs(type(from.hidden) == "table" and from.hidden or {}) do shared.hidden[iid] = v end
  else
    for _, s in ipairs(db.sections) do shared.sections[#shared.sections + 1] = s.id end
  end
  db.shared = shared
  for _, d in pairs(db.displays) do
    d.own = nil
    d.sections, d.hidden = d.sections or {}, d.hidden or {}
  end
  return true
end

-- The ready-to-draw menu for one display
function M.resolve(db, d)
  local g = db.global
  local menu = {
    title = g.title, subtitle = { table.unpack(g.subtitle) },
    footer = d.footer or g.footer, currency = g.currency,
    rotateSeconds = g.rotateSeconds, closed = d.closed,
    closedText = g.closedText, closedSubtext = g.closedSubtext,
    sections = {},
  }
  local L = M.layoutOf(db, d)
  for _, sid in ipairs(L.sections) do
    local s = M.findSection(db, sid)
    if s then
      local items = {}
      for _, it in ipairs(s.items) do
        if not L.hidden[it.id] then
          -- Sold out items stay on the menu (crossed out, "SOLD OUT")
          items[#items + 1] = { id = it.id, name = it.name, price = it.price, tag = it.tag,
            soldOut = it.soldOut or nil }
        end
      end
      -- A section whose items are all hidden is left out
      if #items > 0 then
        menu.sections[#menu.sections + 1] = { title = s.title, items = items }
      end
    end
  end
  return menu
end

---------------------------------------------------------------------------
-- Actions
--
-- Each is `function(db, args) -> true, target | false, reason`, where
-- target is the display name to update, "all", or "none".
---------------------------------------------------------------------------
local function isText(v, max, allowEmpty)
  return type(v) == "string" and #v <= max and (allowEmpty or v ~= "")
    and not v:find("%c")
end

local function isNumber(v, lo, hi)
  return type(v) == "number" and v == v and v >= lo and v <= hi
end

local function isDelta(v) return v == 1 or v == -1 end

local function swap(list, i, delta)
  local j = i + delta
  if list[i] ~= nil and list[j] ~= nil then list[i], list[j] = list[j], list[i] end
end

local function roundPrice(v) return math.floor(v * 100 + 0.5) / 100 end

local function getDisplay(db, name)
  local d = type(name) == "string" and db.displays[name]
  if not d then return nil, "Display no longer exists" end
  return d
end

-- Limits that keep the database and every message to the devices small
M.MAX_SECTIONS = 20
M.MAX_ITEMS    = 40

local A = {}
M.actions = A

-- Pocket permissions. Each action needs one; the controller enforces them,
-- the pocket UI only hides what it may not do.
M.PERMS = { "orders", "open", "catalog", "setup", "quit" }
M.PERM_LABEL = {
  orders  = "Orders",        -- take orders, change their status
  open    = "Open / Close",  -- open and close boards, terminals, kitchens
  catalog = "Catalog",       -- items, prices, sold out, what boards show
  setup   = "Setup",         -- texts, footers, forget devices, reset orders
  quit    = "Quit to shell", -- leave the pocket program (still needs the password)
}
M.PERM_HELP = {
  orders  = "take orders, change their status",
  open    = "open and close boards",
  catalog = "items, prices, sold out, what shows",
  setup   = "texts, footers, forget, reset orders",
  quit    = "leave the program (with password)",
}
M.ACTION_PERM = {
  placeOrder = "orders", finishOrder = "orders", setOrderStatus = "orders",
  clearHistory = "orders",
  setClosed = "open", setAllClosed = "open",
  addSection = "catalog", renameSection = "catalog", moveSection = "catalog",
  deleteSection = "catalog", addItem = "catalog", setItem = "catalog",
  moveItem = "catalog", deleteItem = "catalog",
  showSection = "catalog", moveDisplaySection = "catalog", setHidden = "catalog",
  setOwnLayout = "catalog",
  setGlobal = "setup", setSubtitle = "setup", setFooter = "setup", forget = "setup",
  resetOrders = "setup",
}

-- `perms` nil = everything (the controller, and pockets paired before
-- permissions existed). Unknown actions are never allowed with perms.
function M.allowed(perms, action)
  if perms == nil then return true end
  local p = M.ACTION_PERM[action]
  return p ~= nil and type(perms) == "table" and perms[p] == true
end

function A.setClosed(db, a)
  local d, err = getDisplay(db, a.name)
  if not d then return false, err end
  if type(a.closed) ~= "boolean" then return false, "Bad value" end
  d.closed = a.closed
  return true, a.name
end

function A.setAllClosed(db, a)
  if type(a.closed) ~= "boolean" then return false, "Bad value" end
  for _, d in pairs(db.displays) do d.closed = a.closed end
  return true, "all"
end

function A.setFooter(db, a)
  local d, err = getDisplay(db, a.name)
  if not d then return false, err end
  if not isText(a.footer, 200, true) then return false, "Bad footer" end
  d.footer = a.footer ~= "" and a.footer or nil
  return true, a.name
end

function A.forget(db, a)
  local d, err = getDisplay(db, a.name)
  if not d then return false, err end
  db.displays[a.name] = nil
  return true, "none"
end

-- Which product selection an action changes: the shared one ({shared=true},
-- every board/terminal following it updates) or a device's own
local function layoutTarget(db, a)
  if a.shared == true then
    if type(db.shared) ~= "table" then return nil, "No shared selection" end
    return db.shared, "all"
  end
  local d, err = getDisplay(db, a.name)
  if not d then return nil, err end
  if not M.showsMenu(d) then return nil, "It shows orders, not products" end
  if not d.own then return nil, "It uses the shared selection" end
  return d, a.name
end

-- A board or terminal: own selection (a copy of the shared one to start
-- from) or back to the shared one
function A.setOwnLayout(db, a)
  local d, err = getDisplay(db, a.name)
  if not d then return false, err end
  if not M.showsMenu(d) or type(a.own) ~= "boolean" then return false, "Bad value" end
  if a.own and not d.own then
    local L = M.layoutOf(db, d)
    d.sections, d.hidden = {}, {}
    for i, sid in ipairs(L.sections) do d.sections[i] = sid end
    for iid, v in pairs(L.hidden) do d.hidden[iid] = v end
  end
  d.own = a.own or nil
  return true, a.name
end

function A.showSection(db, a)
  local d, t = layoutTarget(db, a)
  if not d then return false, t end
  if not M.findSection(db, a.sid) then return false, "Section no longer exists" end
  local i = indexOf(d.sections, a.sid)
  if a.show == true and not i then
    d.sections[#d.sections + 1] = a.sid
  elseif a.show == false and i then
    table.remove(d.sections, i)
  end
  return true, t
end

function A.moveDisplaySection(db, a)
  local d, t = layoutTarget(db, a)
  if not d then return false, t end
  local i = indexOf(d.sections, a.sid)
  if not i or not isDelta(a.delta) then return false, "Section is not shown" end
  swap(d.sections, i, a.delta)
  return true, t
end

function A.setHidden(db, a)
  local d, t = layoutTarget(db, a)
  if not d then return false, t end
  if type(a.iid) ~= "string" or type(a.hidden) ~= "boolean" then return false, "Bad value" end
  local exists = false
  for _, s in ipairs(db.sections) do
    if M.findItem(s, a.iid) then exists = true; break end
  end
  -- Unhiding a removed item is fine; hiding needs a real one (no endless list)
  if a.hidden and not exists then return false, "Item no longer exists" end
  d.hidden[a.iid] = a.hidden or nil
  return true, t
end

function A.addSection(db, a)
  if not isText(a.title, 40) then return false, "Bad title" end
  if #db.sections >= M.MAX_SECTIONS then return false, "At most " .. M.MAX_SECTIONS .. " sections" end
  local s = { id = M.newId(db, "s"), title = a.title, items = {} }
  db.sections[#db.sections + 1] = s
  -- New sections show everywhere: on the shared selection and own ones
  if db.shared then db.shared.sections[#db.shared.sections + 1] = s.id end
  for _, d in pairs(db.displays) do
    if M.showsMenu(d) and d.own then d.sections[#d.sections + 1] = s.id end
  end
  return true, "all"
end

function A.renameSection(db, a)
  local s = M.findSection(db, a.sid)
  if not s then return false, "Section no longer exists" end
  if not isText(a.title, 40) then return false, "Bad title" end
  s.title = a.title
  return true, "all"
end

function A.moveSection(db, a)
  local s, i = M.findSection(db, a.sid)
  if not s then return false, "Section no longer exists" end
  if not isDelta(a.delta) then return false, "Bad value" end
  swap(db.sections, i, a.delta)
  return true, "all"
end

function A.deleteSection(db, a)
  local s, i = M.findSection(db, a.sid)
  if not s then return false, "Section no longer exists" end
  table.remove(db.sections, i)
  local layouts = { db.shared }   -- the shared selection and every device's own
  for _, d in pairs(db.displays) do layouts[#layouts + 1] = d end
  for _, d in ipairs(layouts) do
    local k = indexOf(d.sections, s.id)
    if k then table.remove(d.sections, k) end
    for _, it in ipairs(s.items) do d.hidden[it.id] = nil end
  end
  return true, "all"
end

function A.addItem(db, a)
  local s = M.findSection(db, a.sid)
  if not s then return false, "Section no longer exists" end
  if not isText(a.name, 40) then return false, "Bad name" end
  if not isNumber(a.price, 0, 1e6) then return false, "Bad price" end
  if #s.items >= M.MAX_ITEMS then return false, "At most " .. M.MAX_ITEMS .. " items per section" end
  s.items[#s.items + 1] = {
    id = M.newId(db, "i"), name = a.name, price = roundPrice(a.price), soldOut = false,
  }
  return true, "all"
end

function A.setItem(db, a)
  local it = M.findItem(M.findSection(db, a.sid), a.iid)
  if not it then return false, "Item no longer exists" end
  local f, v = a.field, a.value
  if f == "name" and isText(v, 40) then
    it.name = v
  elseif f == "price" and isNumber(v, 0, 1e6) then
    it.price = roundPrice(v)
  elseif f == "tag" and isText(v, 12, true) then
    it.tag = v ~= "" and v or nil
  elseif f == "soldOut" and type(v) == "boolean" then
    it.soldOut = v
  else
    return false, "Bad value"
  end
  return true, "all"
end

function A.moveItem(db, a)
  local s = M.findSection(db, a.sid)
  local it, i = M.findItem(s, a.iid)
  if not it then return false, "Item no longer exists" end
  if not isDelta(a.delta) then return false, "Bad value" end
  swap(s.items, i, a.delta)
  return true, "all"
end

function A.deleteItem(db, a)
  local s = M.findSection(db, a.sid)
  local it, i = M.findItem(s, a.iid)
  if not it then return false, "Item no longer exists" end
  table.remove(s.items, i)
  for _, d in pairs(db.displays) do d.hidden[a.iid] = nil end
  if db.shared then db.shared.hidden[a.iid] = nil end
  return true, "all"
end

local GLOBAL_CHECKS = {
  title         = function(v) return isText(v, 40) end,
  footer        = function(v) return isText(v, 200, true) end,
  currency      = function(v) return v == M.DIAMOND or isText(v, 3) end,
  closedText    = function(v) return isText(v, 60, true) end,
  closedSubtext = function(v) return isText(v, 60, true) end,
  rotateSeconds = function(v) return isNumber(v, 1, 600) end,
}

function A.setGlobal(db, a)
  local check = type(a.key) == "string" and GLOBAL_CHECKS[a.key]
  if not check or not check(a.value) then return false, "Bad value" end
  db.global[a.key] = a.value
  return true, "all"
end

function A.setSubtitle(db, a)
  if not isNumber(a.n, 1, 3) or a.n % 1 ~= 0 or not isText(a.text, 60, true) then
    return false, "Bad value"
  end
  local sub = db.global.subtitle
  local lines = { sub[1] or "", sub[2] or "", sub[3] or "" }
  lines[a.n] = a.text
  db.global.subtitle = {}
  for _, l in ipairs(lines) do
    if l ~= "" then db.global.subtitle[#db.global.subtitle + 1] = l end
  end
  return true, "all"
end

---------------------------------------------------------------------------
-- UI
--
-- opts:
--   title           home screen title
--   sec             mcsecure module (input timings feed its random pool)
--   idleSeconds     lock after this long without input
--   unlock(ui)      blocks until unlocked (shows its own screen)
--   statusBar()     warning text for the bottom line, or nil
--   homeRows(ui)     extra dashboard entries: { {label, info, fg, onClick}, ... }
--   perms()          pockets: { orders, open, catalog, setup, quit = true/false },
--                    or nil for everything (see M.PERMS); hides what is not
--                    allowed (the controller enforces it)
--   settingsRows(ui) extra rows on the Setup screen
--
-- A screen is { build = function(db) return view or nil end, scroll = n }.
-- build returns nil when what it shows no longer exists (then the UI goes
-- back). view = { title, toolbar = { {label, fn, bg?}, ... }, help,
--   rows = { { text | cols, fg?, onClick?, buttons = { {label, fn}, ... } } } }
-- `cols` = { {t = text, w = width}, ... }: the first column shrinks, the
-- others are dropped from the right when the screen is too narrow.
---------------------------------------------------------------------------
function M.newUI(store, opts)
  local ui = { status = "", locked = false, quit = false }
  local W, H = term.getSize()
  local stack, hits = {}, {}

  local function fit(s, w)
    s = tostring(s)
    if w <= 0 then return "" end
    if #s <= w then return s end
    if w <= 2 then return s:sub(1, w) end
    return s:sub(1, w - 2) .. ".."
  end

  local function pad(s, w)
    s = fit(s, w)
    return s .. string.rep(" ", w - #s)
  end

  local function put(x, y, s, fg, bg)
    term.setCursorPos(x, y)
    term.setTextColor(fg)
    term.setBackgroundColor(bg)
    term.write(s)
  end

  local function hit(x1, x2, y, fn) hits[#hits + 1] = { x1, x2, y, fn } end

  -- Columns: the first one shrinks (down to 8), the others keep their width
  -- `w` and are dropped from the right when they don't fit. A column with
  -- `rest = true` takes whatever is left (dropped if fewer than 4 remain).
  local function layoutCols(cols, avail)
    local first = cols[1]
    local minFirst = math.min(first.w, 8)
    local used, take, restCol = 0, {}, nil
    for i = 2, #cols do
      local c = cols[i]
      if c.rest then
        if minFirst + used + 4 <= avail then restCol = c end
        break
      elseif minFirst + used + c.w <= avail then
        used = used + c.w
        take[#take + 1] = c
      else
        break
      end
    end
    local firstW = math.min(first.w, avail - used - (restCol and 4 or 0))
    local s = pad(first.t, firstW)
    for _, c in ipairs(take) do s = s .. pad(c.t, c.w) end
    if restCol then s = s .. fit(restCol.t, avail - firstW - used) end
    return s
  end

  -- Narrow screens (pocket computers, 26 wide) get two-line rows instead
  -- of columns, and fewer buttons per row
  local NARROW = W < 40

  -- A label and its value: one row with columns on wide screens; on narrow
  -- ones the value goes on its own indented line below (both clickable).
  -- `row` holds the rest of the row (fg, onClick, buttons).
  local function field(label, value, labelW, row, valueFg)
    row = row or {}
    if not NARROW then
      row.cols = { { t = label, w = labelW }, { t = value, rest = true } }
      return { row }
    end
    row.text = label
    return { row, { text = "  " .. value, fg = valueFg or colors.lightGray, onClick = row.onClick } }
  end

  local function pushScreen(screen)
    screen.scroll = 0
    stack[#stack + 1] = screen
  end

  local function popScreen()
    if #stack > 1 then stack[#stack] = nil end
  end

  local function labelWidth() return math.max(8, math.floor(W * 0.6)) end

  -- Ask for text on the bottom line. `default` is pre-filled; `mask` hides
  -- the input (e.g. "*" for passwords). An unanswered prompt counts as idle:
  -- after idleSeconds it gives up, returns `default` (nothing changes) and
  -- locks the screen. Not while unlocking (ui.locked is set then).
  local function prompt(label, default, mask)
    default = default or ""
    term.setCursorPos(1, H)
    term.setBackgroundColor(colors.gray)
    term.setTextColor(colors.white)
    term.clearLine()
    term.write(" " .. fit(label, labelWidth()) .. ": ")
    term.setTextColor(colors.yellow)
    term.setCursorBlink(true)
    local s
    if opts.idleSeconds and not ui.locked then
      parallel.waitForAny(
        function() s = read(mask, nil, nil, default) end,
        function() sleep(opts.idleSeconds) end)
      if s == nil then s, ui.locked = default, true end
    else
      s = read(mask, nil, nil, default)
    end
    term.setCursorBlink(false)
    if opts.sec then opts.sec.addEntropy(os.epoch("utc")) end
    return s
  end

  -- Yes/no question: the question gets its own line above the prompt, so
  -- the answer hint "(Y/N)" is never cut off
  local function confirm(question)
    term.setCursorPos(1, H - 1)
    term.setBackgroundColor(colors.gray)
    term.setTextColor(colors.yellow)
    term.clearLine()
    term.write(" " .. fit(question .. "?", W - 2))
    return prompt("(Y/N)", ""):lower():sub(1, 1) == "y"
  end

  -- Number prompt; returns nil (and sets the status) on empty/invalid input
  local function promptNumber(label, default, min)
    local s = prompt(label, default and tostring(default) or "")
    if s == "" then return nil end
    local n = tonumber(s)
    if not n or (min and n < min) then
      ui.status = "Invalid number: " .. s
      return nil
    end
    return n
  end

  -- Bottom-line message while something slow runs (password hashing)
  local function busy(msg)
    term.setCursorPos(1, H)
    term.setBackgroundColor(colors.gray)
    term.setTextColor(colors.yellow)
    term.clearLine()
    term.write(" " .. fit(msg, W - 1))
  end

  local function blankScreen(title, lines)
    term.setBackgroundColor(colors.black)
    term.clear()
    put(1, 1, pad(" " .. title, W), colors.white, colors.red)
    local y = 3
    for _, line in ipairs(lines or {}) do
      -- wrap long lines on narrow screens
      line = tostring(line)
      repeat
        put(2, y, line:sub(1, W - 2), colors.lightGray, colors.black)
        line = line:sub(W - 1)
        y = y + 1
      until line == ""
    end
  end

  -- Permissions (pockets): opts.perms() -> table, or nil for everything
  local function perms() return opts.perms and opts.perms() or nil end
  local function can(p)
    local t = perms()
    return t == nil or t[p] == true
  end
  -- For buttons and fields: false (and a status message) without the right
  local function need(p)
    if can(p) then return true end
    ui.status = "No permission: " .. (M.PERM_LABEL[p] or p)
    return false
  end

  -- Run an action through the store; failures go to the status line
  local function act(action, args)
    if not M.allowed(perms(), action) then
      ui.status = "No permission: " .. (M.PERM_LABEL[M.ACTION_PERM[action]] or action)
      return false
    end
    local ok, err = store.run(action, args)
    if not ok then ui.status = err or "Failed" end
    return ok
  end

  ui.prompt, ui.confirm, ui.busy, ui.blankScreen = prompt, confirm, busy, blankScreen
  ui.pushScreen, ui.popScreen = pushScreen, popScreen

  -------------------------------------------------------------------------
  -- Drawing
  -------------------------------------------------------------------------
  local function draw()
    hits = {}
    term.setBackgroundColor(colors.black)
    term.clear()

    local db = store.getDb()
    local view
    if not db then
      view = { title = opts.title, rows = { { text = "Connecting...", fg = colors.lightGray } } }
    else
      while true do
        view = stack[#stack].build(db)
        if view or #stack == 1 then break end
        popScreen()
        ui.status = "That no longer exists"
      end
      view = view or { title = opts.title, rows = {} }
    end

    put(1, 1, pad(" " .. fit(view.title, W - 9), W), colors.white, colors.red)
    put(W - 6, 1, "[Lock]", colors.yellow, colors.red)
    hit(W - 6, W - 1, 1, function() ui.locked = true end)

    -- Toolbar, wrapping onto more lines when needed
    local x, y = 2, 2
    for _, b in ipairs(view.toolbar or {}) do
      local label = " " .. b[1] .. " "
      if x > 2 and x + #label - 1 > W then x, y = 2, y + 1 end
      put(x, y, label, colors.white, b[3] or colors.gray)
      hit(x, x + #label - 1, y, b[2])
      x = x + #label + 1
    end

    local rows = view.rows or {}
    local top, bottom = y + 2, H - 2
    local visible = math.max(1, bottom - top + 1)
    local screen = stack[#stack]
    local maxScroll = math.max(0, #rows - visible)
    screen.scroll = math.max(0, math.min(screen.scroll or 0, maxScroll))

    for i = 1, visible do
      local r = rows[i + screen.scroll]
      if not r then break end
      local ry = top + i - 1
      local x2 = W - 1
      local btns = r.buttons or {}
      for j = #btns, 1, -1 do
        local label = "[" .. btns[j][1] .. "]"
        local x1 = x2 - #label + 1
        put(x1, ry, label, colors.lightBlue, colors.black)
        hit(x1, x2, ry, btns[j][2])
        x2 = x1 - 2
      end
      local avail = x2 - 1
      local text = r.cols and layoutCols(r.cols, avail) or fit(r.text, avail)
      put(2, ry, text, r.fg or colors.white, colors.black)
      if r.onClick then hit(1, x2, ry, r.onClick) end
    end

    if screen.scroll > 0 then put(W, top, "\30", colors.yellow, colors.black) end
    if screen.scroll < maxScroll then put(W, bottom, "\31", colors.yellow, colors.black) end

    local warn = opts.statusBar and opts.statusBar()
    local msg = ui.status ~= "" and ui.status or warn or view.help or ""
    put(1, H, pad(" " .. msg, W), (ui.status ~= "" or warn) and colors.yellow or colors.lightGray,
      warn and ui.status == "" and colors.red or colors.gray)
  end

  -------------------------------------------------------------------------
  -- Screens
  -------------------------------------------------------------------------
  local homeScreen, displaysScreen, displayScreen, displayItemsScreen
  local sharedScreen

  -- Product selections: name = a board/terminal with its own selection,
  -- nil = the shared one every other board and terminal follows
  local function layoutArgs(name, extra)
    local t = name and { name = name } or { shared = true }
    for k, v in pairs(extra) do t[k] = v end
    return t
  end

  local function countShown(s, L)
    local n = 0
    for _, it in ipairs(s.items) do
      if not it.soldOut and not L.hidden[it.id] then n = n + 1 end
    end
    return n
  end

  -- Rows to edit a selection: shown sections in order ([x], move, Items),
  -- then the catalog sections it leaves out ([ ])
  local function layoutRows(db, name)
    local L = name and db.displays[name] or db.shared
    local rows = {}
    if not L then return rows end
    for _, sid in ipairs(L.sections) do
      local s = M.findSection(db, sid)
      if s then
        rows[#rows + 1] = {
          cols = { { t = "[x] " .. s.title, w = 24 },
                   { t = countShown(s, L) .. "/" .. #s.items .. " items", w = 12 } },
          onClick = function() act("showSection", layoutArgs(name, { sid = sid, show = false })) end,
          buttons = W < 40 and {
            { "Items", function() pushScreen(displayItemsScreen(name, sid)) end },
          } or {
            { "\30", function() act("moveDisplaySection", layoutArgs(name, { sid = sid, delta = -1 })) end },
            { "\31", function() act("moveDisplaySection", layoutArgs(name, { sid = sid, delta = 1 })) end },
            { "Items", function() pushScreen(displayItemsScreen(name, sid)) end },
          },
        }
      end
    end
    for _, s in ipairs(db.sections) do
      if not indexOf(L.sections, s.id) then
        rows[#rows + 1] = {
          text = "[ ] " .. s.title, fg = colors.lightGray,
          onClick = function() act("showSection", layoutArgs(name, { sid = s.id, show = true })) end,
          buttons = { { "Items", function() pushScreen(displayItemsScreen(name, s.id)) end } },
        }
      end
    end
    return rows
  end
  local catalogScreen, sectionScreen, itemScreen, settingsScreen
  local ordersScreen, historyScreen, newOrderScreen

  local function clock(t) return os.date("%H:%M", math.floor((t or 0) / 1000)) end

  local function extra(fn, ...)
    if fn then return fn(ui, ...) or {} end
    return {}
  end

  local function append(list, more)
    for _, v in ipairs(more) do list[#list + 1] = v end
    return list
  end

  displaysScreen = function()
    return { build = function(db)
      local rows = {}
      -- The shared product selection first: one place for every board and terminal
      if db.shared then
        local using, total = 0, 0
        for _, d in pairs(db.displays) do
          if M.showsMenu(d) then
            total = total + 1
            if not d.own then using = using + 1 end
          end
        end
        local info = "used by " .. using .. " of " .. total
        local open = function() pushScreen(sharedScreen()) end
        if NARROW then
          rows[#rows + 1] = { text = "> Shown products", fg = colors.yellow, onClick = open }
          rows[#rows + 1] = { text = "  shared, " .. info, fg = colors.lightGray, onClick = open }
        else
          rows[#rows + 1] = { cols = { { t = "> Shown products (shared)", w = 28 }, { t = info, rest = true } },
            fg = colors.yellow, onClick = open }
        end
        rows[#rows + 1] = { text = "" }
      end
      local devices = 0
      for _, name in ipairs(M.sortedKeys(db.displays)) do
        local d = db.displays[name]
        devices = devices + 1
        local paired, on = store.isPaired(name), store.isOnline(name)
        local state = not paired and "NOT PAIRED" or (on and "online" or "offline")
        local open = d.closed and "CLOSED" or "OPEN"
        local kind = M.isStatusBoard(d) and "status" or M.isKitchen(d) and "kitchen"
          or M.isTerminal(d) and (d.own and "own term" or "terminal")
          or (d.own and "own board" or "board")
        local row = {
          fg = not paired and colors.red or not on and colors.gray
            or (d.closed and colors.orange or colors.white),
          onClick = function() pushScreen(displayScreen(name)) end,
          buttons = can("open") and { { d.closed and "Open" or "Close", function()
            act("setClosed", { name = name, closed = not d.closed })
          end } } or nil,
        }
        if NARROW then
          -- name with its button, then the details below it
          row.text = name
          append(rows, { row, { text = "  " .. open .. ", " .. state .. ", " .. kind,
            fg = colors.lightGray, onClick = row.onClick } })
        else
          row.cols = {
            { t = name, w = 16 }, { t = state, w = 11 }, { t = open, w = 7 }, { t = kind, w = 10 },
          }
          rows[#rows + 1] = row
        end
      end
      if devices == 0 then
        rows[#rows + 1] = { text = "None yet. Pair one in", fg = colors.lightGray }
        rows[#rows + 1] = { text = "Devices & pairing on the", fg = colors.lightGray }
        rows[#rows + 1] = { text = "controller.", fg = colors.lightGray }
      end
      return {
        title = "Menu boards & terminals",
        toolbar = can("open") and {
          { "< Back", popScreen },
          { "Close all", function() act("setAllClosed", { closed = true }) end, colors.red },
          { "Open all", function() act("setAllClosed", { closed = false }) end, colors.green },
        } or { { "< Back", popScreen } },
        rows = rows,
        help = "Click one to edit what it shows",
      }
    end }
  end

  -- Dashboard (start screen): one big entry per section
  homeScreen = function()
    return { build = function(db)
      local entries = {}
      local function entry(label, info, fg, open)
        entries[#entries + 1] = field("> " .. label, info or "", 24,
          { fg = fg or colors.yellow, onClick = open })
      end
      local orders = store.getOrders and store.getOrders()
      if orders and can("orders") then
        local n, ready = #orders.open, 0
        for _, o in ipairs(orders.open) do
          if o.status == "ready" then ready = ready + 1 end
        end
        entry("Orders", n == 0 and "none open"
          or (n .. " open" .. (ready > 0 and (", " .. ready .. " ready") or "")),
          n > 0 and colors.orange or nil, function() pushScreen(ordersScreen()) end)
      end
      local boards, terms, status, kitchens, problems, closed = 0, 0, 0, 0, 0, 0
      for name, d in pairs(db.displays) do
        if M.isTerminal(d) then terms = terms + 1
        elseif M.isStatusBoard(d) then status = status + 1
        elseif M.isKitchen(d) then kitchens = kitchens + 1
        else boards = boards + 1 end
        if not store.isPaired(name) or not store.isOnline(name) then problems = problems + 1 end
        if d.closed then closed = closed + 1 end
      end
      local info = boards .. " boards, " .. terms .. " terminals"
      if status > 0 then info = info .. ", " .. status .. " status" end
      if kitchens > 0 then info = info .. ", " .. kitchens .. " kitchen" end
      if problems > 0 then info = info .. ", " .. problems .. " offline" end
      if closed > 0 then info = info .. ", " .. closed .. " closed" end
      if can("open") or can("catalog") or can("setup") then
        entry("Menu boards & terminals", info, problems > 0 and colors.red or nil,
          function() pushScreen(displaysScreen()) end)
      end
      if can("catalog") then
        local items = 0
        for _, s in ipairs(db.sections) do items = items + #s.items end
        entry("Catalog", #db.sections .. " sections, " .. items .. " items", nil,
          function() pushScreen(catalogScreen()) end)
      end
      for _, r in ipairs(extra(opts.homeRows)) do
        entry(r.label, r.info, r.fg, r.onClick)
      end
      -- Setup always opens (the pocket's Quit is there); fields need "setup"
      entry("Setup", can("setup") and "texts, page time, ..." or "view only", nil,
        function() pushScreen(settingsScreen()) end)
      -- A blank line between entries, when there is room for it
      local lines = 0
      for _, e in ipairs(entries) do lines = lines + #e + 1 end
      local spaced = lines <= H - 5
      local rows = {}
      for _, e in ipairs(entries) do
        append(rows, e)
        if spaced then rows[#rows + 1] = { text = "" } end
      end
      return {
        title = opts.title,
        toolbar = can("open") and {
          { "Close all", function() act("setAllClosed", { closed = true }) end, colors.red },
          { "Open all", function() act("setAllClosed", { closed = false }) end, colors.green },
        } or {},
        rows = rows,
        help = "Click a section to open it",
      }
    end }
  end

  displayScreen = function(name)
    return { build = function(db)
      local d = db.displays[name]
      if not d then return nil end
      if M.isKitchen(d) then
        -- Nothing to set up: staff work through the orders on the display
        local state = not store.isPaired(name) and "not paired"
          or store.isOnline(name) and "online" or "offline"
        return {
          title = name .. " (" .. state .. ")",
          toolbar = {
            { "< Back", popScreen },
            { d.closed and "CLOSED" or "OPEN", function()
              act("setClosed", { name = name, closed = not d.closed })
            end, d.closed and colors.red or colors.green },
            { "Orders", function() pushScreen(ordersScreen()) end },
            { "Forget", function()
              if not need("setup") then return end
              if confirm("Forget '" .. name .. "'") and act("forget", { name = name }) then
                popScreen()
              end
            end },
          },
          rows = {
            { text = "Kitchen display (touch).", fg = colors.yellow },
            { text = "" },
            { text = "Shows every open order with", fg = colors.lightGray },
            { text = "its items. Staff move orders", fg = colors.lightGray },
            { text = "along: Start, Ready, Collected.", fg = colors.lightGray },
            { text = "" },
            { text = d.closed and "CLOSED: shows 'Kitchen closed'." or "OPEN: shows the orders.",
              fg = d.closed and colors.orange or colors.lightGray },
          },
          help = "Kitchen display",
        }
      end
      if M.isStatusBoard(d) then
        -- Nothing to set up: it shows the open orders and their status
        local state = not store.isPaired(name) and "not paired"
          or store.isOnline(name) and "online" or "offline"
        return {
          title = name .. " (" .. state .. ")",
          toolbar = {
            { "< Back", popScreen },
            { d.closed and "CLOSED" or "OPEN", function()
              act("setClosed", { name = name, closed = not d.closed })
            end, d.closed and colors.red or colors.green },
            { "Orders", function() pushScreen(ordersScreen()) end },
            { "Forget", function()
              if not need("setup") then return end
              if confirm("Forget '" .. name .. "'") and act("forget", { name = name }) then
                popScreen()
              end
            end },
          },
          rows = {
            { text = "Order status board.", fg = colors.yellow },
            { text = "" },
            { text = "Shows the open orders as", fg = colors.lightGray },
            { text = "RECEIVED, PREPARING, READY.", fg = colors.lightGray },
            { text = "Change the status in Orders.", fg = colors.lightGray },
            { text = "" },
            { text = d.closed and "CLOSED: shows only the logo." or "OPEN: shows the orders.",
              fg = d.closed and colors.orange or colors.lightGray },
          },
          help = "Status board",
        }
      end
      local rows = {}
      local L = M.layoutOf(db, d)
      if d.own then
        rows[#rows + 1] = { text = "Own selection (only this one):", fg = colors.yellow }
        append(rows, layoutRows(db, name))
        rows[#rows + 1] = { text = "" }
        rows[#rows + 1] = { text = "> Use the shared selection", fg = colors.yellow, onClick = function()
          if not need("catalog") then return end
          if confirm("Use the shared selection (own one is dropped)") then
            act("setOwnLayout", { name = name, own = false })
          end
        end }
      else
        rows[#rows + 1] = { text = "Shows the shared selection:", fg = colors.yellow }
        local n = 0
        for _, sid in ipairs(L.sections) do
          local s = M.findSection(db, sid)
          if s then
            n = n + 1
            rows[#rows + 1] = { text = "  " .. s.title .. "  " .. countShown(s, L) .. "/" .. #s.items,
              fg = colors.lightGray }
          end
        end
        if n == 0 then rows[#rows + 1] = { text = "  (nothing)", fg = colors.lightGray } end
        rows[#rows + 1] = { text = "" }
        rows[#rows + 1] = { text = "> Edit the shared selection", fg = colors.yellow,
          onClick = function() pushScreen(sharedScreen()) end }
        rows[#rows + 1] = { text = "> Give it its own selection", fg = colors.yellow, onClick = function()
          if not need("catalog") then return end
          if confirm("Own selection for '" .. name .. "' (starts as a copy)") then
            act("setOwnLayout", { name = name, own = true })
          end
        end }
      end
      local state = not store.isPaired(name) and "not paired"
        or store.isOnline(name) and "online" or "offline"
      return {
        title = name .. " (" .. state .. ")",
        toolbar = append({
          { "< Back", popScreen },
          { d.closed and "CLOSED" or "OPEN", function()
            act("setClosed", { name = name, closed = not d.closed })
          end, d.closed and colors.red or colors.green },
          { "Footer", function()
            if not need("setup") then return end
            act("setFooter", { name = name, footer = prompt("Footer (empty=default)", d.footer or "") })
          end },
        }, {
          { "Forget", function()
            if not need("setup") then return end
            if confirm("Forget '" .. name .. "'") and act("forget", { name = name }) then
              popScreen()
            end
          end },
        }),
        rows = rows,
        help = d.own and "Click a section to show/hide it here." or "Follows the shared selection",
      }
    end }
  end

  -- The shared selection: what every board and terminal shows unless it
  -- has its own
  sharedScreen = function()
    return { build = function(db)
      if type(db.shared) ~= "table" then return nil end
      local using, total = 0, 0
      for _, d in pairs(db.displays) do
        if M.showsMenu(d) then
          total = total + 1
          if not d.own then using = using + 1 end
        end
      end
      local rows = {
        { text = "Used by " .. using .. " of " .. total .. " boards & terminals.", fg = colors.yellow },
      }
      append(rows, layoutRows(db, nil))
      return {
        title = "Shown products (shared)",
        toolbar = { { "< Back", popScreen } },
        rows = rows,
        help = "Click a section to show/hide it everywhere",
      }
    end }
  end

  -- Items of one section in a selection: name = a board/terminal with its
  -- own selection, nil = the shared one
  displayItemsScreen = function(name, sid)
    return { build = function(db)
      local d = name and db.displays[name]
      if name and not d then return nil end
      local L = d and M.layoutOf(db, d) or db.shared
      local s = M.findSection(db, sid)
      if not L or not s then return nil end
      local rows = {}
      for _, it in ipairs(s.items) do
        local hidden = L.hidden[it.id] == true
        rows[#rows + 1] = {
          cols = {
            { t = (hidden and "[ ] " or "[x] ") .. it.name, w = 26 },
            { t = M.money(db, it.price), w = 9 },
            { t = it.soldOut and "SOLD OUT" or "", w = 8 },
          },
          fg = (hidden or it.soldOut) and colors.lightGray or colors.white,
          onClick = function()
            act("setHidden", layoutArgs(name, { iid = it.id, hidden = not hidden }))
          end,
        }
      end
      return {
        title = (name or "Shared") .. " / " .. s.title,
        toolbar = { { "< Back", popScreen } },
        rows = rows,
        help = name and "Click an item to show/hide it here" or "Click an item to show/hide it everywhere",
      }
    end }
  end

  catalogScreen = function()
    return { build = function(db)
      local rows = {}
      for _, s in ipairs(db.sections) do
        rows[#rows + 1] = {
          cols = { { t = s.title, w = 26 }, { t = #s.items .. " items", w = 10 } },
          onClick = function() pushScreen(sectionScreen(s.id)) end,
          -- narrow: moving/deleting is in the section's own toolbar
          buttons = not NARROW and {
            { "\30", function() act("moveSection", { sid = s.id, delta = -1 }) end },
            { "\31", function() act("moveSection", { sid = s.id, delta = 1 }) end },
            { "Del", function()
              if confirm("Delete '" .. s.title .. "' + items") then
                act("deleteSection", { sid = s.id })
              end
            end },
          } or nil,
        }
      end
      if #rows == 0 then rows[1] = { text = "No sections yet.", fg = colors.lightGray } end
      return {
        title = "Catalog",
        toolbar = {
          { "< Back", popScreen },
          { "+ Section", function()
            local title = prompt("New section title", "")
            if title ~= "" then act("addSection", { title = title }) end
          end },
        },
        rows = rows,
        help = "Click a section to edit its items",
      }
    end }
  end

  sectionScreen = function(sid)
    return { build = function(db)
      local s = M.findSection(db, sid)
      if not s then return nil end
      local rows = {}
      for _, it in ipairs(s.items) do
        rows[#rows + 1] = {
          cols = {
            { t = it.name, w = 22 },
            { t = M.money(db, it.price), w = 9 },
            { t = it.soldOut and "SOLD OUT" or (it.tag or ""), w = 8 },
          },
          fg = it.soldOut and colors.lightGray or colors.white,
          onClick = function() pushScreen(itemScreen(sid, it.id)) end,
          -- narrow: moving is in the item's own toolbar
          buttons = not NARROW and {
            { "\30", function() act("moveItem", { sid = sid, iid = it.id, delta = -1 }) end },
            { "\31", function() act("moveItem", { sid = sid, iid = it.id, delta = 1 }) end },
          } or nil,
        }
      end
      if #rows == 0 then rows[1] = { text = "No items yet.", fg = colors.lightGray } end
      local toolbar = {
        { "< Back", popScreen },
        { "+ Item", function()
          local name = prompt("Item name", "")
          if name == "" then return end
          local price = promptNumber("Price", nil, 0)
          if price then act("addItem", { sid = sid, name = name, price = price }) end
        end },
        { "Rename", function()
          local title = prompt("Section title", s.title)
          if title ~= "" then act("renameSection", { sid = sid, title = title }) end
        end },
      }
      if NARROW then
        append(toolbar, {
          { "\30", function() act("moveSection", { sid = sid, delta = -1 }) end },
          { "\31", function() act("moveSection", { sid = sid, delta = 1 }) end },
          { "Delete", function()
            if confirm("Delete '" .. s.title .. "' + items") and act("deleteSection", { sid = sid }) then
              popScreen()
            end
          end, colors.red },
        })
      end
      return {
        title = s.title,
        toolbar = toolbar,
        rows = rows,
        help = "Click an item to edit it",
      }
    end }
  end

  itemScreen = function(sid, iid)
    return { build = function(db)
      local s = M.findSection(db, sid)
      local it = M.findItem(s, iid)
      if not it then return nil end
      local function set(field, value)
        act("setItem", { sid = sid, iid = iid, field = field, value = value })
      end
      local toolbar = { { "< Back", popScreen } }
      if NARROW then
        append(toolbar, {
          { "\30", function() act("moveItem", { sid = sid, iid = iid, delta = -1 }) end },
          { "\31", function() act("moveItem", { sid = sid, iid = iid, delta = 1 }) end },
        })
      end
      toolbar[#toolbar + 1] = { "Delete", function()
        if confirm("Delete '" .. it.name .. "'") and act("deleteItem", { sid = sid, iid = iid }) then
          popScreen()
        end
      end, colors.red }
      local rows = {}
      append(rows, field("Name:", it.name, 10, { onClick = function()
        local v = prompt("Name", it.name)
        if v ~= "" then set("name", v) end
      end }, colors.yellow))
      append(rows, field("Price:", M.money(db, it.price), 10, { onClick = function()
        local v = promptNumber("Price", string.format("%.2f", it.price), 0)
        if v then set("price", v) end
      end }, colors.yellow))
      append(rows, field("Tag:", it.tag or "(none)", 10, { onClick = function()
        set("tag", prompt("Tag (empty=none)", it.tag or ""))
      end }, colors.yellow))
      append(rows, field("Sold out:", it.soldOut and "YES" or "no", 10, {
        fg = it.soldOut and colors.orange or colors.white,
        onClick = function() set("soldOut", not it.soldOut) end,
      }, it.soldOut and colors.orange or colors.yellow))
      return {
        title = it.name,
        toolbar = toolbar,
        rows = rows,
        help = "Click a field to change it",
      }
    end }
  end

  settingsScreen = function()
    return { build = function(db)
      local g = db.global
      local rows = {}
      local function shown(v) return (v and v ~= "") and v or "(empty)" end
      local function textField(label, key, required)
        append(rows, field(label .. ":", shown(g[key]), 14, { onClick = function()
          if not need("setup") then return end
          local v = prompt(label, g[key] or "")
          if v ~= "" or not required then act("setGlobal", { key = key, value = v }) end
        end }, colors.yellow))
      end
      local function subtitleField(n)
        append(rows, field("Subtitle " .. n .. ":", shown(g.subtitle[n]), 14, { onClick = function()
          if not need("setup") then return end
          act("setSubtitle", { n = n, text = prompt("Subtitle " .. n, g.subtitle[n] or "") })
        end }, colors.yellow))
      end
      textField("Title", "title", true)
      subtitleField(1); subtitleField(2); subtitleField(3)
      textField("Footer", "footer")
      -- Currency: up to 3 characters, or "diamond" for the diamond icon
      append(rows, field("Currency:", g.currency == M.DIAMOND and (M.DIAMOND .. " (diamonds)")
          or shown(g.currency), 14, { onClick = function()
        if not need("setup") then return end
        local v = prompt("Currency (or diamond)", g.currency == M.DIAMOND and "diamond" or g.currency or "")
        if v:lower() == "diamond" or v:lower() == "diamonds" then v = M.DIAMOND end
        if v ~= "" then act("setGlobal", { key = "currency", value = v }) end
      end }, colors.yellow))
      append(rows, field("Page time:", g.rotateSeconds .. " s", 14, { onClick = function()
        if not need("setup") then return end
        local v = promptNumber("Seconds per page", g.rotateSeconds, 1)
        if v then act("setGlobal", { key = "rotateSeconds", value = v }) end
      end }, colors.yellow))
      textField("Closed text", "closedText")
      textField("Closed sub", "closedSubtext")
      return {
        title = "Setup",
        toolbar = { { "< Back", popScreen } },
        rows = append(rows, extra(opts.settingsRows)),
        help = "Click a field to change it",
      }
    end }
  end

  -------------------------------------------------------------------------
  -- Orders (shown when the store has store.getOrders)
  -------------------------------------------------------------------------
  ordersScreen = function()
    return { build = function(db)
      local o = store.getOrders and store.getOrders()
      if not o then return nil end
      local rows = {}
      for _, ord in ipairs(o.open) do
        local no = ord.no
        local st = M.ORDER_STATUS[ord.status] and ord.status or "open"
        local nextSt = M.NEXT_STATUS[st]
        -- One button for the next step: Start -> Ready -> Done (collected)
        local step
        if nextSt then
          step = { nextSt == "preparing" and "Start" or "Ready", function()
            if act("setOrderStatus", { no = no, status = nextSt }) then
              ui.status = "Order #" .. no .. ": " .. M.ORDER_STATUS[nextSt]:lower()
            end
          end }
        else
          step = { "Done", function()
            if act("finishOrder", { no = no, status = "done" }) then
              ui.status = "Order #" .. no .. " collected"
            end
          end }
        end
        local buttons = {
          step,
          { NARROW and "X" or "Cancel", function()
            if confirm("Cancel order #" .. no)
                and act("finishOrder", { no = no, status = "cancelled" }) then
              ui.status = "Order #" .. no .. " cancelled"
            end
          end },
        }
        local fg = st == "ready" and colors.lime or st == "preparing" and colors.orange or colors.yellow
        if NARROW then
          -- "#12 READY [Done][X]", then total, source and time below
          rows[#rows + 1] = { text = "#" .. no .. " " .. M.ORDER_STATUS[st], fg = fg, buttons = buttons }
          rows[#rows + 1] = {
            text = "  " .. M.money(db, ord.total) .. " " .. tostring(ord.terminal) .. " " .. clock(ord.time),
            fg = colors.white,
          }
        else
          rows[#rows + 1] = {
            cols = {
              { t = "#" .. no .. " " .. clock(ord.time) .. " " .. tostring(ord.terminal), w = 24 },
              { t = M.ORDER_STATUS[st], w = 10 },
              { t = M.money(db, ord.total), w = 10 },
            },
            fg = fg,
            buttons = buttons,
          }
        end
        for _, l in ipairs(ord.items) do
          rows[#rows + 1] = {
            cols = {
              { t = "  " .. l.qty .. "x " .. l.name, w = 30 },
              { t = M.money(db, l.price * l.qty), w = 10 },
            },
            fg = colors.lightGray,
          }
        end
      end
      if #rows == 0 then rows[1] = { text = "No open orders.", fg = colors.lightGray } end
      return {
        title = "Open orders (" .. #o.open .. ")",
        toolbar = {
          { "< Back", popScreen },
          { "+ New order", function() pushScreen(newOrderScreen()) end, colors.green },
          { "History", function() pushScreen(historyScreen()) end },
        },
        rows = rows,
        help = "Start > Ready > Done (collected)",
      }
    end }
  end

  historyScreen = function()
    return { build = function(db)
      local o = store.getOrders and store.getOrders()
      if not o then return nil end
      local rows = {
        { text = "Today: " .. (o.dayCount or 0) .. " orders, " .. M.money(db, o.dayRevenue),
          fg = colors.yellow },
      }
      for _, ord in ipairs(o.history) do
        local done = ord.status == "done"
        rows[#rows + 1] = {
          cols = {
            { t = "#" .. ord.no .. " " .. clock(ord.time) .. " " .. tostring(ord.terminal), w = 26 },
            { t = M.money(db, ord.total), w = 10 },
            { t = done and "done" or "CANCELLED", w = 9 },
          },
          fg = done and colors.white or colors.gray,
        }
      end
      if #o.history == 0 then
        rows[#rows + 1] = { text = "No finished orders yet.", fg = colors.lightGray }
      end
      return {
        title = "Order history",
        toolbar = {
          { "< Back", popScreen },
          { "Clear history", function()
            if not need("orders") then return end
            if confirm("Clear the order history") and act("clearHistory", {}) then
              ui.status = "History cleared"
            end
          end },
          { "Reset all", function()
            if not need("setup") then return end
            if confirm("Discard ALL orders (open too) and start again at #1")
                and act("resetOrders", {}) then
              ui.status = "All orders discarded - next order is #1"
            end
          end, colors.red },
        },
        rows = rows,
        help = "Finished orders, newest first",
      }
    end }
  end

  -- The register: take an order by hand from the whole catalog
  newOrderScreen = function()
    local qty, order = {}, {}   -- iid -> qty; iids in the order they were added
    -- One request id per cart: pressing Place again after a lost reply finds
    -- the order the controller may already have. Any change starts a new one.
    local req
    return { build = function(db)
      local avail, rows = {}, {}
      for _, s in ipairs(db.sections) do
        local header = false
        for _, it in ipairs(s.items) do
          if not it.soldOut then
            avail[it.id] = it
            if not header then
              rows[#rows + 1] = { text = s.title, fg = colors.yellow }
              header = true
            end
            local iid = it.id
            local add = function()
              local q = qty[iid] or 0
              if q == 0 then
                if #order >= 20 then ui.status = "At most 20 different items"; return end
                order[#order + 1] = iid
              elseif q >= 20 then
                ui.status = "At most 20 of one item"; return
              end
              qty[iid] = q + 1
              req = nil
            end
            local q = qty[iid] or 0
            -- Both buttons always, so "+" stays in the same place
            local buttons = {
              { "-", function()
                if q == 0 then return end
                qty[iid] = q - 1
                if qty[iid] <= 0 then
                  qty[iid] = nil
                  table.remove(order, indexOf(order, iid))
                end
                req = nil
              end },
              { "+", add },
            }
            rows[#rows + 1] = {
              cols = {
                { t = (q > 0 and (q .. "x ") or "   ") .. it.name, w = 26 },
                { t = M.money(db, it.price), w = 9 },
              },
              fg = q > 0 and colors.white or colors.lightGray,
              onClick = add,
              buttons = buttons,
            }
          end
        end
      end
      if #rows == 0 then rows[1] = { text = "Nothing available (all sold out?)", fg = colors.lightGray } end

      -- Drop what is no longer available; total with the controller's rounding
      local items, n, total = {}, 0, 0
      for i = #order, 1, -1 do
        if not avail[order[i]] then
          qty[order[i]] = nil
          table.remove(order, i)
          req = nil
        end
      end
      for _, iid in ipairs(order) do
        items[#items + 1] = { id = iid, qty = qty[iid] }
        n = n + qty[iid]
        total = total + avail[iid].price * qty[iid]
      end
      total = roundPrice(total)

      local toolbar = {
        { "< Back", popScreen },
        { "Clear", function() qty, order, req = {}, {}, nil end },
      }
      if n > 0 then
        toolbar[3] = { "Place " .. M.money(db, total), function()
          busy("Placing order...")
          req = req or os.epoch("utc")
          local ok, err, no = store.run("placeOrder", { items = items, total = total, req = req })
          if ok then
            qty, order, req = {}, {}, nil
            popScreen()
            ui.status = "Order #" .. tostring(no) .. " placed"
          else
            ui.status = err or "Failed"
          end
        end, colors.green }
      end
      return {
        title = "New order" .. (n > 0 and (" - " .. n .. " items") or ""),
        toolbar = toolbar,
        rows = rows,
        help = "Click an item to add it",
      }
    end }
  end

  -------------------------------------------------------------------------
  -- Event loop
  -------------------------------------------------------------------------
  local function scrollBy(n)
    local screen = stack[#stack]
    screen.scroll = (screen.scroll or 0) + n
  end

  function ui.run()
    if #stack == 0 then pushScreen(homeScreen()) end
    local lastInput = os.epoch("utc")
    local refresh = os.startTimer(5)
    local dirty = true
    while not ui.quit do
      if ui.locked then
        opts.unlock(ui)
        ui.locked = false
        lastInput = os.epoch("utc")
        refresh = os.startTimer(5)   -- the password prompt swallowed the timer
        dirty = true
      end
      if dirty then draw(); dirty = false end

      local ev, a, b, c = os.pullEvent()
      if ev == "mouse_click" or ev == "mouse_scroll" or ev == "key" then
        lastInput = os.epoch("utc")
        if opts.sec then
          opts.sec.addEntropy(ev .. ":" .. tostring(a) .. ":" .. tostring(b) .. ":" .. tostring(c))
        end
      end

      if ev == "mouse_click" then
        for i = #hits, 1, -1 do
          local h = hits[i]
          if c == h[3] and b >= h[1] and b <= h[2] then
            ui.status = ""
            h[4]()
            break
          end
        end
        refresh = os.startTimer(5)   -- a prompt may have swallowed the timer
        dirty = true
      elseif ev == "mouse_scroll" then
        scrollBy(a); dirty = true
      elseif ev == "key" then
        if a == keys.backspace then popScreen()
        elseif a == keys.up then scrollBy(-1)
        elseif a == keys.down then scrollBy(1)
        elseif a == keys.pageUp then scrollBy(-(H - 5))
        elseif a == keys.pageDown then scrollBy(H - 5)
        end
        dirty = true
      elseif ev == "mc_redraw" then
        dirty = true
      elseif ev == "timer" and a == refresh then
        if opts.idleSeconds and os.epoch("utc") - lastInput > opts.idleSeconds * 1000 then
          ui.locked = true
        end
        refresh = os.startTimer(5)
        dirty = true                 -- updates online/offline status
      elseif ev == "term_resize" then
        W, H = term.getSize()
        dirty = true
      end
    end
  end

  return ui
end

return M
