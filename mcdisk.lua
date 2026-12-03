-- mcdisk.lua
-- Written onto pairing and update disks as `startup.lua` by mccontrol.lua.
--
-- Pairing disk (one program + a key): put it into a disk drive next to a
-- NEW display or order terminal computer and turn the computer on (or type
-- `disk/startup`). It installs the program, moves the key from the disk to
-- the computer and starts the program, which switches off booting from
-- disks. On an already paired computer (stop it first with Ctrl+T and the
-- admin password, then `disk/startup`) it replaces the old pairing - the
-- controller made the old key invalid when it wrote this disk.
--
-- Update disk (all programs, no key; Devices & pairing -> Update
-- disk): on a paired computer, stop the program with Ctrl+T and the admin
-- password, then type `disk/startup`. It updates the program that is
-- installed (terminal or display) and keeps the pairing.

local KEY_FILE = "mcdisplay.key"
local PROGRAMS = { "mcdisplay", "mcterminal", "mcstatus", "mckitchen" }

local diskDir = fs.getDir(shell.getRunningProgram())
local function onDisk(name) return fs.exists(fs.combine(diskDir, name)) end
local diskKey = onDisk(KEY_FILE)
local paired = fs.exists(KEY_FILE)

term.setBackgroundColor(colors.black)
term.setTextColor(colors.white)
term.clear()
term.setCursorPos(1, 1)

-- Which program: a pairing disk decides; an update disk keeps what is here
local PROGRAM
if diskKey then
  PROGRAM = onDisk("mcterminal.lua") and "mcterminal" or onDisk("mcstatus.lua") and "mcstatus"
    or onDisk("mckitchen.lua") and "mckitchen"
    or "mcdisplay"
elseif paired then
  PROGRAM = fs.exists("mcterminal.lua") and "mcterminal" or fs.exists("mcstatus.lua") and "mcstatus"
    or fs.exists("mckitchen.lua") and "mckitchen"
    or "mcdisplay"
else
  printError("This disk has no pairing key. For a new device, make a")
  printError("pairing disk on the controller (Devices & pairing).")
  return
end
local KIND = PROGRAM == "mcterminal" and "Terminal" or PROGRAM == "mcstatus" and "Status board"
  or PROGRAM == "mckitchen" and "Kitchen"
  or "Display"

print("McDisplay - " .. KIND:lower() .. (diskKey and " pairing" or " update") .. " from disk")
print()

local FILES = { PROGRAM .. ".lua", "mcsecure.lua", "mcdevice.lua" }
for _, optional in ipairs({ "mcupdate.lua", "mcboot.lua" }) do
  if onDisk(optional) then FILES[#FILES + 1] = optional end
end
for _, name in ipairs(FILES) do
  if not onDisk(name) then
    printError("Missing " .. name .. " on the disk. Make a new disk on the controller.")
    return
  end
end
for _, name in ipairs(FILES) do
  if fs.exists(name) then fs.delete(name) end
  fs.copy(fs.combine(diskDir, name), name)
  print("Installed " .. name)
end
-- A computer reused as the other kind must not start the old program
for _, other in ipairs(PROGRAMS) do
  if other ~= PROGRAM and fs.exists(other .. ".lua") then
    fs.delete(other .. ".lua")
    print("Removed " .. other .. ".lua")
  end
end
-- A fresh start: no half-finished automatic update
for _, name in ipairs({ "mcupdate.pending", "mcupdate.bad" }) do
  if fs.exists(name) then fs.delete(name) end
end

-- The key moves from the disk to this computer (never left on the disk)
if diskKey then
  if fs.exists(KEY_FILE) then fs.delete(KEY_FILE) end
  fs.copy(fs.combine(diskDir, KEY_FILE), KEY_FILE)
  fs.delete(fs.combine(diskDir, KEY_FILE))
  print(paired and "Paired again (new key)." or "Paired.")
end

-- Start the program on every boot (mcboot.lua also rolls back bad updates)
if fs.exists("mcboot.lua") then
  if fs.exists("startup.lua") then fs.delete("startup.lua") end
  fs.move("mcboot.lua", "startup.lua")
else
  local f = fs.open("startup.lua", "w")
  f.write('shell.run("' .. PROGRAM .. '")\n')
  f.close()
end
print("Wrote startup.lua")

-- A labelled computer keeps its files when it is broken and picked up.
-- A pairing names the computer after its device name.
local pairedName
if diskKey then
  local f = fs.open(KEY_FILE, "r")
  if f then
    local d = textutils.unserialize(f.readAll())
    f.close()
    if type(d) == "table" and type(d.name) == "string" then pairedName = d.name end
  end
end
if pairedName then
  local prefix = KIND == "Display" and "Menu board" or KIND
  os.setComputerLabel(prefix .. ": " .. pairedName)
  print("Label: " .. os.getComputerLabel())
elseif not os.getComputerLabel() then
  os.setComputerLabel("McDisplay " .. KIND .. " " .. os.getComputerID())
  print("Label: " .. os.getComputerLabel())
end

-- A used pairing disk is wiped, so nobody can copy it later. (Update disks
-- hold no key and are kept for the next device.)
if diskKey then
  for _, name in ipairs(fs.list(diskDir)) do
    pcall(fs.delete, fs.combine(diskDir, name))
  end
  for _, drv in ipairs({ peripheral.find("drive") }) do
    if drv.getMountPath() == diskDir then pcall(drv.setDiskLabel, nil) end
  end
  print("Pairing disk wiped - it is blank now.")
end

print()
print("Done - take the disk out. Starting in 3 seconds...")
sleep(3)
shell.run(PROGRAM)
