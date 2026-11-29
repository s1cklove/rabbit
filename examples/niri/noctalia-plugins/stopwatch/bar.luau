--!nonstrict
-- Status bar widget for rabbit/stopwatch.
-- Shows live elapsed stopwatch time when active; click opens the panel.

local running = false
local sessionActive = false
local barFormatted = "00:00"
local isVertical = false

local function render()
  local showWhenIdle = noctalia.getConfig("show_when_idle") ~= false

  if not sessionActive and not showWhenIdle then
    barWidget.setVisible(false)
    return
  end
  barWidget.setVisible(true)

  local glyph = running and "player-play" or (sessionActive and "player-pause" or "clock")
  local color = running and "primary" or (sessionActive and "on_surface" or "on_surface_variant")

  if isVertical or not sessionActive then
    barWidget.render(ui.row({ align = "center" }, {
      ui.glyph({ name = glyph, color = color }),
    }))
    return
  end

  barWidget.render(ui.row({ gap = 6, align = "center" }, {
    ui.glyph({ name = glyph, color = color }),
    ui.label({ text = barFormatted, fontWeight = "semibold", color = color }),
  }))
end

function update()
  isVertical = barWidget.isVertical()
  running = noctalia.state.get("sw.running") == true
  sessionActive = noctalia.state.get("sw.sessionActive") == true
  barFormatted = noctalia.state.get("sw.barFormatted") or "00:00"
  render()
end

noctalia.state.watch("sw.running", function(v)
  running = v == true
  render()
end)

noctalia.state.watch("sw.sessionActive", function(v)
  sessionActive = v == true
  render()
end)

noctalia.state.watch("sw.barFormatted", function(v)
  if type(v) == "string" then
    barFormatted = v
    if sessionActive then
      render()
    end
  end
end)

function onClick()
  noctalia.togglePanel("rabbit/stopwatch:panel")
end
