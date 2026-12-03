-- mcdisk.lua
-- Written onto display pairing disks as `startup.lua` by mccontrol.lua.
--
-- Put the disk into a disk drive next to a NEW display computer and turn the
-- computer on: it boots from the disk, installs the display program, and
-- starts it. mcdisplay then takes the pairing key from the disk (erasing it
-- there) and switches off booting from disks, so this never runs again on
-- that computer.
--
-- On a display that is already paired it only updates the program files
-- (run `disk/startup` by hand after stopping the display with the password).

local FILES = { "mcdisplay.lua", "mcsecure.lua" }
local diskDir = fs.getDir(shell.getRunningProgram())

term.setBackgroundColor(colors.black)
term.setTextColor(colors.white)
term.clear()
term.setCursorPos(1, 1)
print("McDisplay - display setup from disk")
print()

-- Copy the program files from the disk
for _, name in ipairs(FILES) do
  local src = fs.combine(diskDir, name)
  if not fs.exists(src) then
    printError("Missing " .. name .. " on the disk. Pair again on the controller.")
    return
  end
end
for _, name in ipairs(FILES) do
  if fs.exists(name) then fs.delete(name) end
  fs.copy(fs.combine(diskDir, name), name)
  print("Installed " .. name)
end

-- Start the display program on every boot
local f = fs.open("startup.lua", "w")
f.write('shell.run("mcdisplay")\n')
f.close()
print("Wrote startup.lua")

-- A labelled computer keeps its files when it is broken and picked up
if not os.getComputerLabel() then
  os.setComputerLabel("McDisplay Display " .. os.getComputerID())
  print("Label: " .. os.getComputerLabel())
end

if fs.exists("mcdisplay.key") then
  print()
  print("This display is already paired: only the program")
  print("was updated. The key on the disk was NOT used.")
  print("To pair it again, delete mcdisplay.key first.")
  print()
  print("Starting in 5 seconds...")
  sleep(5)
else
  print()
  print("Starting the display. It takes the key from the disk;")
  print("remove the disk afterwards.")
  sleep(2)
end

shell.run("mcdisplay")
