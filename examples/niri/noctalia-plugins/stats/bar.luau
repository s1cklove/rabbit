--!nonstrict
-- Status bar widget for rabbit/stats.
-- Displays chart icon + today's accumulated work time; click toggles the stats panel.

local card = require("./card.luau")

local isVertical = false
local barData = {
  workToday = 0,
  slackToday = 0,
  totalToday = 0,
  label = "0m",
  dateFmt = "",
}

local function render()
  local showLabel = noctalia.getConfig("show_label") ~= false
  local active = (barData.workToday or 0) > 0

  if barData.dateFmt ~= "" then
    barWidget.setTooltip({
      { key = "Date", value = barData.dateFmt },
      { key = "Work", value = card.fmtDur(barData.workToday) },
      { key = "Slack", value = card.fmtDur(barData.slackToday) },
      { key = "Total", value = card.fmtDur(barData.totalToday) },
    })
  end

  local color = active and "on_surface" or "on_surface_variant"
  if isVertical or not showLabel then
    barWidget.render(ui.row({ align = "center" }, {
      ui.glyph({ name = "chart-bar", color = color }),
    }))
    return
  end

  barWidget.render(ui.row({ gap = 6, align = "center" }, {
    ui.glyph({ name = "chart-bar", color = active and "primary" or color }),
    ui.label({
      text = barData.label or "0m",
      fontWeight = "light",
      color = color,
    }),
  }))
end

function update()
  isVertical = barWidget.isVertical()
  local st = noctalia.state.get("stats.bar")
  if type(st) == "table" then
    barData = st
  end
  render()
end

noctalia.state.watch("stats.bar", function(v)
  if type(v) == "table" then
    barData = v
    render()
  end
end)

function onClick()
  noctalia.togglePanel("rabbit/stats:panel")
end
