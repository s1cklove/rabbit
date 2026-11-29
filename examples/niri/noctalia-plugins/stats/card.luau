--!nonstrict
-- Shared declarative UI renderer for rabbit/stats (used by both panel.luau and desktop.luau).

local M = {}

local SWATCH_PRESETS = {
  "#4ade80", "#34d399", "#22d3ee", "#93c5fd",
  "#818cf8", "#c084fc", "#f472b6", "#fb923c",
  "#facc15", "#f87171", "#e2e8f0", "#94a3b8",
}

function M.fmtDur(sec)
  sec = math.max(0, math.floor((tonumber(sec) or 0) + 0.5))
  local h = math.floor(sec / 3600)
  local m = math.floor((sec % 3600) / 60)
  local s = sec % 60
  if h > 0 then
    return m > 0 and string.format("%d h %02d min.", h, m) or string.format("%d h", h)
  end
  if m > 0 then
    return string.format("%d min.", m)
  end
  return string.format("%d sec.", s)
end

local function fmtRate(sec)
  return M.fmtDur(sec) .. "/day"
end

local function niceHourScaleSec(maxSec)
  if maxSec <= 900 then
    return 900
  elseif maxSec <= 1800 then
    return 1800
  elseif maxSec <= 2700 then
    return 2700
  end
  return 3600
end

local function niceDayScaleSec(maxSec)
  local maxH = math.max(1, math.ceil(maxSec / 3600))
  if maxH % 2 == 1 and maxH > 1 then
    maxH = maxH + 1
  end
  return maxH * 3600
end

local function fmtHoursTick(sec)
  local h = sec / 3600
  if math.abs(h - math.floor(h + 0.5)) < 0.05 then
    return string.format("%d h", math.floor(h + 0.5))
  end
  return string.format("%.1f h", h)
end

local function segPill(text, active, onClick)
  return ui.row({
    paddingH = 10,
    paddingV = 4,
    radius = 7,
    fill = active and "on_surface/0.14" or "transparent",
    align = "center",
    justify = "center",
    onClick = onClick,
  }, {
    ui.label({
      text = text,
      fontSize = 12,
      fontWeight = active and "normal" or "light",
      color = active and "on_surface" or "on_surface_variant",
    }),
  })
end

local function miniBtn(glyph, onClick, tooltip)
  return ui.row({
    width = 26,
    height = 26,
    radius = 7,
    fill = "on_surface/0.06",
    align = "center",
    justify = "center",
    onClick = onClick,
    tooltip = tooltip,
  }, {
    ui.glyph({ name = glyph, size = 14, color = "on_surface_variant" }),
  })
end

local function metricCard(opts)
  local enabled = opts.enabled
  return ui.column({
    key = "card-" .. opts.id,
    flexGrow = 1,
    gap = 3,
    paddingH = 12,
    paddingV = 9,
    radius = 11,
    fill = enabled and "surface_container/0.52" or "surface_container/0.22",
    border = enabled and "outline_variant/0.36" or "outline_variant/0.14",
    borderWidth = 1,
    opacity = enabled and 1 or 0.45,
    onClick = not opts.onSwatchClick and opts.onToggle or nil,
  }, {
    ui.row({ justify = "space_between", align = "center", gap = 6 }, {
      ui.row({ gap = 6, align = "center" }, {
        ui.row({
          key = "swatch-" .. opts.id,
          width = 16,
          height = 16,
          radius = 8,
          align = "center",
          justify = "center",
          onClick = opts.onSwatchClick,
          tooltip = opts.onSwatchClick and "Change color" or nil,
        }, {
          ui.box({
            width = 10,
            height = 10,
            radius = 5,
            fill = opts.color,
          }),
        }),
        ui.row({
          onClick = opts.onSwatchClick and opts.onToggle or nil,
        }, {
          ui.label({
            text = opts.title,
            fontSize = 12,
            fontWeight = "light",
            color = "on_surface_variant",
          }),
        }),
      }),
      ui.label({
        text = opts.badge or "",
        fontSize = 11,
        fontWeight = "light",
        color = "outline",
      }),
    }),
    ui.column({
      gap = 3,
      onClick = opts.onSwatchClick and opts.onToggle or nil,
    }, {
      ui.label({
        text = M.fmtDur(opts.seconds),
        fontSize = opts.compact and 20 or 23,
        fontWeight = "thin",
        color = "on_surface",
      }),
      ui.label({
        text = opts.subtitle,
        fontSize = 11,
        fontWeight = "light",
        color = "outline",
        maxLines = 1,
      }),
    }),
  })
end

local function buildDayHistogram(view, chartH, hoverHour, onHourHover)
  local en = view.enabled
  local colors = view.colors
  local hours = view.dayHours or {}

  local maxSec = 0
  for h = 1, 24 do
    local hr = hours[h] or { w = 0, s = 0 }
    local tot = hr.w + hr.s
    local vis = 0
    if en.total then
      vis = tot
    else
      vis = (en.work and hr.w or 0) + (en.slack and hr.s or 0)
    end
    if vis > maxSec then
      maxSec = vis
    end
  end
  local yMax = niceHourScaleSec(maxSec)

  local cols = table.create(24)
  for h = 1, 24 do
    local hr = hours[h] or { w = 0, s = 0 }
    local w = hr.w
    local s = hr.s
    local tot = w + s
    local isHov = (hoverHour == h)

    local stack = {}
    local onlyTotal = en.total and not en.work and not en.slack

    if onlyTotal and tot > 0 then
      local bh = math.max(2, math.floor((math.min(tot, yMax) / yMax) * chartH + 0.5))
      table.insert(stack, ui.box({
        height = bh,
        radius = 2,
        fill = colors.total,
      }))
    else
      local wPx = (en.work and w > 0) and math.max(2, math.floor((math.min(w, yMax) / yMax) * chartH + 0.5)) or 0
      local sPx = (en.slack and s > 0) and math.max(2, math.floor((math.min(s, yMax - (en.work and w or 0)) / yMax) * chartH + 0.5)) or 0
      if wPx + sPx > chartH then
        sPx = math.max(0, chartH - wPx)
      end

      if en.total and tot > 0 then
        table.insert(stack, ui.box({
          height = 2,
          radius = 1,
          fill = colors.total,
        }))
      end
      if sPx > 0 then
        table.insert(stack, ui.box({
          height = sPx,
          radius = 2,
          fill = colors.slack,
        }))
      end
      if wPx > 0 then
        table.insert(stack, ui.box({
          height = wPx,
          radius = 2,
          fill = colors.work,
        }))
      end
    end

    if #stack == 0 then
      table.insert(stack, ui.box({
        height = 1,
        fill = "outline_variant/0.3",
      }))
    end

    cols[h] = ui.column({
      key = "hr-" .. tostring(h),
      flexGrow = 1,
      height = chartH,
      justify = "end",
      align = "stretch",
      radius = 3,
      fill = isHov and "on_surface/0.07" or "transparent",
      onHover = onHourHover,
    }, stack)
  end

  local plotRow = ui.row({ gap = 6, align = "stretch" }, {
    ui.column({ width = 44, height = chartH, justify = "space_between", align = "end" }, {
      ui.label({ text = string.format("%d min.", math.floor(yMax / 60)), fontSize = 10, fontWeight = "light", color = "outline" }),
      ui.label({ text = string.format("%d min.", math.floor(yMax / 120)), fontSize = 10, fontWeight = "light", color = "outline" }),
      ui.label({ text = "0", fontSize = 10, fontWeight = "light", color = "outline" }),
    }),
    ui.row({ flexGrow = 1, height = chartH, gap = 2, align = "end" }, cols),
  })

  local xTicks = {}
  for _, lbl in ipairs({ "00", "04", "08", "12", "16", "20", "23" }) do
    table.insert(xTicks, ui.label({ text = lbl, fontSize = 10, fontWeight = "light", color = "outline" }))
  end

  return ui.column({ gap = 4 }, {
    plotRow,
    ui.row({ gap = 6 }, {
      ui.box({ width = 44, height = 1 }),
      ui.row({ flexGrow = 1, justify = "space_between" }, xTicks),
    }),
  })
end

local function buildPeriodGraph(view, chartH, onGraphMove, onGraphLeave)
  local en = view.enabled
  local colors = view.colors
  local p = view.period or { days = {}, work = {}, slack = {} }
  local n = #p.days

  local series = {}
  if en.work then
    table.insert(series, { id = "work", color = colors.work, raw = p.work })
  end
  if en.slack then
    table.insert(series, { id = "slack", color = colors.slack, raw = p.slack })
  end
  if en.total then
    local totArr = table.create(n)
    for i = 1, n do
      totArr[i] = (p.work[i] or 0) + (p.slack[i] or 0)
    end
    table.insert(series, { id = "total", color = colors.total, raw = totArr })
  end

  if #series == 0 then
    return ui.row({ height = chartH + 16, align = "center", justify = "center" }, {
      ui.label({
        text = "All series hidden — click a card above to enable.",
        fontSize = 12,
        fontWeight = "light",
        color = "outline",
      }),
    })
  end

  -- shortcut: Noctalia ui.graph plots at most 2 curves simultaneously (plots Work + Slack when all 3 are on), upgrade if ui.graph adds values3 or z-stacked layers
  local s1 = series[1]
  local s2 = series[2]

  local maxSec = 0
  for _, s in ipairs({ s1, s2 }) do
    if s then
      for i = 1, n do
        if (s.raw[i] or 0) > maxSec then
          maxSec = s.raw[i]
        end
      end
    end
  end
  local yMax = niceDayScaleSec(maxSec)

  local function normValues(raw)
    if n == 0 then
      return { 0, 0 }
    elseif n == 1 then
      local v = math.clamp((raw[1] or 0) / yMax, 0, 1)
      return { v, v }
    end
    local out = table.create(n)
    for i = 1, n do
      out[i] = math.clamp((raw[i] or 0) / yMax, 0, 1)
    end
    return out
  end

  local v1 = normValues(s1.raw)
  local v2 = s2 and normValues(s2.raw) or nil

  local xLabels = {}
  if n >= 1 then
    table.insert(xLabels, ui.label({ text = p.days[1], fontSize = 10, fontWeight = "light", color = "outline" }))
  end
  if n >= 3 then
    local mid = math.floor((n + 1) / 2)
    table.insert(xLabels, ui.label({ text = p.days[mid], fontSize = 10, fontWeight = "light", color = "outline" }))
  end
  if n >= 2 then
    table.insert(xLabels, ui.label({ text = p.days[n], fontSize = 10, fontWeight = "light", color = "outline" }))
  end

  return ui.column({ gap = 4 }, {
    ui.row({ gap = 6, align = "stretch" }, {
      ui.column({ width = 44, height = chartH, justify = "space_between", align = "end" }, {
        ui.label({ text = fmtHoursTick(yMax), fontSize = 10, fontWeight = "light", color = "outline" }),
        ui.label({ text = fmtHoursTick(yMax / 2), fontSize = 10, fontWeight = "light", color = "outline" }),
        ui.label({ text = "0 h", fontSize = 10, fontWeight = "light", color = "outline" }),
      }),
      ui.graph({
        key = "period-graph",
        flexGrow = 1,
        height = chartH,
        values = v1,
        values2 = v2,
        color = s1.color,
        color2 = s2 and s2.color or nil,
        lineWidth = 2,
        fillOpacity = 0.14,
        onPointerMove = onGraphMove,
        onPointerLeave = onGraphLeave,
      }),
    }),
    ui.row({ gap = 6 }, {
      ui.box({ width = 44, height = 1 }),
      ui.row({ flexGrow = 1, justify = n >= 2 and "space_between" or "center" }, xLabels),
    }),
  })
end

function M.render(view, uiState, handlers)
  if not view then
    return ui.column({ padding = 16, align = "center", justify = "center" }, {
      ui.label({ text = "Loading rabbit stats…", fontSize = 13, fontWeight = "light", color = "outline" }),
    })
  end

  local isPanel = uiState.isPanel == true
  local chartH = isPanel and 142 or 96
  local wSum = view.wSum or 0
  local sSum = view.sSum or 0
  local tSum = view.tSum or 0
  local nDays = math.max(1, view.nDays or 1)
  local colors = view.colors or { work = "#4ade80", slack = "#fb923c", total = "#93c5fd" }
  local en = view.enabled or { work = true, slack = true, total = true }

  -- Header left: profile + since date
  local profileParts = {}
  if (view.profileCount or 0) > 1 then
    table.insert(profileParts, ui.row({
      paddingH = 8,
      paddingV = 3,
      radius = 6,
      fill = "on_surface/0.07",
      onClick = handlers.onCycleProfile,
      tooltip = isPanel and "Switch CSV profile" or nil,
    }, {
      ui.label({ text = view.profile, fontSize = 12, fontWeight = "normal", color = "on_surface" }),
    }))
  elseif view.profile ~= "" then
    table.insert(profileParts, ui.label({
      text = view.profile,
      fontSize = 12,
      fontWeight = "light",
      color = "on_surface_variant",
    }))
  end
  if view.sinceFmt and view.sinceFmt ~= "" then
    table.insert(profileParts, ui.label({
      text = "Since " .. view.sinceFmt,
      fontSize = 11,
      fontWeight = "light",
      color = "outline",
    }))
  end

  -- Header right: mode switch + Day / Period controls
  local rightControls = {
    ui.row({
      padding = 2,
      radius = 9,
      fill = "surface_container/0.6",
      border = "outline_variant/0.28",
      borderWidth = 1,
    }, {
      segPill("Day", view.mode == "day", handlers.onModeDay),
      segPill("Period", view.mode == "period", handlers.onModePeriod),
    }),
  }

  if view.mode == "day" then
    table.insert(rightControls, ui.row({ gap = 4, align = "center" }, {
      miniBtn("chevron-left", handlers.onPrevDay, isPanel and "Previous day" or nil),
      ui.row({
        paddingH = 8,
        paddingV = 4,
        radius = 7,
        fill = view.isToday and "transparent" or "primary/0.14",
        onClick = handlers.onToday,
        tooltip = (isPanel and not view.isToday) and "Jump to today" or nil,
      }, {
        ui.label({
          text = view.singleDateFmt or "",
          fontSize = 12,
          fontWeight = "light",
          color = view.isToday and "on_surface" or "primary",
        }),
      }),
      miniBtn("chevron-right", handlers.onNextDay, isPanel and "Next day" or nil),
    }))
  else
    table.insert(rightControls, ui.row({
      padding = 2,
      radius = 9,
      fill = "surface_container/0.6",
      border = "outline_variant/0.28",
      borderWidth = 1,
    }, {
      segPill("7d", view.periodDays == 7, handlers.onP7),
      segPill("14d", view.periodDays == 14, handlers.onP14),
      segPill("30d", view.periodDays == 30, handlers.onP30),
      segPill("All", view.periodDays == 0, handlers.onPAll),
    }))
  end

  if isPanel then
    table.insert(rightControls, miniBtn("refresh", handlers.onRefresh, "Reload CSV"))
  end

  -- 3 Metric Cards
  local subWork = view.mode == "day" and ("On " .. view.singleDateFmt) or ("Avg: " .. fmtRate(wSum / nDays))
  local subSlack = view.mode == "day" and ("On " .. view.singleDateFmt) or ("Avg: " .. fmtRate(sSum / nDays))
  local subTotal = view.mode == "day" and ("On " .. view.singleDateFmt) or ("Avg: " .. fmtRate(tSum / nDays))

  local pctWork = tSum > 0 and string.format("%d%%", math.floor((wSum / tSum) * 100 + 0.5)) or ""
  local pctSlack = tSum > 0 and string.format("%d%%", math.floor((sSum / tSum) * 100 + 0.5)) or ""
  local pctTotal = view.mode == "period" and string.format("%dd", nDays) or ""

  local cardsRow = ui.row({ gap = 8, align = "stretch" }, {
    metricCard({
      id = "work",
      title = "Work",
      color = colors.work,
      badge = pctWork,
      seconds = wSum,
      subtitle = subWork,
      enabled = en.work,
      compact = not isPanel,
      onToggle = handlers.onToggleWork,
      onSwatchClick = isPanel and handlers.onSwatchWork or nil,
    }),
    metricCard({
      id = "slack",
      title = "Slack",
      color = colors.slack,
      badge = pctSlack,
      seconds = sSum,
      subtitle = subSlack,
      enabled = en.slack,
      compact = not isPanel,
      onToggle = handlers.onToggleSlack,
      onSwatchClick = isPanel and handlers.onSwatchSlack or nil,
    }),
    metricCard({
      id = "total",
      title = "Total",
      color = colors.total,
      badge = pctTotal,
      seconds = tSum,
      subtitle = subTotal,
      enabled = en.total,
      compact = not isPanel,
      onToggle = handlers.onToggleTotal,
      onSwatchClick = isPanel and handlers.onSwatchTotal or nil,
    }),
  })

  local children = {
    ui.row({ justify = "space_between", align = "center", gap = 8 }, {
      ui.row({ gap = 8, align = "center" }, profileParts),
      ui.row({ gap = 6, align = "center" }, rightControls),
    }),
    cardsRow,
  }

  -- Optional inline color picker in panel
  if isPanel and uiState.pickerSeries then
    local sKey = uiState.pickerSeries
    table.insert(children, ui.row({
      gap = 10,
      padding = 8,
      radius = 10,
      fill = "surface_container/0.65",
      border = "outline_variant/0.35",
      borderWidth = 1,
      align = "center",
      justify = "space_between",
    }, {
      ui.colorPicker({
        key = "picker-" .. sKey,
        flexGrow = 1,
        value = colors[sKey],
        inputs = "hex",
        swatches = SWATCH_PRESETS,
        onChangeEnd = handlers.onColorPick,
      }),
      miniBtn("x", handlers.onClosePicker, "Close color picker"),
    }))
  end

  -- Hover readout line inside chart card
  local readout = ""
  if view.mode == "day" and uiState.hoverHour then
    local h = uiState.hoverHour
    local hr = (view.dayHours and view.dayHours[h]) or { w = 0, s = 0 }
    local hh = string.format("%02d", h - 1)
    readout = string.format(
      "%s · %s:00–%s:59   Work %s · Slack %s · Total %s",
      view.singleDateFmt,
      hh,
      hh,
      M.fmtDur(hr.w),
      M.fmtDur(hr.s),
      M.fmtDur(hr.w + hr.s)
    )
  elseif view.mode == "period" and uiState.hoverDayIdx then
    local p = view.period
    local idx = uiState.hoverDayIdx
    if p and p.days[idx] then
      local w = p.work[idx] or 0
      local s = p.slack[idx] or 0
      readout = string.format(
        "%s   Work %s · Slack %s · Total %s",
        p.days[idx],
        M.fmtDur(w),
        M.fmtDur(s),
        M.fmtDur(w + s)
      )
    end
  elseif not view.hasData then
    readout = "No CSV found in ~/.config/rabbit/csv/"
  elseif view.mode == "period" then
    readout = string.format("%s — %s", view.period.fromFmt or "", view.period.toFmt or "")
  else
    readout = "Hourly breakdown · hover bars for details"
  end

  local anyEnabled = en.work or en.slack or en.total
  local chartBody
  if not anyEnabled then
    chartBody = ui.row({ height = chartH + 16, align = "center", justify = "center" }, {
      ui.label({
        text = "All series hidden — click the cards above to toggle them on.",
        fontSize = 12,
        fontWeight = "light",
        color = "outline",
      }),
    })
  elseif view.mode == "day" then
    chartBody = buildDayHistogram(view, chartH, uiState.hoverHour, handlers.onHourHover)
  else
    chartBody = buildPeriodGraph(view, chartH, handlers.onGraphMove, handlers.onGraphLeave)
  end

  table.insert(children, ui.column({
    flexGrow = 1,
    gap = 6,
    paddingH = 10,
    paddingV = 8,
    radius = 12,
    fill = "surface_container/0.38",
    border = "outline_variant/0.24",
    borderWidth = 1,
  }, {
    ui.row({ justify = "end", align = "center" }, {
      ui.label({
        text = readout,
        fontSize = 11,
        fontWeight = "light",
        color = (uiState.hoverHour or uiState.hoverDayIdx) and "on_surface" or "outline",
        maxLines = 1,
      }),
    }),
    chartBody,
  }))

  return ui.column({
    gap = 8,
    padding = isPanel and 14 or 10,
  }, children)
end

return M
