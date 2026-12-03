-- mcboot.lua
-- Installed as `startup.lua` on displays, order terminals and pockets.
-- Starts the McDisplay program found on this computer and rolls back a
-- failed automatic update: a new version that has not confirmed itself
-- (mcupdate.lua) after two boots is replaced by the previous files (.bak)
-- and remembered as bad, so it is not downloaded again.
--
-- Kept tiny on purpose and never updated over the air.

local PENDING, BAD = "mcupdate.pending", "mcupdate.bad"

if fs.exists(PENDING) then
  local f = fs.open(PENDING, "r")
  local p = textutils.unserialize(f.readAll())
  f.close()
  if type(p) ~= "table" then
    fs.delete(PENDING)
  else
    p.boots = (tonumber(p.boots) or 0) + 1
    if p.boots > 2 then
      for _, name in ipairs(type(p.files) == "table" and p.files or {}) do
        -- Only program files: never startup.lua or this file
        if type(name) == "string" and name:match("^mc%w+%.lua$") and name ~= "mcboot.lua"
            and fs.exists(name .. ".bak") then
          if fs.exists(name) then fs.delete(name) end
          fs.move(name .. ".bak", name)
        end
      end
      local b = fs.open(BAD, "w")
      b.write(tostring(p.ver))
      b.close()
      fs.delete(PENDING)
      printError("Update failed: the previous version was restored.")
    else
      local w = fs.open(PENDING, "w")
      w.write(textutils.serialize(p))
      w.close()
    end
  end
end

if fs.exists("mcterminal.lua") then
  shell.run("mcterminal")
elseif fs.exists("mckitchen.lua") then
  shell.run("mckitchen")
elseif fs.exists("mcstatus.lua") then
  shell.run("mcstatus")
elseif fs.exists("mcpocket.lua") then
  shell.run("mcpocket")
else
  shell.run("mcdisplay")
end
