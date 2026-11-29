--!nonstrict
-- Zero-text stopwatch headless service for rabbit.
-- Persists running state across restarts, logs intervals to CSV, and notifies rabbit tracker.

noctalia.setUpdateInterval(250)

local RESUME_GAP_SEC = 5 * 60
local STALE_SESSION_SEC = 12 * 3600
local HEARTBEAT_MS = 15000

local STATE_PATH = "~/.config/rabbit/timer_state.json"

local running = false
local sessionActive = false
local accumulated = 0.0
local sessionStartWall = 0
local segStartWall = 0
local segStartMs = 0
local lastHeartbeatMs = 0
local lastPublishedHms = ""

local function getLogPath()
  local p = noctalia.getConfig("log_path")
  if type(p) == "string" and p ~= "" then
    return p
  end
  return "~/.config/rabbit/timer_log.csv"
end

local function parentDir(path)
  local expanded = noctalia.expandPath(path)
  local dir = expanded:match("^(.*)/[^/]+$")
  return dir or "~/.config/rabbit"
end

local function nowSec()
  return tonumber(noctalia.formatTime("%s")) or 0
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

local function fmtIso(ts)
  local base = noctalia.formatTime("%Y-%m-%dT%H:%M:%S", ts)
  local z = noctalia.formatTime("%z", ts)
  if type(z) == "string" and #z == 5 then
    return base .. z:sub(1, 3) .. ":" .. z:sub(4, 5)
  end
  return base .. "+03:00"
end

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

local function parseTimestamp(s)
  if type(s) ~= "string" then
    return nil
  end
  s = noctalia.string.trim(s)
  local y, mo, d, hh, mm, ss, rest = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
  if not y then
    return nil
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
  return utcGuess - localOffsetSec(utcGuess)
end

local function fmtHms(sec)
  local s = math.max(0, math.floor(sec))
  local h = math.floor(s / 3600)
  local m = math.floor((s % 3600) / 60)
  local r = s % 60
  return string.format("%02d:%02d:%02d", h, m, r)
end

local function fmtBarTime(sec)
  local s = math.max(0, math.floor(sec))
  local h = math.floor(s / 3600)
  local m = math.floor((s % 3600) / 60)
  local r = s % 60
  if h > 0 then
    return string.format("%d:%02d:%02d", h, m, r)
  end
  return string.format("%02d:%02d", m, r)
end

local function fmtHm(ts)
  return noctalia.formatTime("%H:%M", ts)
end

local function fmtDurationSpan(sec)
  local m = math.max(1, math.floor((sec / 60) + 0.5))
  return string.format("%02d:%02d", math.floor(m / 60), m % 60)
end

local function pingTracker()
  local body = noctalia.json.encode({ running = running, segStart = segStartWall }) or "{}"
  noctalia.http({
    url = "http://127.0.0.1:43119/timer",
    method = "POST",
    headers = {
      "Content-Type: application/json",
      "X-Rabbit-Ext: 1",
    },
    body = body,
  }, function(_resp) end)
end

-- ── CSV Helpers ──────────────────────────────────────────────────────────────

local function parseCsv(text)
  local rows = {}
  local row = {}
  local field = {}
  local inQuotes = false
  local i = 1
  local n = #text

  local function finishRow()
    table.insert(row, table.concat(field))
    field = {}
    local nonEmpty = false
    for _, v in ipairs(row) do
      if v ~= "" then
        nonEmpty = true
        break
      end
    end
    if nonEmpty then
      table.insert(rows, row)
    end
    row = {}
  end

  while i <= n do
    local ch = text:sub(i, i)
    if inQuotes then
      if ch == '"' then
        if i < n and text:sub(i + 1, i + 1) == '"' then
          table.insert(field, '"')
          i = i + 1
        else
          inQuotes = false
        end
      else
        table.insert(field, ch)
      end
    else
      if ch == '"' then
        inQuotes = true
      elseif ch == "," then
        table.insert(row, table.concat(field))
        field = {}
      elseif ch == "\n" then
        finishRow()
      elseif ch == "\r" then
        if i < n and text:sub(i + 1, i + 1) == "\n" then
          i = i + 1
        end
        finishRow()
      else
        table.insert(field, ch)
      end
    end
    i = i + 1
  end
  if #field > 0 or #row > 0 then
    finishRow()
  end
  return rows
end

local function formatCsvLine(sessionTs, startTs, endTs)
  return string.format("%s,%s,%s,—", fmtIso(sessionTs), fmtIso(startTs), fmtIso(endTs))
end

local function writeAtomic(path, content)
  noctalia.mkdirAll(parentDir(path))
  local tmp = path .. ".tmp"
  local ok = noctalia.writeFile(tmp, content)
  if ok then
    noctalia.renameFile(tmp, path)
  end
end

local function appendLog(sessionTs, startTs, endTs)
  local path = getLogPath()
  noctalia.mkdirAll(parentDir(path))
  local existing = noctalia.readFile(path)
  local row = formatCsvLine(sessionTs, startTs, endTs) .. "\n"
  if not existing or existing == "" then
    writeAtomic(path, "session_start,start,end,task\n" .. row)
  else
    if existing:sub(-1) ~= "\n" then
      existing = existing .. "\n"
    end
    writeAtomic(path, existing .. row)
  end
end

local function insertLog(sessionTs, startTs, endTs)
  local path = getLogPath()
  local existing = noctalia.readFile(path)
  if not existing or existing == "" then
    appendLog(sessionTs, startTs, endTs)
    return
  end
  local rows = parseCsv(existing)
  if #rows == 0 then
    appendLog(sessionTs, startTs, endTs)
    return
  end
  local header = rows[1]
  local cStart = nil
  for idx, name in ipairs(header) do
    if noctalia.string.trim(name) == "start" then
      cStart = idx
      break
    end
  end
  if not cStart then
    appendLog(sessionTs, startTs, endTs)
    return
  end

  local lines = {}
  for line in existing:gmatch("[^\r\n]+") do
    if line ~= "" then
      table.insert(lines, line)
    end
  end
  local newLine = formatCsvLine(sessionTs, startTs, endTs)
  local insertIdx = #lines + 1
  for i = 2, #lines do
    local parsed = parseCsv(lines[i])[1]
    if parsed and parsed[cStart] then
      local rowTs = parseTimestamp(parsed[cStart])
      if rowTs and rowTs > startTs then
        insertIdx = i
        break
      end
    end
  end
  table.insert(lines, insertIdx, newLine)
  writeAtomic(path, table.concat(lines, "\n") .. "\n")
end

local function loadIntervals()
  local text = noctalia.readFile(getLogPath())
  if not text or text == "" then
    return {}
  end
  local rows = parseCsv(text)
  if #rows < 2 then
    return {}
  end
  local header = rows[1]
  local cB, cE = nil, nil
  for idx, name in ipairs(header) do
    local k = noctalia.string.trim(name)
    if k == "start" then
      cB = idx
    elseif k == "end" then
      cE = idx
    end
  end
  if not cB or not cE then
    return {}
  end
  local out = {}
  for i = 2, #rows do
    local r = rows[i]
    local b = parseTimestamp(r[cB] or "")
    local e = parseTimestamp(r[cE] or "")
    if b and e and e > b then
      table.insert(out, { b, e })
    end
  end
  return out
end

-- ── Persistence ──────────────────────────────────────────────────────────────

local function currentElapsed()
  if running then
    return accumulated + math.max(0, (noctalia.nowMs() - segStartMs) / 1000.0)
  end
  return accumulated
end

local function persistState(aliveOverride)
  local alive = aliveOverride or nowSec()
  local data = {
    sessionActive = sessionActive,
    running = running,
    sessionStart = sessionStartWall,
    segStart = segStartWall,
    accumulated = accumulated,
    alive = alive,
  }
  local encoded = noctalia.json.encode(data, true)
  if encoded then
    writeAtomic(STATE_PATH, encoded .. "\n")
  end
  lastHeartbeatMs = noctalia.nowMs()
end

local function restoreState()
  local raw = noctalia.readFile(STATE_PATH)
  if not raw or raw == "" then
    return
  end
  local s = noctalia.json.decode(raw)
  if type(s) ~= "table" or not s.sessionActive then
    return
  end
  local now = nowSec()
  local alive = tonumber(s.alive) or now
  local gap = math.max(0, now - alive)
  sessionActive = true
  sessionStartWall = tonumber(s.sessionStart) or now
  accumulated = tonumber(s.accumulated) or 0

  if s.running then
    local segStart = tonumber(s.segStart) or alive
    if gap < RESUME_GAP_SEC then
      segStartWall = segStart
      segStartMs = noctalia.nowMs() - math.max(0, now - segStart) * 1000
      running = true
      return
    end
    local dur = alive - segStart
    if dur > 0 then
      accumulated = accumulated + dur
    end
    if dur >= 1 then
      appendLog(sessionStartWall, segStart, alive)
    end
  end
  if gap > STALE_SESSION_SEC then
    sessionActive = false
    accumulated = 0
  end
end

-- ── Manual Interval Helpers ──────────────────────────────────────────────────

local function parseHmInput(str)
  if type(str) ~= "string" then
    return nil, nil
  end
  local parts = {}
  for digits in str:gmatch("%d+") do
    table.insert(parts, digits)
  end
  local h, m = nil, nil
  if #parts == 2 then
    h = tonumber(parts[1])
    m = tonumber(parts[2])
  elseif #parts == 1 and #parts[1] >= 1 and #parts[1] <= 4 then
    local d = parts[1]
    if #d <= 2 then
      h = tonumber(d)
      m = 0
    else
      h = tonumber(d:sub(1, #d - 2))
      m = tonumber(d:sub(-2))
    end
  end
  if h and m and h >= 0 and h < 24 and m >= 0 and m < 60 then
    return h, m
  end
  return nil, nil
end

local function midnightOf(ts)
  local h = tonumber(noctalia.formatTime("%H", ts)) or 0
  local m = tonumber(noctalia.formatTime("%M", ts)) or 0
  local s = tonumber(noctalia.formatTime("%S", ts)) or 0
  return ts - (h * 3600 + m * 60 + s)
end

local function resolveManual(aH, aM, bH, bM)
  local now = nowSec()
  local endTs = midnightOf(now) + bH * 3600 + bM * 60
  if endTs > now then
    endTs = endTs - 86400
  end
  local startTs = midnightOf(endTs) + aH * 3600 + aM * 60
  if startTs == endTs then
    return nil, nil
  end
  if startTs > endTs then
    startTs = startTs - 86400
  end
  return startTs, endTs
end

local function evaluateManual(startStr, endStr)
  local aH, aM = parseHmInput(startStr)
  local bH, bM = parseHmInput(endStr)
  if not aH or not bH then
    return nil, nil, "—"
  end
  local s0, e0 = resolveManual(aH, aM, bH, bM)
  if not s0 or not e0 then
    return nil, nil, "—"
  end
  local rows = loadIntervals()
  if running then
    table.insert(rows, { segStartWall, nowSec() })
  end
  local s, e = s0, e0
  for _, iv in ipairs(rows) do
    local b, x = iv[1], iv[2]
    if b <= s and x > s and (x - s) < 60 then
      s = x
    end
    if b < e and x >= e and (e - b) < 60 then
      e = b
    end
  end
  if s >= e then
    return nil, nil, "—"
  end
  for _, iv in ipairs(rows) do
    if iv[1] < e and s < iv[2] then
      return nil, nil, string.format("%s–%s", fmtHm(iv[1]), fmtHm(iv[2]))
    end
  end
  return s, e, fmtDurationSpan(e - s)
end

local function computeAddDefaults()
  local refEnd = running and segStartWall or nowSec()
  local endFloor = math.floor(refEnd / 60) * 60
  local startDef = endFloor - 30 * 60
  local endDay = noctalia.formatTime("%Y-%m-%d", endFloor)
  local bestPrev = nil
  for _, iv in ipairs(loadIntervals()) do
    if iv[2] <= endFloor and noctalia.formatTime("%Y-%m-%d", iv[2]) == endDay then
      if not bestPrev or iv[2] > bestPrev then
        bestPrev = iv[2]
      end
    end
  end
  if bestPrev then
    local ceilPrev = math.ceil(bestPrev / 60) * 60
    if ceilPrev < endFloor then
      startDef = ceilPrev
    end
  end
  return fmtHm(startDef), fmtHm(endFloor)
end

-- ── State Broadcast & Actions ────────────────────────────────────────────────

local function publishAll()
  local el = currentElapsed()
  local hms = fmtHms(el)
  lastPublishedHms = hms
  noctalia.state.set("sw.running", running)
  noctalia.state.set("sw.sessionActive", sessionActive)
  noctalia.state.set("sw.formatted", hms)
  noctalia.state.set("sw.barFormatted", fmtBarTime(el))
end

local function endCurrentSegment()
  local now = nowSec()
  local dur = math.max(0, (noctalia.nowMs() - segStartMs) / 1000.0)
  accumulated = accumulated + dur
  if dur >= 1 and now > segStartWall then
    appendLog(sessionStartWall, segStartWall, now)
  end
end

local function doStart()
  local now = nowSec()
  if not sessionActive then
    sessionActive = true
    accumulated = 0.0
    sessionStartWall = now
  end
  segStartWall = now
  segStartMs = noctalia.nowMs()
  running = true
  persistState(now)
  pingTracker()
  publishAll()
end

local function doPause()
  if not running then
    return
  end
  endCurrentSegment()
  running = false
  persistState()
  pingTracker()
  publishAll()
end

local function doFinish()
  if running then
    endCurrentSegment()
  end
  running = false
  sessionActive = false
  accumulated = 0.0
  persistState()
  pingTracker()
  publishAll()
end

-- ── Init ─────────────────────────────────────────────────────────────────────

restoreState()
persistState()
publishAll()

noctalia.state.watch("sw.cmd", function(cmd)
  if type(cmd) ~= "table" then
    return
  end
  local op = cmd.op
  if op == "TOGGLE" then
    if running then doPause() else doStart() end
  elseif op == "FINISH" then
    doFinish()
  elseif op == "PREPARE_ADD" then
    local defS, defE = computeAddDefaults()
    local s, e, hint = evaluateManual(defS, defE)
    noctalia.state.set("sw.addValid", s ~= nil and e ~= nil)
    noctalia.state.set("sw.addHint", hint)
    noctalia.state.set("sw.addDefaults", { start = defS, finish = defE, rev = noctalia.nowMs() })
  elseif op == "EVAL_ADD" then
    local s, e, hint = evaluateManual(tostring(cmd.startStr or ""), tostring(cmd.endStr or ""))
    noctalia.state.set("sw.addValid", s ~= nil and e ~= nil)
    noctalia.state.set("sw.addHint", hint)
  elseif op == "COMMIT_ADD" then
    local s, e, hint = evaluateManual(tostring(cmd.startStr or ""), tostring(cmd.endStr or ""))
    if not s or not e then
      noctalia.state.set("sw.addValid", false)
      noctalia.state.set("sw.addHint", hint)
      return
    end
    local intoSession = (sessionActive and s >= sessionStartWall) and sessionStartWall or nil
    insertLog(intoSession or s, s, e)
    if intoSession then
      accumulated = accumulated + (e - s)
      persistState()
    end
    pingTracker()
    noctalia.state.set("sw.addSavedFlash", noctalia.nowMs())
    publishAll()
  end
end)

function update()
  if running then
    local el = currentElapsed()
    local hms = fmtHms(el)
    if hms ~= lastPublishedHms then
      lastPublishedHms = hms
      noctalia.state.set("sw.formatted", hms)
      noctalia.state.set("sw.barFormatted", fmtBarTime(el))
    end
    if noctalia.nowMs() - lastHeartbeatMs >= HEARTBEAT_MS then
      persistState()
    end
  end
end

function onIpc(event, _payload)
  if event == "toggle" then
    if running then doPause() else doStart() end
  elseif event == "start" and not running then
    doStart()
  elseif event == "pause" and running then
    doPause()
  elseif event == "stop" or event == "finish" then
    doFinish()
  end
end

function onExit(_signal, _reason)
  if running then
    endCurrentSegment()
    segStartWall = nowSec()
    segStartMs = noctalia.nowMs()
  end
  persistState()
end
