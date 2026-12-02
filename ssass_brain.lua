-- ssass_brain.lua - the one computer you edit. Runs under OpenOS with a screen, a tier 2 wireless card,
-- within 400 blocks of every SSASS, on a cable that touches no SSASS unit.
--   ssass_brain 71296000   set the target (total antimatter per SSASS, L) for every SSASS and run
--   ssass_brain            run with the last target
-- It broadcasts the target every 2 s, hands ssass_node.lua to unit computers when they boot, numbers
-- the SSASSs in the order they first report, and shows them on a dashboard, with their problems. An
-- SSASS with a hatch that can't be filled stops by itself (STOP): it drains into ME and refills once
-- the hatch is fixed. Type on the dashboard:
--   off 3 4      switch SSASS 3 and 4 off: their hatches drain into ME
--   on 3         switch SSASS 3 back on: it refills from ME stock, then from its own production
--   target 60000000   new target for every SSASS
--   q            stop the brain (units hold their level)
-- After editing ssass_node.lua, restart this and reboot the units.

local component = require("component")
local computer = require("computer")
local event = require("event")

local PORT = 4211
local TARGET_FILE, UNITS_FILE, NODE_FILE = "/home/ssass_target", "/home/ssass_units", "/home/ssass_node.lua"

local function readFile(path)
  local f = io.open(path)
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function writeFile(path, s)
  local f = assert(io.open(path, "w"))
  f:write(s)
  f:close()
end

local target = tonumber((...))
if target then writeFile(TARGET_FILE, tostring(target)) else target = tonumber(readFile(TARGET_FILE) or "") end
if not target then error("usage: ssass_brain <total antimatter per SSASS in L>", 0) end

local code = assert(readFile(NODE_FILE), "missing " .. NODE_FILE)
local parts = {}
for i = 1, #code, 4000 do parts[#parts + 1] = code:sub(i, i + 3999) end -- packets are capped at 8 KB

-- SSASS numbers. A master's first report gets the next number; every unit that names that master as its
-- own gets the same one, so the number survives a master reboot or a replaced computer. Delete
-- /home/ssass_units to renumber from scratch.
local unitOf, off, count = {}, {}, 0
for k, v in (readFile(UNITS_FILE) or ""):gmatch("(%S+) (%d+)") do
  v = tonumber(v)
  if k == "off" then off[v] = true else unitOf[k], count = v, math.max(count, v) end
end
local function save()
  local t = {}
  for a, n in pairs(unitOf) do t[#t + 1] = a .. " " .. n end
  for n in pairs(off) do t[#t + 1] = "off " .. n end
  writeFile(UNITS_FILE, table.concat(t, "\n"))
end
local function offList() -- every unit of a switched-off SSASS; each unit looks for its own address
  local t = {}
  for a, n in pairs(unitOf) do if off[n] then t[#t + 1] = a end end
  return table.concat(t, " ")
end

local units = {} -- unit address -> { m = its master, p = its problems, at = time, err = last error }
local ss = {}    -- SSASS number -> latest master report { L = per hatch, spare, why, at }
local log = {}   -- recent events, shown at the bottom
local function note(s)
  table.insert(log, ("%6.0fs  %s"):format(computer.uptime(), s))
  if #log > 50 then table.remove(log, 1) end
end

local function fmt(n) -- 1234567 -> 1,234,567
  local s, k = tostring(math.floor(n))
  repeat s, k = s:gsub("^(-?%d+)(%d%d%d)", "%1,%2") until k == 0
  return s
end

local gpu = component.gpu
local W, H = gpu.getResolution()
local input = ""
-- Minecraft dye colors: a tier 2 screen shows exactly these, tier 3 close ones, tier 1 white
local WHITE, GRAY, RED, YELLOW, GREEN, BLUE = 0xFFFFFF, 0xCCCCCC, 0xFF3333, 0xFFFF33, 0x33CC33, 0x6699FF

local function eventColor(s)
  if s:find("error") or s:find("STOPPED") or s:find("no SSASS") or s:find("unknown") then return RED end
  if s:find("restarted") or s:find("new SSASS") or s:find("switched on") then return GREEN end
  return GRAY
end

local function draw()
  local now, rows = computer.uptime(), {}
  local function add(s, c) rows[#rows + 1] = { s, c } end
  add(("target %s L per SSASS (%s L per hatch)"):format(fmt(target), fmt(target // 16)), BLUE)
  add(" #  state       antimatter   fill   private tanks  status", GRAY)
  for n = 1, count do
    local s, probs = ss[n], {}
    local state = off[n] and "OFF" or s and s.stop and "STOP" or "on"
    for a, u in pairs(units) do
      if unitOf[a] == n then
        local who = "unit " .. a:sub(1, 8)
        if now - u.at > 20 then probs[#probs + 1] = ("%s silent for %d s (power? chunk loaded?)"):format(who, math.floor(now - u.at))
        elseif u.err then probs[#probs + 1] = who .. " crashed: " .. u.err
        elseif u.p then for p in u.p:gmatch("[^\n]+") do probs[#probs + 1] = p end end
      end
    end
    if not s or now - s.at > 20 then
      add(("%2d  %-5s  %s"):format(n, state, s and ("no report for %d s"):format(math.floor(now - s.at)) or "waiting for its first report"),
        s and RED or GRAY)
    else
      local total, goal = s.L * 16, off[n] and 0 or target
      add(("%2d  %-5s %15s  %4s  %13s  %s"):format(n, state, fmt(total),
        goal > 0 and ("%d%%"):format(math.min(999, total * 100 // goal)) or "-", fmt(s.spare), s.why),
        state == "STOP" and RED or state == "OFF" and GRAY or s.why == "at target" and GREEN or YELLOW)
    end
    table.sort(probs)
    for _, p in ipairs(probs) do add("      ! " .. p, RED) end
  end
  if count == 0 then add("    no SSASS has reported yet; units report about 10 s after they boot", GRAY) end
  local top, fg = #rows, nil
  for y = 1, H do
    local s, c = table.unpack(rows[y] or { "", WHITE })
    if y == H then s, c = "> " .. input .. "_", WHITE
    elseif y == H - 1 then s, c = "on N | off N | target L | q    (N: SSASS numbers, e.g. off 3 4)", GRAY
    elseif y == H - 2 then s, c = ("-"):rep(W), GRAY
    elseif y > top then s = log[#log - (H - 3 - y)] or ""; c = eventColor(s) -- newest event just above the line
    end
    if c ~= fg then gpu.setForeground(c); fg = c end
    gpu.set(1, y, (s .. (" "):rep(W)):sub(1, W))
  end
end

local function command(line)
  local cmd, rest = line:match("^%s*(%a*)%s*(.-)%s*$")
  if cmd == "on" or cmd == "off" then
    for n in rest:gmatch("%d+") do
      n = tonumber(n)
      if n >= 1 and n <= count then
        off[n] = cmd == "off" or nil
        note(("SSASS %d switched %s"):format(n, cmd))
      else
        note(("there is no SSASS %d"):format(n))
      end
    end
    save()
  elseif cmd == "target" and tonumber(rest) then
    target = math.floor(tonumber(rest))
    writeFile(TARGET_FILE, tostring(target))
    note("target " .. fmt(target) .. " L per SSASS")
  elseif cmd == "q" then
    return true
  elseif cmd ~= "" then
    note("unknown command: " .. line)
  end
end

local modem = component.modem
modem.open(PORT)
modem.setStrength(400)
gpu.fill(1, 1, W, H, " ")

local nextT, nextDraw = 0, 0
while true do
  local now = computer.uptime()
  if now >= nextT then
    modem.broadcast(PORT, "T", target, offList())
    nextT = now + 2
  end
  if now >= nextDraw then
    draw()
    nextDraw = now + 1
  end
  local e = table.pack(event.pull(1))
  local ev, from, port, kind = e[1], e[3], e[4], e[6]
  if ev == "interrupted" then break end
  if ev == "key_down" then -- e[3]: character, e[4]: key code
    local ch = math.floor(e[3] or 0)
    if ch == 13 then
      if command(input) then break end
      input, nextT = "", 0
    elseif ch == 8 then
      input = input:sub(1, -2)
    elseif ch == string.byte("q") and input == "" then
      break
    elseif ch >= 32 and ch < 127 then
      input = input .. string.char(ch)
    end
    nextDraw = 0
  elseif ev == "modem_message" and port == PORT then
    local who = from:sub(1, 8)
    if kind == "get" then
      for i, p in ipairs(parts) do modem.send(from, PORT, "code", i, #parts, p) end
      units[from] = nil
      note((unitOf[from] and ("SSASS %d "):format(unitOf[from]) or "") .. "unit " .. who .. " booted")
    elseif kind == "err" then
      units[from] = { m = units[from] and units[from].m, err = tostring(e[7]), at = now }
      note("unit " .. who .. " error: " .. tostring(e[7]))
    elseif kind == "s" then -- master address, problems, and from the master: level, private tanks, reason
      local m = e[7]
      if not unitOf[m] and from == m then
        count = count + 1
        unitOf[m] = count
        save()
        note(("new SSASS %d"):format(count))
      end
      if unitOf[m] and unitOf[from] ~= unitOf[m] then
        unitOf[from] = unitOf[m]
        save()
      end
      units[from] = { m = m, p = e[8], at = now }
      if from == m and unitOf[m] then
        local n, stop = unitOf[m], e[12] ~= "" and e[12] or nil
        if stop ~= (ss[n] and ss[n].stop) then
          note(stop and ("SSASS %d STOPPED: hatch %s can't be filled"):format(n, stop)
            or ("SSASS %d restarted"):format(n))
        end
        ss[n] = { L = e[9], spare = e[10], why = tostring(e[11]), stop = stop, at = now }
      end
    end
  end
end
gpu.setForeground(WHITE)
require("term").clear()
print("brain stopped. Units hold their level until it runs again.")
