-- mcdisk.lua
-- Written onto pairing disks as `startup.lua` by mccontrol.lua.
--
-- Pairing disk (one program + a key): put it into a disk drive next to a
-- NEW display, order terminal, status board or kitchen computer and turn
-- the computer on (or type `disk/startup`). It installs the program, moves
-- the key from the disk to the computer and starts the program, which
-- switches off booting from disks. On an already paired computer (first
-- "Allow stop" on the controller, Ctrl+T, then `disk/startup`) it replaces
-- the old pairing - the controller made the old key invalid when it wrote
-- this disk.
--
-- Only disks with a pairing key are accepted: programs are updated over
-- the air, so a disk without a key (which anyone could have made) never
-- installs anything.

-- Booting from a disk is switched off right away, even if this stops below
os.pullEvent = os.pullEventRaw
settings.set("shell.allow_disk_startup", false)
settings.save()

local KEY_FILE = "mcdisplay.key"
local PROGRAMS = { "mcdisplay", "mcterminal", "mcstatus", "mckitchen" }

local diskDir = fs.getDir(shell.getRunningProgram())
-- Must run from a disk: the wipe at the end would delete this computer's
-- own files otherwise
if not diskDir:match("^disk%d*$") then
  printError("Run this from a pairing disk (disk/startup).")
  return
end
local function onDisk(name) return fs.exists(fs.combine(diskDir, name)) end
local paired = fs.exists(KEY_FILE)

term.setBackgroundColor(colors.black)
term.setTextColor(colors.white)
term.clear()
term.setCursorPos(1, 1)

-- The disk's key must look right (the controller wrote it)
local diskPair
do
  local f = onDisk(KEY_FILE) and fs.open(fs.combine(diskDir, KEY_FILE), "r")
  if f then
    diskPair = textutils.unserialize(f.readAll())
    f.close()
  end
end
if type(diskPair) ~= "table" or type(diskPair.name) ~= "string" or diskPair.name == ""
    or type(diskPair.key) ~= "string" or not diskPair.key:match("^%x+$") or #diskPair.key ~= 64
    or type(diskPair.controllerId) ~= "number" then
  printError("This disk has no pairing key. Make a pairing disk on")
  printError("the controller (Devices & pairing > + Pair device).")
  printError("Programs are updated over the air - no update disks.")
  return
end

local PROGRAM = onDisk("mcterminal.lua") and "mcterminal" or onDisk("mcstatus.lua") and "mcstatus"
  or onDisk("mckitchen.lua") and "mckitchen"
  or "mcdisplay"
local KIND = PROGRAM == "mcterminal" and "Terminal" or PROGRAM == "mcstatus" and "Status board"
  or PROGRAM == "mckitchen" and "Kitchen"
  or "Display"

print("McDisplay - " .. KIND:lower() .. " pairing from disk")
print()

local FILES = { PROGRAM .. ".lua", "mcsecure.lua", "mcdevice.lua", "mcupdate.lua", "mcboot.lua" }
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
-- A fresh start: no half-finished automatic update, no other startup files
for _, name in ipairs(fs.list("")) do
  if name == "mcupdate.pending" or name == "mcupdate.bad" or name:match("%.bak$")
      or (name:match("^startup") and not fs.isReadOnly(name)) then
    pcall(fs.delete, name)
  end
end

-- The key moves from the disk to this computer (never left on the disk);
-- only what a device needs (no password hash from older controllers)
local f = fs.open(KEY_FILE, "w")
f.write(textutils.serialize({
  name = diskPair.name, key = diskPair.key, controllerId = diskPair.controllerId,
}))
f.close()
fs.delete(fs.combine(diskDir, KEY_FILE))
print(paired and "Paired again (new key)." or "Paired.")

-- Start the program on every boot (mcboot.lua also rolls back bad updates
-- and never leaves an open shell)
fs.move("mcboot.lua", "startup.lua")
print("Wrote startup.lua")

-- A labelled computer keeps its files when it is broken and picked up.
-- A pairing names the computer after its device name.
local prefix = KIND == "Display" and "Menu board" or KIND
os.setComputerLabel(prefix .. ": " .. diskPair.name)
print("Label: " .. os.getComputerLabel())

-- A used pairing disk is wiped, so nobody can copy it later
for _, name in ipairs(fs.list(diskDir)) do
  pcall(fs.delete, fs.combine(diskDir, name))
end
for _, drv in ipairs({ peripheral.find("drive") }) do
  if drv.getMountPath() == diskDir then pcall(drv.setDiskLabel, nil) end
end
print("Pairing disk wiped - it is blank now.")

print()
print("Done - take the disk out. Restarting in 3 seconds...")
sleep(3)
-- A clean boot through startup.lua (mcboot.lua) instead of running the
-- program from here, so it can never end in an open shell
os.reboot()
