--!nonstrict
-- Headless local CSV aggregator for rabbit/stats.
-- Watches ~/.config/rabbit/csv/*.csv (fallback: ~/.config/rabbit/activity.csv) by mtime/size
-- and publishes day + period snapshots to bar, panel, and desktop widget entries.

noctalia.setUpdateInterval(5000)

local DEFAULT_COLORS = {
  work = "#4ade80",
  slack = "#fb923c",
  total = "#93c5fd",
}

local prefs = {
  profile = "",
  mode = "day", -- "day" | "period"
  periodDays = 7, -- 7 | 14 | 30 | 0 (All)
  enabled = { work = true, slack = true, total = true },
  colors = {
    work = DEFAULT_COLORS.work,
    slack = DEFAULT_COLORS.slack,
    total = DEFAULT_COLORS.total,
  },
}

local singleDayIdx = nil
local profiles = {} -- { { name = "...", path = "..." }, ... }
local activeProfile = ""
local activePath = ""
local lastFileSig = ""

-- Aggregated state for active CSV:
-- byDay[dayIdx] = { w = sec, s = sec, hw = {24}, hs = {24} }
local byDay = {}
local minDayIdx = nil
local maxDayIdx = nil

-- ── Date & Time Math ─────────────────────────────────────────────────────────

local function daysFromCivil(y, m, d)
  if m <= 2 then
    y = y - 1
    m = m + 9
  else
    m = m - 3
  end
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * m + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

local function civilFromDays(z)
  z = z + 719468
  local era = math.floor(z / 146097)
  local doe = z - era * 146097
  local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
  local y = yoe + era * 400
  local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
  local mp = math.floor((5 * doy + 2) / 153)
  local d = doy - math.floor((153 * mp + 2) / 5) + 1
  local m = mp < 10 and (mp + 3) or (mp - 9)
  if m <= 2 then
    y = y + 1
  end
  return y, m, d
end

local function fmtDmy(dayIdx)
  local y, m, d = civilFromDays(dayIdx)
  return string.format("%02d.%02d.%04d", d, m, y)
end

local function localOffsetSec(ts)
  local z = noctalia.formatTime("%z", ts)
  if type(z) == "string" and #z >= 5 then
    local sign = z:sub(1, 1) == "-" and -1 or 1
    local hh = tonumber(z:sub(2, 3)) or 0
    local mm = tonumber(z:sub(4, 5)) or 0
    return sign * (hh * 3600 + mm * 60)
  end
  return 3 * 3600
end

local function todayDayIdx()
  local y = tonumber(noctalia.formatTime("%Y")) or 2026
  local m = tonumber(noctalia.formatTime("%m")) or 1
  local d = tonumber(noctalia.formatTime("%d")) or 1
  return daysFromCivil(y, m, d)
end

local function parseIsoUnix(s, fallbackOff)
  if type(s) ~= "string" then
    return nil
  end
  s = noctalia.string.trim(s)
  local y, mo, d, hh, mm, ss, rest = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
  if not y then
    return nil
  end
  -- Strip optional fractional seconds (.123456)
  if type(rest) == "string" and rest:sub(1, 1) == "." then
    rest = rest:gsub("^%.%d+", "")
  end
  local days = daysFromCivil(tonumber(y), tonumber(mo), tonumber(d))
  local utcGuess = days * 86400 + tonumber(hh) * 3600 + tonumber(mm) * 60 + tonumber(ss)
  if rest == "Z" or rest == "z" then
    return utcGuess
  end
  local zs, zh, zm = rest:match("^([%+%-])(%d%d):?(%d%d)$")
  if zs then
    local off = (zs == "-" and -1 or 1) * (tonumber(zh) * 3600 + tonumber(zm) * 60)
    return utcGuess - off
  end
  return utcGuess - fallbackOff
end

local function fmtShortBar(sec)
  sec = math.max(0, math.floor(sec + 0.5))
  local h = math.floor(sec / 3600)
  local m = math.floor((sec % 3600) / 60)
  if h > 0 then
    return m > 0 and string.format("%dh %02dm", h, m) or string.format("%dh", h)
  end
  return string.format("%dm", m)
end

-- ── Preferences Persistence ──────────────────────────────────────────────────

local function prefsPath()
  local dir = noctalia.pluginDataDir()
  if type(dir) == "string" and dir ~= "" then
    return dir .. "/prefs.json"
  end
  return "~/.config/rabbit/stats_prefs.json"
end

local function loadPrefs()
  local raw = noctalia.readFile(prefsPath())
  if not raw or raw == "" then
    return
  end
  local data = noctalia.json.decode(raw)
  if type(data) ~= "table" then
    return
  end
  if type(data.profile) == "string" then
    prefs.profile = data.profile
  end
  if data.mode == "day" or data.mode == "period" then
    prefs.mode = data.mode
  end
  if type(data.periodDays) == "number" then
    prefs.periodDays = data.periodDays
  end
  if type(data.enabled) == "table" then
    for _, k in ipairs({ "work", "slack", "total" }) do
      if type(data.enabled[k]) == "boolean" then
        prefs.enabled[k] = data.enabled[k]
      end
    end
  end
  if type(data.colors) == "table" then
    for _, k in ipairs({ "work", "slack", "total" }) do
      local c = data.colors[k]
      if type(c) == "string" and c:match("^#%x%x%x%x%x%x$") then
        prefs.colors[k] = c
      end
    end
  end
end

local function savePrefs()
  local encoded = noctalia.json.encode(prefs, true)
  if encoded then
    noctalia.writeFile(prefsPath(), encoded .. "\n")
  end
end

-- ── CSV Discovery & Aggregation ──────────────────────────────────────────────

local function getCsvDir()
  local cfg = noctalia.getConfig("csv_dir")
  if type(cfg) == "string" and noctalia.string.trim(cfg) ~= "" then
    return noctalia.string.trim(cfg)
  end
  return "~/.config/rabbit/csv"
end

local function discoverProfiles()
  local dir = getCsvDir()
  local entries = noctalia.listDir(dir)
  local found = {}
  if type(entries) == "table" then
    table.sort(entries)
    for _, fname in ipairs(entries) do
      local stem = fname:match("^([a-zA-Z0-9_%-]+)%.csv$")
      if stem then
        table.insert(found, { name = stem, path = dir .. "/" .. fname })
      end
    end
  end
  if #found == 0 and noctalia.fileExists("~/.config/rabbit/activity.csv") then
    table.insert(found, { name = "local", path = "~/.config/rabbit/activity.csv" })
  end
  profiles = found

  if #profiles == 0 then
    activeProfile = ""
    activePath = ""
    return
  end

  local chosen = profiles[1]
  for _, p in ipairs(profiles) do
    if p.name == prefs.profile then
      chosen = p
      break
    end
  end
  activeProfile = chosen.name
  activePath = chosen.path
end

local function ensureDaySlot(dayIdx)
  local slot = byDay[dayIdx]
  if not slot then
    local hw = table.create(24, 0)
    local hs = table.create(24, 0)
    slot = { w = 0, s = 0, hw = hw, hs = hs }
    byDay[dayIdx] = slot
  end
  return slot
end

local function parseAndAggregate(csvText)
  byDay = {}
  minDayIdx = nil
  maxDayIdx = nil

  if type(csvText) ~= "string" or csvText == "" then
    return
  end

  local off = localOffsetSec()
  local cStart, cEnd, cKind = nil, nil, nil
  local headerParsed = false

  for line in csvText:gmatch("[^\r\n]+") do
    if line ~= "" then
      local cols = {}
      for field in (line .. ","):gmatch("([^,]*),") do
        table.insert(cols, noctalia.string.trim(field:gsub('^"(.*)"$', "%1")))
      end

      if not headerParsed then
        headerParsed = true
        for i, h in ipairs(cols) do
          local low = h:lower()
          if low == "start" or low == "begin" then
            cStart = i
          elseif low == "end" then
            cEnd = i
          elseif low == "kind" then
            cKind = i
          end
        end
        if not cStart or not cEnd then
          return
        end
      else
        local a = parseIsoUnix(cols[cStart], off)
        local b = parseIsoUnix(cols[cEnd], off)
        if a and b and b > a and (b - a) <= 86400 * 7 then
          local kindRaw = cKind and cols[cKind] and cols[cKind]:lower() or "work"
          local isSlack = (kindRaw == "slack")
          local la = a + off
          local lb = b + off
          local cur = la
          while cur < lb do
            local bucketStart = math.floor(cur / 3600) * 3600
            local bucketEnd = bucketStart + 3600
            local nxt = math.min(lb, bucketEnd)
            local dur = nxt - cur
            if dur > 0 then
              local dIdx = math.floor(bucketStart / 86400)
              local hIdx = math.floor((bucketStart % 86400) / 3600) + 1
              local slot = ensureDaySlot(dIdx)
              if isSlack then
                slot.s = slot.s + dur
                slot.hs[hIdx] = slot.hs[hIdx] + dur
              else
                slot.w = slot.w + dur
                slot.hw[hIdx] = slot.hw[hIdx] + dur
              end
              if not minDayIdx or dIdx < minDayIdx then
                minDayIdx = dIdx
              end
              if not maxDayIdx or dIdx > maxDayIdx then
                maxDayIdx = dIdx
              end
            end
            cur = nxt
          end
        end
      end
    end
  end
end

-- ── State Snapshot Broadcast ─────────────────────────────────────────────────

local function publish()
  local tIdx = todayDayIdx()
  if not singleDayIdx then
    singleDayIdx = tIdx
  end

  local todaySlot = byDay[tIdx]
  local wToday = todaySlot and todaySlot.w or 0
  local sToday = todaySlot and todaySlot.s or 0
  noctalia.state.set("stats.bar", {
    workToday = wToday,
    slackToday = sToday,
    totalToday = wToday + sToday,
    label = fmtShortBar(wToday),
    dateFmt = fmtDmy(tIdx),
  })

  local dayHours = table.create(24)
  local daySlot = byDay[singleDayIdx]
  local dayW, dayS = 0, 0
  for h = 1, 24 do
    local w = daySlot and daySlot.hw[h] or 0
    local s = daySlot and daySlot.hs[h] or 0
    dayW = dayW + w
    dayS = dayS + s
    dayHours[h] = { w = w, s = s }
  end

  local toIdx = tIdx
  local fromIdx
  if prefs.periodDays == 0 then
    fromIdx = minDayIdx and math.min(minDayIdx, toIdx) or toIdx
  else
    local span = math.max(1, prefs.periodDays)
    fromIdx = toIdx - span + 1
    if minDayIdx and fromIdx < minDayIdx then
      fromIdx = minDayIdx
    end
  end

  local pDays = {}
  local pWork = {}
  local pSlack = {}
  local perW, perS = 0, 0
  for d = fromIdx, toIdx do
    local sl = byDay[d]
    local w = sl and sl.w or 0
    local s = sl and sl.s or 0
    perW = perW + w
    perS = perS + s
    table.insert(pDays, fmtDmy(d))
    table.insert(pWork, w)
    table.insert(pSlack, s)
  end

  local nDays = math.max(1, toIdx - fromIdx + 1)
  local wSum = prefs.mode == "day" and dayW or perW
  local sSum = prefs.mode == "day" and dayS or perS

  noctalia.state.set("stats.view", {
    hasData = #profiles > 0,
    profile = activeProfile,
    profileCount = #profiles,
    sinceFmt = minDayIdx and fmtDmy(minDayIdx) or "",
    mode = prefs.mode,
    periodDays = prefs.periodDays,
    enabled = {
      work = prefs.enabled.work,
      slack = prefs.enabled.slack,
      total = prefs.enabled.total,
    },
    colors = {
      work = prefs.colors.work,
      slack = prefs.colors.slack,
      total = prefs.colors.total,
    },
    singleDateFmt = fmtDmy(singleDayIdx),
    isToday = (singleDayIdx == tIdx),
    wSum = wSum,
    sSum = sSum,
    tSum = wSum + sSum,
    nDays = prefs.mode == "day" and 1 or nDays,
    dayHours = dayHours,
    period = {
      days = pDays,
      work = pWork,
      slack = pSlack,
      fromFmt = fmtDmy(fromIdx),
      toFmt = fmtDmy(toIdx),
    },
  })
end

local function pollCsv(force)
  local prevToday = singleDayIdx
  local tIdx = todayDayIdx()
  discoverProfiles()

  if activePath == "" then
    if force or lastFileSig ~= "NONE:" .. tostring(tIdx) then
      lastFileSig = "NONE:" .. tostring(tIdx)
      byDay = {}
      minDayIdx = nil
      maxDayIdx = nil
      publish()
    end
    return
  end

  local info = noctalia.fileInfo(activePath)
  local sig = info
      and string.format("%s:%d:%d:%d", activePath, info.size or 0, info.mtime or 0, tIdx)
      or ("MISSING:" .. activePath .. ":" .. tostring(tIdx))

  if not force and sig == lastFileSig then
    return
  end
  lastFileSig = sig

  -- Roll singleDayIdx forward across midnight if user was viewing yesterday as "today"
  if prevToday and prevToday == tIdx - 1 then
    singleDayIdx = tIdx
  end

  local text = noctalia.readFile(activePath)
  parseAndAggregate(text or "")
  publish()
end

-- ── Init & Command Handling ──────────────────────────────────────────────────

loadPrefs()
singleDayIdx = todayDayIdx()
pollCsv(true)

noctalia.state.watch("stats.cmd", function(cmd)
  if type(cmd) ~= "table" then
    return
  end
  local op = cmd.op
  if op == "SET_MODE" then
    if cmd.mode == "day" or cmd.mode == "period" then
      prefs.mode = cmd.mode
      savePrefs()
      publish()
    end
  elseif op == "STEP_DAY" then
    local delta = tonumber(cmd.delta) or 0
    singleDayIdx = (singleDayIdx or todayDayIdx()) + delta
    publish()
  elseif op == "TODAY" then
    singleDayIdx = todayDayIdx()
    publish()
  elseif op == "SET_PERIOD" then
    local d = tonumber(cmd.days)
    if d == 7 or d == 14 or d == 30 or d == 0 then
      prefs.periodDays = d
      savePrefs()
      publish()
    end
  elseif op == "TOGGLE_SERIES" then
    local k = cmd.series
    if k == "work" or k == "slack" or k == "total" then
      prefs.enabled[k] = not prefs.enabled[k]
      savePrefs()
      publish()
    end
  elseif op == "SET_COLOR" then
    local k = cmd.series
    local c = cmd.color
    if (k == "work" or k == "slack" or k == "total") and type(c) == "string" and c:match("^#%x%x%x%x%x%x$") then
      prefs.colors[k] = c:lower()
      savePrefs()
      publish()
    end
  elseif op == "CYCLE_PROFILE" then
    discoverProfiles()
    if #profiles > 1 then
      local idx = 1
      for i, p in ipairs(profiles) do
        if p.name == activeProfile then
          idx = (i % #profiles) + 1
          break
        end
      end
      prefs.profile = profiles[idx].name
      savePrefs()
      pollCsv(true)
    end
  elseif op == "REFRESH" then
    pollCsv(true)
  end
end)

function update()
  pollCsv(false)
end

function onConfigChanged()
  pollCsv(true)
end

function onIpc(event, _payload)
  if event == "refresh" then
    pollCsv(true)
  elseif event == "day" then
    prefs.mode = "day"
    savePrefs()
    publish()
  elseif event == "period" then
    prefs.mode = "period"
    savePrefs()
    publish()
  end
end
