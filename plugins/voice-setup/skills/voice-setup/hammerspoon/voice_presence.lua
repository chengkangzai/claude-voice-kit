-- Presence for Claude Code voice: present / away / dnd.
--  * Auto-away after IDLE_LIMIT with no keyboard/mouse AND no voice reply from you.
--  * ⌃⌥A toggles away by hand (or say "brb" to a session; it runs `away on`).
--  * Back = any keyboard/mouse input after away began (15 s grace, so the key
--    press that set away doesn't count). Then the inbox digest is read out.
--  * The digest also plays on your first input after DND ends.
-- State lives in flag files (~/.voicemode/away, ~/.voicemode/dnd) shared with
-- the guard, the CLI (`away`, `dnd`, `presence`) and the sessions.

local M = {}

local HOME = os.getenv("HOME")
local AWAY = HOME .. "/.voicemode/away"
local DND = HOME .. "/.voicemode/dnd"
local INBOX = HOME .. "/.voicemode/inbox"
local SPEAK = HOME .. "/.voicemode/bin/inbox-catchup"
M.IDLE_LIMIT = 60 * 60   -- s without keyboard/mouse/voice before auto-away
local GRACE = 15         -- s after away starts during which input doesn't count
local ACTIVE = 5         -- s: input this recent = you're at the Mac

local lastUserVoice = hs.timer.secondsSinceEpoch()
local lastDigestTry = 0
local digestTask = nil

local function exists(p) return hs.fs.attributes(p) ~= nil end
function M.away() return exists(AWAY) end
function M.dnd() return exists(DND) end

function M.pending()
  local n = 0
  if exists(INBOX) then
    for f in hs.fs.dir(INBOX) do if f:match("%.json$") then n = n + 1 end end
  end
  return n
end

local function setAway(on, reason)
  if on then
    local fh = io.open(AWAY, "w"); fh:write((reason or "manual") .. "\n"); fh:close()
  else
    os.remove(AWAY)
  end
  if M.onChange then pcall(M.onChange) end
end

-- called by the overlay when you answer a session by voice
function M.userSpoke() lastUserVoice = hs.timer.secondsSinceEpoch() end

-- Home LAN: every HOME_POLL s ask a presence probe on the home network
-- (~/.voicemode/home-presence: "<url> <person>", e.g. a homelan /api/people
-- endpoint returning {"people":[{"name":..,"is_home":bool}]}) whether your phone is
-- home. Needs Hammerspoon allowed under Privacy & Security > Local Network.
-- Leaving home -> away (reason "left-home") once the Mac has been idle HOME_IDLE s;
-- coming home clears only that away. No config, request fails (Mac off the home
-- LAN, probe down) or unexpected JSON = unknown = no change.
local HOME_CFG = HOME .. "/.voicemode/home-presence"
local HOME_POLL, HOME_IDLE = 60, 120
local homeState = nil      -- true / false / nil (unknown)
local leavePending = false -- left home, away not applied yet (you were at the Mac)
local lastHomePoll = 0

local function awayReason()
  local fh = io.open(AWAY, "r")
  if not fh then return nil end
  local r = fh:read("l") or ""; fh:close()
  return r
end

local function onHome(home)
  if home == nil or home == homeState then return end
  local first = homeState == nil
  homeState = home
  print("voice_presence: home=" .. tostring(home))
  if home then
    leavePending = false
    if not first and awayReason() == "left-home" then
      setAway(false)
      hs.alert.show("🏠 You're home: voice back on", 1.5)
    end
  else
    leavePending = true
  end
end

local function pollHome()
  local fh = io.open(HOME_CFG, "r")
  if not fh then return end
  local url, person = (fh:read("l") or ""):match("^(%S+)%s+(.-)%s*$")
  fh:close()
  if not url or person == "" then return end
  if M.homeTask and M.homeTask:isRunning() then return end
  -- keep the task referenced (M.homeTask) or GC can kill the callback
  M.homeTask = hs.task.new("/usr/bin/curl", function(code, out)
    if code ~= 0 then return end
    local ok, d = pcall(hs.json.decode, out or "")
    if not ok or type(d) ~= "table" or type(d.people) ~= "table" then return end
    for _, p in ipairs(d.people) do
      if type(p) == "table" and p.name == person and type(p.is_home) == "boolean" then
        pcall(onHome, p.is_home)
        return
      end
    end
  end, { "-s", "-f", "-m", "5", "--noproxy", "*", url })
  M.homeTask:start()
end

local function homeTick(now, idle)
  if now - lastHomePoll >= HOME_POLL then lastHomePoll = now; pollHome() end
  if leavePending and homeState == false then
    if M.away() or M.dnd() then
      leavePending = false -- already quiet; don't stack a second away on top
    elseif idle >= HOME_IDLE then
      leavePending = false
      setAway(true, "left-home")
      hs.alert.show("💤 Phone left home: away. Updates go to Telegram", 2)
    end
  end
end

-- test hook: voicePresence.fakeHome(false) / (true)
function M.fakeHome(v) onHome(v) end

local function runDigest()
  if digestTask and digestTask:isRunning() then return end
  lastDigestTry = hs.timer.secondsSinceEpoch()
  if M.onSpeakStart then pcall(M.onSpeakStart) end
  digestTask = hs.task.new(SPEAK, function()
    if M.onSpeakEnd then pcall(M.onSpeakEnd) end
    if M.onChange then pcall(M.onChange) end
  end)
  digestTask:start()
end

local function tick()
  local now = hs.timer.secondsSinceEpoch()
  local idle = hs.host.idleTime()
  homeTick(now, idle)
  local away, dnd = M.away(), M.dnd()

  local onCall = false
  if away then
    local fh = io.open(AWAY, "r")
    if fh then onCall = (fh:read("l") or ""):match("^jarvis%-call") ~= nil; fh:close() end
  end
  if away and onCall then
    -- on a Jarvis phone call: Jarvis clears this when the call ends
  elseif away then
    local since = hs.fs.attributes(AWAY, "modification") or now
    -- input that happened after away began (+grace) = you're back
    if idle < ACTIVE and now - since > GRACE and (now - idle) > since + GRACE then
      setAway(false)
      hs.alert.show("👋 Welcome back" .. (M.pending() > 0 and string.format(" · %d waiting", M.pending()) or ""), 1.5)
      away = false
    end
  elseif not dnd then
    local quietFor = math.min(idle, now - lastUserVoice)
    if quietFor >= M.IDLE_LIMIT then setAway(true, "auto") return end
  end

  -- read the inbox once you're present and actually at the Mac
  if not away and not dnd and idle < ACTIVE and M.pending() > 0 and now - lastDigestTry > 60 then
    runDigest()
  end
end

function M.start()
  M.timer = hs.timer.doEvery(2, function() local ok, e = pcall(tick); if not ok then print("voice_presence: " .. tostring(e)) end end)
  M.key = hs.hotkey.bind({ "ctrl", "alt" }, "a", function()
    local on = not M.away()
    setAway(on, "manual")
    hs.alert.closeAll(0)
    hs.alert.show(on and "💤 Away: Claude will queue messages" or "👋 Back", 1.2)
  end)
end

function M.status()
  if M.dnd() then return "dnd" elseif M.away() then return "away" else return "present" end
end

function M.state()
  return string.format("status=%s pending=%d idle=%.0fs sinceVoice=%.0fs limit=%ds home=%s leavePending=%s",
    M.status(), M.pending(), hs.host.idleTime(), hs.timer.secondsSinceEpoch() - lastUserVoice, M.IDLE_LIMIT,
    tostring(homeState), tostring(leavePending))
end

return M
