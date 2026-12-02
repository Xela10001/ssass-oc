-- ssass_node.lua - keeps the 16 antimatter hatches of one GTNH SSASS at the same level.
--
-- Runs without OpenOS on each of the 4 unit computers of an SSASS. Their EEPROM (ssass_boot.lua)
-- downloads this file from the brain computer (ssass_brain.lua), which also broadcasts the target and
-- which SSASSs are switched off, and shows each unit's problems on its dashboard.
-- Each computer balances the transposers on its own cable. The 4 cables meet at a Relay, which passes
-- messages but not components; the lowest-addressed computer is the master and picks the level.
--
-- Every transposer touches three things: its hatch's front, its own private tank, and an ME dual
-- interface. A hatch's excess is drained into its private tank and its fills come from there, so no
-- other hatch can take that antimatter. The interface is the overflow (it injects straight into ME) and
-- the backup source. AE2 alone decides which interface gets ME's antimatter, and it can starve one.

local brain = ...
local PORT, WPORT = 4210, 4211 -- unit traffic (cable, through the relay), brain traffic (wireless)
local HATCH_CAP = 16384000

local uptime = computer.uptime
local born = uptime()
local modem = component.proxy(component.list("modem")())
local self = modem.address
modem.open(PORT)
modem.open(WPORT)
modem.setStrength(0) -- unit traffic must stay on the cable, or every other SSASS would hear it

local hatches = {}
for addr in component.list("transposer") do
  local t = component.proxy(addr)
  local x = { t = t, id = addr:sub(1, 8) }
  local found, others = 0, {}
  for side = 0, 5 do
    local cap = t.getTankCapacity(side)
    if cap == HATCH_CAP then x.h, found = side, found + 1
    elseif type(cap) == "number" and cap > 0 then others[#others + 1] = { side, cap } end
  end
  if found ~= 1 then
    error("transposer " .. x.id .. " must touch exactly one antimatter hatch front, it touches " .. found)
  end
  if #others ~= 2 then
    error("transposer " .. x.id .. " must touch its hatch, an ME dual interface and its own private tank; it touches "
      .. #others .. " tanks besides the hatch")
  end
  table.sort(others, function(a, b) return a[2] < b[2] end) -- interface: 16,000 L; private tank: millions
  x.me, x.tk = others[1][1], others[2][1]
  hatches[#hatches + 1] = x
end
if #hatches == 0 then error("no transposers on this computer's cable") end

local function xfer(x, from, to, n)
  if n <= 0 then return 0 end
  local ok, m = x.t.transferFluid(from, to, n)
  return ok and m or 0
end

-- A hatch that can't be filled blocks rises at once, and stops the SSASS once a retest confirms it
-- (see blocked()). noFillAt: when it started.
local function setNoFill(x, v)
  if v and not x.noFill then x.noFillAt = uptime() end
  x.noFill = v and true or false
end

-- Test a hatch: 1 L into the hatch, from the hatch into its private tank, and from the tank into the
-- interface. Filling works through any face of a screwdrivered hatch, draining only through its front;
-- the private tank refuses input on its own front. x.problem is what the dashboard shows for it.
local function test(x)
  local src = (x.t.getTankLevel(x.tk) >= 1 and x.tk) or (x.t.getTankLevel(x.me) >= 1 and x.me)
  local filled = src and xfer(x, src, x.h, 1) >= 1
  setNoFill(x, src and not filled)
  x.problem = not src and "untested: no antimatter in its tank or interface yet"
    or not filled and "can't fill its hatch. Screwdriver until chat says 'Front face input enabled'"
    or xfer(x, x.h, x.tk, 1) < 1 and "can't drain hatch into tank: touch the hatch FRONT, tank front faces away"
    or xfer(x, x.tk, x.me, 1) < 1 and "can't move antimatter from its tank into its ME dual interface"
    or nil
  x.tank, x.testedAt = x.t.getTankLevel(x.tk), uptime()
  x.last = x.t.getTankLevel(x.h)
end
for _, x in ipairs(hatches) do test(x) end

-- A transfer pauses the computer once it moves more than 1/20 of the transposer's rate. Level steps
-- and tank housekeeping use half of that, leaving the other half for the per-cycle noise.
local step = math.max(1, math.floor(hatches[1].t.getFluidTransferRate() / 40))

local function refused(x)
  x.problem, x.testedAt, x.stage = "refused a fill: front input went off. Screwdriver it, keep hatch GUIs shut", uptime(), 1
  setNoFill(x, true)
end

-- Retest a hatch with a problem, one 1 L transfer per call: a call must stay as short as housekeeping
-- (see the main loop). Stages: private tank -> hatch, hatch -> tank, tank -> interface.
local STAGES = {
  { "tk", "h", "can't fill its hatch. Screwdriver until chat says 'Front face input enabled'" },
  { "h", "tk", "can't drain hatch into tank: touch the hatch FRONT, tank front faces away" },
  { "tk", "me", "can't move antimatter from its tank into its ME dual interface" },
}
local function probe(x)
  x.testedAt = uptime()
  if x.tank < 1 then return end -- nothing to test with yet; housekeeping pulls some in
  local stage = x.stage or 1
  local from, to, msg = table.unpack(STAGES[stage])
  if from == "h" and x.last < 1 then return end -- an empty hatch (level 0) has nothing to drain
  if xfer(x, x[from], x[to], 1) < 1 then
    x.problem = msg
    if stage == 1 then setNoFill(x, true) end
    return
  end
  if from == "tk" then x.tank = x.tank - 1 elseif to == "tk" then x.tank = x.tank + 1 end
  if to == "h" then x.last = x.last + 1 elseif from == "h" then x.last = x.last - 1 end -- not a forge cycle
  if stage == 1 then setNoFill(x, false) end
  if stage == 3 then x.problem, x.stage = nil, 1 else x.stage, x.testedAt = stage + 1, -math.huge end
end

-- signed move: > 0 drains the hatch, < 0 fills it; returns the signed amount moved. Own tank first,
-- the interface when the tank is full (drain) or empty (fill). x.tank tracks the private tank exactly:
-- nothing else touches it.
local function move(x, amount)
  if amount > 0 then
    local n = xfer(x, x.h, x.tk, amount)
    x.tank = x.tank + n
    if n < amount then n = n + xfer(x, x.h, x.me, amount - n) end
    return n
  end
  local want, n = -amount, 0
  if x.tank > 0 then
    local ask = math.min(want, x.tank)
    n = xfer(x, x.tk, x.h, ask)
    x.tank = x.tank - n
    if n < ask then
      x.tank = x.t.getTankLevel(x.tk)
      if x.tank > 0 then refused(x); return -n end
    end
  end
  if n < want then n = n + xfer(x, x.me, x.h, want - n) end
  return -n
end

local L, pending, pendingAt, sendAt, prevL -- level in effect; next level, when it was sent/received, when to send; level before L
local master, masterAddr, lastL, target, lastT, maxL, off = false, nil, nil, nil, -math.huge, nil, false
local noise, absd, short, cycles, drops, dryUntil = 0, 0, 0, 0, 0, 0
local lastCycle, lastBeat, statusDue, sinceL = -math.huge, 0, false, math.huge
local reported, nextHk, applied, why, cLo, cHi = true, 0, 0, "starting", nil, nil -- cLo..cHi: last cycle's time
local units = {} -- master: latest report per unit computer
local stopped -- id of a hatch that can't be filled: the master drains the SSASS into ME until it's fixed

-- the level per hatch this SSASS should go to: 0 when stopped or switched off; nil while the brain is silent
local function goal()
  if stopped then return 0 end
  if target and uptime() - lastT < 30 then return off and 0 or math.floor(target / 16) end
end

-- one of our hatches that has refused fills for 6 s, so a 5 s retest has failed too; "" if none
local function blocked()
  for _, x in ipairs(hatches) do
    if x.noFill and uptime() - x.noFillAt > 6 then return x.id end
  end
  return ""
end

local function setLevel(v)
  if v ~= L then sinceL, prevL = uptime(), L or v end
  if L and v > L then applied = applied + v - L end -- total of all rises, to age the tank reports
  L = v
end

-- A private tank keeps at least `low` after every rise. A hatch whose interface AE2 starves lives on its
-- own production, which beats the per-cycle swing by only ~0.2 sigma; from `low` it runs empty with
-- probability ~exp(-0.4 low/sigma). 16 average swings is ~13 sigma, about 0.5%.
local function low() return math.max(2, math.ceil(16 * noise)) end

-- Called when a hatch changed without us touching it (the forge ran a cycle; `seen` is when that hatch
-- was read before, unchanged), or every 1.5 s if nothing changes (seen = nil).
local function onCycle(seen)
  local now = uptime()
  if now - lastCycle < 0.5 then return end -- several hatches changing in one cycle count once
  lastCycle = now
  -- The cycle happened in [seen, now]. The forge cycles every 20 ticks exactly, so intersecting that
  -- with the earlier intervals, moved on by whole seconds, pins it to a tick or two; a restarted forge
  -- just starts a new estimate. phase() below is how far we are past the latest cycle.
  if seen then
    local lo, hi = seen, now
    if cLo then
      local n = math.floor(hi - cHi + 0.5)
      if cLo + n <= hi and cHi + n >= lo then lo, hi = math.max(lo, cLo + n), math.min(hi, cHi + n) end
    end
    cLo, cHi = lo, hi
  end
  local sample = absd / #hatches -- average change per hatch in the cycle before
  noise = noise == 0 and sample or noise * 0.9 + sample * 0.1
  absd = 0
  -- A hatch still below the level at the cycle start couldn't be filled (1 L short is free: the forge
  -- drains half of the difference, rounded down). Right after a level change the fills may not have had
  -- a full window, so compare with the level before it: a hatch that couldn't reach that one is short.
  if L then
    local ref = now - sinceL > 1.5 and L or math.min(L, prevL)
    for _, x in ipairs(hatches) do short = math.max(short, ref - x.last) end
  end
  if pending and pendingAt and now > pendingAt then setLevel(pending); pending, pendingAt = nil, nil end
  reported = false
  cycles = cycles + 1
  if cycles % 5 == 0 then statusDue = true end
  if not master then return end

  local room, worst, stale = math.huge, 0, nil
  stopped = nil
  for addr, u in pairs(units) do
    if now - u.at > 2.5 then stale = addr:sub(1, 8) end
    room = math.min(room, u.room - (applied - u.applied)) -- rises since the report haven't been paid yet
    worst = math.max(worst, u.short)
    u.short = 0
    if u.blocked ~= "" then stopped = u.blocked end
  end
  -- Stopped: a hatch that can't be filled falls behind the others with every cycle of bad noise, and the
  -- forge halves the other 15 toward it each time. Its front still drains, so drain the whole SSASS into
  -- ME instead; it refills from there when the hatch is fixed.
  maxL = goal() or L -- no brain: hold
  if worst > 1 and cycles >= dryUntil then
    -- A hatch's private tank and its interface were both empty. Lower `low` below that hatch: it drains
    -- `low` into its own tank, which covers its next bad cycles, and every other hatch drains into its
    -- own tank, so nothing more is lost. The next 3 cycles' reports are from before the drop.
    pending = math.max(0, L - math.min(step, worst + low()))
    drops, dryUntil = drops + 1, cycles + 3
    why = "a hatch couldn't be filled: lowered to it"
  elseif L > maxL then
    pending = math.max(maxL, L - step)
    why = off and "off: draining into ME" or "lowering to target"
  else
    -- At most doubling: at a few litres per hatch a cycle often changes none of a unit's hatches, that
    -- unit misses it and would switch a cycle late. Big steps wait until every cycle is visible.
    local up = math.max(0, math.min(step, maxL - L, L + 1, stale and 0 or math.floor(room)))
    if L < 1 and maxL >= 1 then up = math.max(up, 1) end -- an empty forge makes nothing; 1 L where it can be had starts it
    pending = L + up
    why = off and "off" or L >= maxL and "at target" or up > 0 and "rising"
      or stale and ("waiting for unit " .. stale .. " to report")
      or ("waiting for private tanks (poorest has %d L to spare)"):format(math.max(0, math.floor(room)))
  end
  if stopped then -- the dashboard names the hatch on the line below
    why = L > 0 and "STOPPED: draining into ME" or "STOPPED until the hatch is fixed"
  end
  -- Every unit must switch to the new level at the same cycle. The master sends it 12 ticks after this
  -- cycle; a unit that reads it before the next cycle switches at that cycle, and one that reads it
  -- after (it was busy filling) switches at once: see onMessage.
  local c = cLo and (cLo + cHi) / 2 or now
  pendingAt, sendAt = nil, c + math.floor(now - c) + 0.6
end

-- seconds since the latest cycle, from the estimate in onCycle; nil until there is one
local function phase()
  if cLo then return (uptime() - (cLo + cHi) / 2) % 1 end
end

local function sendLevel()
  if master and pending and not pendingAt and uptime() >= sendAt then
    modem.broadcast(PORT, "L", pending, stopped or "")
    pendingAt, lastBeat = uptime(), uptime()
  end
end

local function onMessage(from, port, kind, a, b, c, d, e)
  local now = uptime()
  if port == WPORT and kind == "T" then -- target, and the addresses of every unit of a switched-off SSASS
    target, lastT, brain, off = a, now, from, type(b) == "string" and b:find(self, 1, true) ~= nil
  elseif port == PORT and (kind == "L" or kind == "H") then -- level / heartbeat: level, stopped hatch or ""
    if master and from > self then return end -- the higher one steps down when it hears us
    if master or not masterAddr or from <= masterAddr or now - lastL > 2.5 then
      master, masterAddr, lastL = false, from, now
      stopped = type(b) == "string" and b ~= "" and b or nil
      if not L then
        setLevel(a)
      elseif kind == "L" and (phase() or 1) < 0.5 and now - lastCycle < 0.5 then
        -- Sent at phase >= 0.6 of the cycle before, and we've noticed the cycle since: the cycle it was
        -- meant for has passed while we were busy, so it's in effect already. (Not noticed yet: the
        -- forge may not have run this tick; it waits for that cycle below.)
        setLevel(a)
        pending, pendingAt = nil, nil
      elseif kind == "L" then
        -- the master sends one level per cycle: one still waiting is a cycle overdue
        if pending and pendingAt then setLevel(pending) end
        pending, pendingAt = a, now
      end
    end
  elseif port == PORT and kind == "d" then -- unit report: room, short, level, private tank total, blocked hatch
    if not L then setLevel(c) end -- just rebooted: the others know the level our hatches drifted from
    if master then units[from] = { room = a, short = b, spare = d, blocked = e or "", applied = applied, at = now } end
  end
end

-- One hatch per idle pass: keep its private tank between `want` and `want` + 2 `low`. `want` is 2 `low`,
-- plus the next two rises while the level is below the goal: that part comes from ME stock if there is
-- any, so a new SSASS fills from stock instead of from its own production. The excess goes into the
-- interface (straight into ME: that's your output); a shortfall is pulled from the interface.
local function housekeep()
  nextHk = nextHk % #hatches + 1
  local x, now, lo = hatches[nextHk], uptime(), low()
  local want = 2 * lo + math.max(0, math.min(2 * step, (goal() or 0) - L))
  if x.problem and now - x.testedAt > 5 then
    probe(x)
  elseif now - (x.readAt or 0) > 10 then -- resync now and then, in case someone touched the tank
    x.tank, x.readAt = x.t.getTankLevel(x.tk), now
  elseif x.tank > want + 2 * lo then
    x.tank = x.tank - xfer(x, x.tk, x.me, math.min(step, x.tank - want))
  elseif x.tank < want and now >= (x.pullAt or 0) then
    local n = xfer(x, x.me, x.tk, math.min(step, want - x.tank))
    x.tank = x.tank + n
    if n == 0 then x.pullAt = now + 1 end -- interface empty: don't spend a tick on it every pass
  end
end

-- every 5 cycles, each unit tells the brain its master and its problems; the master adds the status
local function sendStatus()
  local p = {}
  for _, x in ipairs(hatches) do if x.problem then p[#p + 1] = x.id .. ": " .. x.problem end end
  if #hatches ~= 4 then p[#p + 1] = ("runs %d hatches, not 4: cables of unit computers must not touch"):format(#hatches) end
  if drops > 0 then p[#p + 1] = ("level dropped %d times in 5 s: a hatch's tank and interface ran dry"):format(drops) end
  modem.setStrength(400)
  if master then
    local spare = 0
    for _, u in pairs(units) do spare = spare + u.spare end
    modem.send(brain, WPORT, "s", self, table.concat(p, "\n"), L, spare, why, stopped or "")
  else
    modem.send(brain, WPORT, "s", masterAddr, table.concat(p, "\n"))
  end
  modem.setStrength(0)
  statusDue, drops = false, 0
end

while true do
  local busy = false
  for _, x in ipairs(hatches) do
    local a, seen = x.t.getTankLevel(x.h), x.seen
    x.seen = uptime()
    if a ~= x.last then
      onCycle(seen)
      absd = absd + math.abs(a - x.last)
    end
    if L and a ~= L then
      local moved = move(x, a - L)
      a = a - moved
      busy = busy or moved ~= 0 -- a hatch that can't be filled must not block messages
    end
    x.last = a
    sendLevel()
  end

  if not busy then -- spare ticks: elect, keep the tanks, report, read messages
    local now = uptime()
    if now - lastCycle > 1.5 then onCycle() end -- forge empty or stopped: levels still have to move
    if not master and now - born > 2.5 and (not lastL or now - lastL > 2.5) then
      master, masterAddr, pending, pendingAt = true, self, nil, nil
      if not L then
        local lo = math.huge
        for _, x in ipairs(hatches) do lo = math.min(lo, x.last) end
        setLevel(lo)
      end
    end
    if L then housekeep() end
    if L and not reported then -- once per cycle, after this cycle's fills
      reported = true
      local room, spare, lo = math.huge, 0, low()
      for _, x in ipairs(hatches) do
        room, spare = math.min(room, x.noFill and 0 or x.tank - lo), spare + x.tank
      end
      if master then
        units[self] = { room = room, short = short, spare = spare, blocked = blocked(), applied = applied, at = now }
      elseif masterAddr then
        modem.send(masterAddr, PORT, "d", room, short, L, spare, blocked())
      end
      short = 0
    end
    if master then
      if now - lastBeat > 1.5 then
        modem.broadcast(PORT, "H", L, stopped or "")
        lastBeat = now
      end
    end
    -- The status costs 3 ticks. A unit busy that long right after a cycle could notice the cycle after
    -- the next level arrives, and switch a cycle early. So send it only once this cycle's level is in
    -- hand (pendingAt), and after 10 s, once the master election has settled and the brain files this
    -- unit under the right SSASS.
    if statusDue and pendingAt and brain and masterAddr and L and now - born > 10 then sendStatus() end
    repeat
      local ev, _, from, port, _, kind, a, b, c, d, e = computer.pullSignal(0)
      if ev == "modem_message" then onMessage(from, port, kind, a, b, c, d, e) end
    until not ev
  end
end
