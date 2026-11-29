--!nonstrict
-- Desktop widget for rabbit/stats (pinned to wallpaper layer).

local card = require("./card.luau")

local view = nil
local cmdSeq = 0
local uiState = {
  isPanel = false,
  hoverHour = nil,
  hoverDayIdx = nil,
  pickerSeries = nil,
}

local function sendCmd(op, extra)
  cmdSeq = cmdSeq + 1
  local payload = { op = op, seq = cmdSeq }
  if extra then
    for k, v in pairs(extra) do
      payload[k] = v
    end
  end
  noctalia.state.set("stats.cmd", payload)
end

local render

local handlers = {
  onModeDay = "onModeDay",
  onModePeriod = "onModePeriod",
  onPrevDay = "onPrevDay",
  onNextDay = "onNextDay",
  onToday = "onToday",
  onP7 = "onP7",
  onP14 = "onP14",
  onP30 = "onP30",
  onPAll = "onPAll",
  onCycleProfile = "onCycleProfile",
  onToggleWork = "onToggleWork",
  onToggleSlack = "onToggleSlack",
  onToggleTotal = "onToggleTotal",
  onHourHover = "onHourHover",
  onGraphMove = "onGraphMove",
  onGraphLeave = "onGraphLeave",
}

render = function()
  desktopWidget.render(card.render(view, uiState, handlers))
end

noctalia.state.watch("stats.view", function(v)
  if type(v) == "table" then
    view = v
    render()
  end
end)

function onModeDay()
  uiState.hoverHour = nil
  uiState.hoverDayIdx = nil
  sendCmd("SET_MODE", { mode = "day" })
end

function onModePeriod()
  uiState.hoverHour = nil
  uiState.hoverDayIdx = nil
  sendCmd("SET_MODE", { mode = "period" })
end

function onPrevDay()
  sendCmd("STEP_DAY", { delta = -1 })
end

function onNextDay()
  sendCmd("STEP_DAY", { delta = 1 })
end

function onToday()
  sendCmd("TODAY")
end

function onP7()
  sendCmd("SET_PERIOD", { days = 7 })
end

function onP14()
  sendCmd("SET_PERIOD", { days = 14 })
end

function onP30()
  sendCmd("SET_PERIOD", { days = 30 })
end

function onPAll()
  sendCmd("SET_PERIOD", { days = 0 })
end

function onCycleProfile()
  sendCmd("CYCLE_PROFILE")
end

function onToggleWork()
  sendCmd("TOGGLE_SERIES", { series = "work" })
end

function onToggleSlack()
  sendCmd("TOGGLE_SERIES", { series = "slack" })
end

function onToggleTotal()
  sendCmd("TOGGLE_SERIES", { series = "total" })
end

function onHourHover(stateStr, key)
  local h = tonumber(tostring(key or ""):match("^hr%-(%d+)$"))
  local nextH = (stateStr == "true") and h or (uiState.hoverHour == h and nil or uiState.hoverHour)
  if nextH ~= uiState.hoverHour then
    uiState.hoverHour = nextH
    render()
  end
end

function onGraphMove(normX, _normY)
  if not view or not view.period then
    return
  end
  local n = #view.period.days
  if n == 0 then
    return
  end
  local x = math.clamp(tonumber(normX) or 0, 0, 1)
  local idx = (n == 1) and 1 or math.clamp(math.floor(x * (n - 1) + 0.5) + 1, 1, n)
  if idx ~= uiState.hoverDayIdx then
    uiState.hoverDayIdx = idx
    render()
  end
end

function onGraphLeave()
  if uiState.hoverDayIdx ~= nil then
    uiState.hoverDayIdx = nil
    render()
  end
end

view = noctalia.state.get("stats.view")
render()
