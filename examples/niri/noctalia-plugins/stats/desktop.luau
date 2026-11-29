--!nonstrict
-- Desktop widget for rabbit/stats (pinned to wallpaper layer).

local card = require("./card.luau")

local view = nil
local cmdSeq = 0
local uiState = {
  isPanel = false,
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
  sendCmd("SET_MODE", { mode = "day" })
end

function onModePeriod()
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

view = noctalia.state.get("stats.view")
render()
