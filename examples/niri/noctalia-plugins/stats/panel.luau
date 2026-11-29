--!nonstrict
-- Interactive attached panel for rabbit/stats.

local card = require("./card.luau")

local view = nil
local cmdSeq = 0
local uiState = {
  isPanel = true,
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
  onRefresh = "onRefresh",
  onCycleProfile = "onCycleProfile",
  onToggleWork = "onToggleWork",
  onToggleSlack = "onToggleSlack",
  onToggleTotal = "onToggleTotal",
  onSwatchWork = "onSwatchWork",
  onSwatchSlack = "onSwatchSlack",
  onSwatchTotal = "onSwatchTotal",
  onColorPick = "onColorPick",
  onClosePicker = "onClosePicker",
}

render = function()
  panel.render(card.render(view, uiState, handlers))
end

function onOpen(_ctx)
  uiState.pickerSeries = nil
  view = noctalia.state.get("stats.view")
  sendCmd("REFRESH")
  render()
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

function onRefresh()
  sendCmd("REFRESH")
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

local function togglePicker(series)
  if uiState.pickerSeries == series then
    uiState.pickerSeries = nil
  else
    uiState.pickerSeries = series
  end
  render()
end

function onSwatchWork()
  togglePicker("work")
end

function onSwatchSlack()
  togglePicker("slack")
end

function onSwatchTotal()
  togglePicker("total")
end

function onColorPick(hex)
  if uiState.pickerSeries and type(hex) == "string" then
    sendCmd("SET_COLOR", { series = uiState.pickerSeries, color = hex })
  end
end

function onClosePicker()
  uiState.pickerSeries = nil
  render()
end
