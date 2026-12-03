-- install.lua
-- One-time setup (and update) of the McDisplay control computer:
--
--   wget run https://raw.githubusercontent.com/ReallyMartin/McDisplay/main/install.lua
--
-- Downloads all programs (the display and pocket programs are kept on the
-- controller and copied onto pairing disks / pockets from there), writes
-- startup.lua and starts the controller. Existing data (mccontrol.db) and
-- the password (mccontrol.auth) are never touched, so running it again
-- updates the programs. To update: Setup -> Quit to shell, then run it again.

local BASE = "https://raw.githubusercontent.com/ReallyMartin/McDisplay/main/"

local FILES = {
  "mccontrol.lua",   -- the control program
  "mcmenu.lua",      -- menu editor + data actions (controller and pocket)
  "mcsecure.lua",    -- signatures, passwords (everyone)
  "mcdevice.lua",    -- shared helpers: files, modem, pairing (everyone)
  "mcdisplay.lua",   -- display program (copied onto pairing disks)
  "mcterminal.lua",  -- order terminal program (copied onto pairing disks)
  "mcstatus.lua",    -- order status board program (copied onto pairing disks)
  "mckitchen.lua",   -- kitchen display program (copied onto pairing disks)
  "mcdisk.lua",      -- display/terminal installer (startup.lua on pairing disks)
  "mcupdate.lua",    -- automatic updates (everyone)
  "mcboot.lua",      -- startup.lua on devices (rolls back failed updates)
  "mcpocket.lua",    -- pocket remote (copied onto pockets)
}

local function say(text, color)
  if term.isColor() and color then term.setTextColor(color) end
  print(text)
  term.setTextColor(colors.white)
end

local function ask(question)
  write(question .. " (y/n) ")
  return read():lower():sub(1, 1) == "y"
end

term.setBackgroundColor(colors.black)
term.clear()
term.setCursorPos(1, 1)
say("McDisplay controller setup", colors.yellow)
print()

---------------------------------------------------------------------------
-- Checks
---------------------------------------------------------------------------
if not http then
  say("The http API is disabled on this server/world.", colors.red)
  say("Enable it in the ComputerCraft config to install.", colors.red)
  return
end
if not term.isColor() then
  say("The controller needs an ADVANCED computer.", colors.red)
  return
end
if not peripheral.find("modem", function(_, m) return m.isWireless() end) then
  say("Note: no ender/wireless modem attached yet.", colors.orange)
end
if not peripheral.find("drive") then
  say("Note: no disk drive attached yet (needed for pairing).", colors.orange)
end

---------------------------------------------------------------------------
-- Download everything first; replace files only if all downloads worked
---------------------------------------------------------------------------
local function download(name)
  local res, err = http.get(BASE .. name .. "?t=" .. os.epoch("utc"))  -- avoid stale caches
  if not res then return nil, err end
  local code = res.getResponseCode()
  local body = res.readAll()
  res.close()
  if code ~= 200 then return nil, "HTTP " .. code end
  if not body or #body == 0 then return nil, "empty file" end
  return body
end

local fetched = {}
for _, name in ipairs(FILES) do
  write("Downloading " .. name .. "... ")
  local body, err = download(name)
  if not body then
    print()
    say("Failed: " .. name .. " (" .. tostring(err) .. ")", colors.red)
    say("Nothing was changed.", colors.red)
    for _, n in ipairs(FILES) do
      if fs.exists(n .. ".new") then fs.delete(n .. ".new") end
    end
    return
  end
  local f = fs.open(name .. ".new", "w")
  f.write(body)
  f.close()
  fetched[#fetched + 1] = name
  say("ok", colors.green)
end

for _, name in ipairs(fetched) do
  if fs.exists(name) then fs.delete(name) end
  fs.move(name .. ".new", name)
end
say("All files installed.", colors.green)

---------------------------------------------------------------------------
-- startup.lua and label
---------------------------------------------------------------------------
local STARTUP = 'shell.run("mccontrol")\n'
local current
if fs.exists("startup.lua") then
  local f = fs.open("startup.lua", "r")
  current = f.readAll()
  f.close()
end
if current ~= STARTUP then
  if current == nil or ask("Replace the existing startup.lua?") then
    local f = fs.open("startup.lua", "w")
    f.write(STARTUP)
    f.close()
    print("Wrote startup.lua")
  else
    say("Kept startup.lua: start the controller with 'mccontrol'.", colors.orange)
  end
end

if not os.getComputerLabel() then
  -- A labelled computer keeps its files when it is broken and picked up
  os.setComputerLabel("McDisplay Controller")
  print("Label: McDisplay Controller")
end

print()
if fs.exists("mccontrol.db") then
  print("Existing menu data and password were kept.")
else
  print("First start: you will choose the admin password.")
end
print("Pair menu boards, order terminals and pockets in")
print("Devices & pairing > + Pair device. A pairing floppy")
print("sets up the new computer itself and is wiped after.")
print()
if ask("Start the controller now?") then
  shell.run("mccontrol")
end
