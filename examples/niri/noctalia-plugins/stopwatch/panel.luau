--!nonstrict
-- Zero-text iconic Noctalia stopwatch panel (Mantine light translucent button style).
-- Space: Start / Pause, Ctrl+Return: Finish session, Escape: Dismiss.

local running = false
local sessionActive = false
local formatted = "00:00:00"

local showAdd = false
local startDraft = ""
local endDraft = ""
local addKind = "work"
local addHint = "00:30"
local addValid = true
local addInputRev = 0
local hoveredKey = ""
local cmdSeq = 0

local KEYBIND_TOOLTIP = "Space — start / pause\nCtrl+Enter — finish\nEsc — close"

local function sendCmd(op, extra)
  cmdSeq = cmdSeq + 1
  local payload = { op = op, seq = cmdSeq }
  if extra then
    for k, v in pairs(extra) do
      payload[k] = v
    end
  end
  noctalia.state.set("sw.cmd", payload)
end

local render

function onBtnHover(stateStr, key)
  local nextHover = stateStr == "true" and key or (hoveredKey == key and "" or hoveredKey)
  if nextHover ~= hoveredKey then
    hoveredKey = nextHover
    render()
  end
end

local function iconButton(opts)
  local enabled = opts.enabled ~= false
  local isHovered = enabled and (hoveredKey == opts.key)
  local fill = "transparent"
  local border = nil
  local borderWidth = nil
  local glyphColor = "on_surface_variant"

  if opts.kind == "light" then
    if not enabled then
      fill = "surface_container/0.35"
      glyphColor = "outline"
    elseif isHovered then
      fill = "primary/0.26"
      border = "primary/0.38"
      borderWidth = 1
      glyphColor = "primary"
    else
      fill = "primary/0.15"
      border = "primary/0.22"
      borderWidth = 1
      glyphColor = "primary"
    end
  elseif opts.kind == "danger" then
    if not enabled then
      fill = "error/0.06"
      glyphColor = "error"
    elseif isHovered then
      fill = "error/0.26"
      border = "error/0.40"
      borderWidth = 1
      glyphColor = "error"
    else
      fill = "error/0.14"
      border = "error/0.24"
      borderWidth = 1
      glyphColor = "error"
    end
  else
    -- subtle
    if not enabled then
      fill = "transparent"
      glyphColor = "outline"
    elseif opts.active then
      fill = isHovered and "on_surface/0.18" or "on_surface/0.12"
      glyphColor = "on_surface"
    elseif isHovered then
      fill = "on_surface/0.11"
      glyphColor = "on_surface"
    else
      fill = "on_surface/0.05"
      glyphColor = "on_surface_variant"
    end
  end

  return ui.row({
    key = opts.key,
    width = opts.width,
    height = opts.height,
    radius = opts.radius or 10,
    fill = fill,
    border = border,
    borderWidth = borderWidth,
    opacity = enabled and 1 or 0.28,
    align = "center",
    justify = "center",
    onClick = enabled and opts.onClick or nil,
    onHover = enabled and "onBtnHover" or nil,
  }, {
    ui.glyph({
      name = opts.glyph,
      size = opts.glyphSize or 18,
      color = glyphColor,
    }),
  })
end

render = function()
  local mainGlyph = running and "player-pause-filled" or "player-play-filled"
  local clockColor = running and "on_surface" or "on_surface_variant"

  local children = {
    -- Top-right info badge (keybinds only on hover)
    ui.row({ justify = "end", align = "center" }, {
      ui.column({
        padding = 4,
        radius = 99,
        tooltip = KEYBIND_TOOLTIP,
      }, {
        ui.glyph({
          name = "info-circle",
          size = 16,
          color = "outline",
        }),
      }),
    }),

    -- Large thin clock
    ui.column({ align = "center", paddingV = 2 }, {
      ui.label({
        text = formatted,
        fontSize = 54,
        fontWeight = "thin",
        color = clockColor,
      }),
    }),

    -- Symmetric icon-only controls row: [ + ]   [   ▶ / ⏸   ]   [ ■ ]
    ui.row({ gap = 16, justify = "center", align = "center" }, {
      iconButton({
        key = "btn-add",
        kind = "subtle",
        active = showAdd,
        glyph = "plus",
        glyphSize = 18,
        width = 38,
        height = 38,
        radius = 10,
        onClick = "onToggleAdd",
      }),
      iconButton({
        key = "btn-main",
        kind = "light",
        glyph = mainGlyph,
        glyphSize = 24,
        width = 96,
        height = 48,
        radius = 13,
        onClick = "onMainClick",
      }),
      iconButton({
        key = "btn-stop",
        kind = "danger",
        glyph = "player-stop-filled",
        glyphSize = 15,
        width = 38,
        height = 38,
        radius = 10,
        enabled = sessionActive,
        onClick = "onFinishClick",
      }),
    }),
  }

  -- Manual interval block: two timestamps, numeric span, [✕] [✓]
  if showAdd then
    table.insert(children, ui.column({
      gap = 8,
      padding = 10,
      fill = "surface_container/0.5",
      radius = 12,
      border = "outline_variant/0.3",
      borderWidth = 1,
    }, {
      ui.row({ gap = 8, align = "center", justify = "center" }, {
        ui.input({
          key = "add-start-" .. addInputRev,
          value = startDraft,
          placeholder = "00:00",
          width = 84,
          controlSize = "sm",
          submitOnEnter = true,
          onChange = "onStartChange",
          onSubmit = "onCommitAdd",
        }),
        ui.label({ text = "–", fontSize = 18, fontWeight = "thin", color = "outline" }),
        ui.input({
          key = "add-end-" .. addInputRev,
          value = endDraft,
          placeholder = "00:00",
          width = 84,
          controlSize = "sm",
          submitOnEnter = true,
          onChange = "onEndChange",
          onSubmit = "onCommitAdd",
        }),
      }),
      ui.row({ justify = "space_between", align = "center", paddingH = 4 }, {
        ui.row({ gap = 4, align = "center" }, {
          ui.row({
            key = "kind-work",
            paddingH = 8,
            height = 28,
            radius = 8,
            fill = addKind == "work" and "primary/0.18" or (hoveredKey == "kind-work" and "on_surface/0.09" or "on_surface/0.05"),
            border = addKind == "work" and "primary/0.35" or nil,
            borderWidth = addKind == "work" and 1 or nil,
            align = "center",
            justify = "center",
            onClick = "onSelectWork",
            onHover = "onBtnHover",
          }, {
            ui.label({
              text = "Work",
              fontSize = 12,
              fontWeight = addKind == "work" and "medium" or "regular",
              color = addKind == "work" and "primary" or "on_surface_variant",
            }),
          }),
          ui.row({
            key = "kind-slack",
            paddingH = 8,
            height = 28,
            radius = 8,
            fill = addKind == "slack" and "error/0.18" or (hoveredKey == "kind-slack" and "on_surface/0.09" or "on_surface/0.05"),
            border = addKind == "slack" and "error/0.35" or nil,
            borderWidth = addKind == "slack" and 1 or nil,
            align = "center",
            justify = "center",
            onClick = "onSelectSlack",
            onHover = "onBtnHover",
          }, {
            ui.label({
              text = "Slack",
              fontSize = 12,
              fontWeight = addKind == "slack" and "medium" or "regular",
              color = addKind == "slack" and "error" or "on_surface_variant",
            }),
          }),
        }),
        ui.label({
          text = addHint ~= "" and addHint or "—",
          fontSize = 15,
          fontWeight = "light",
          color = addValid and "on_surface_variant" or "error",
        }),
        ui.row({ gap = 8, align = "center" }, {
          iconButton({
            key = "btn-cancel",
            kind = "danger",
            glyph = "x",
            glyphSize = 16,
            width = 32,
            height = 32,
            radius = 8,
            onClick = "onCancelAdd",
          }),
          iconButton({
            key = "btn-commit",
            kind = "light",
            glyph = "check",
            glyphSize = 16,
            width = 32,
            height = 32,
            radius = 8,
            enabled = addValid,
            onClick = "onCommitAdd",
          }),
        }),
      }),
    }))
  else
    table.insert(children, ui.spacer({ flexGrow = 1 }))
  end

  panel.render(ui.column({
    gap = 12,
    paddingH = 22,
    paddingV = 18,
  }, children))
end

local function refreshFromState()
  running = noctalia.state.get("sw.running") == true
  sessionActive = noctalia.state.get("sw.sessionActive") == true
  formatted = noctalia.state.get("sw.formatted") or "00:00:00"
end

function onOpen(_context)
  showAdd = false
  hoveredKey = ""
  refreshFromState()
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

noctalia.state.watch("sw.formatted", function(v)
  if type(v) == "string" then
    formatted = v
    render()
  end
end)

noctalia.state.watch("sw.addDefaults", function(v)
  if type(v) == "table" then
    startDraft = tostring(v.start or "")
    endDraft = tostring(v.finish or "")
    addInputRev = addInputRev + 1
    render()
  end
end)

noctalia.state.watch("sw.addHint", function(v)
  addHint = type(v) == "string" and v or ""
  render()
end)

noctalia.state.watch("sw.addValid", function(v)
  addValid = v == true
  render()
end)

noctalia.state.watch("sw.addSavedFlash", function(_v)
  if showAdd then
    showAdd = false
    render()
  end
end)

function onMainClick()
  sendCmd("TOGGLE")
end

function onFinishClick()
  sendCmd("FINISH")
end

function onToggleAdd()
  showAdd = not showAdd
  if showAdd then
    addKind = "work"
    sendCmd("PREPARE_ADD")
  end
  render()
end

function onCancelAdd()
  showAdd = false
  render()
end

function onSelectWork()
  if addKind ~= "work" then
    addKind = "work"
    render()
  end
end

function onSelectSlack()
  if addKind ~= "slack" then
    addKind = "slack"
    render()
  end
end

function onStartChange(val)
  startDraft = val
  sendCmd("EVAL_ADD", { startStr = startDraft, endStr = endDraft })
end

function onEndChange(val)
  endDraft = val
  sendCmd("EVAL_ADD", { startStr = startDraft, endStr = endDraft })
end

function onCommitAdd()
  sendCmd("COMMIT_ADD", { startStr = startDraft, endStr = endDraft, kind = addKind })
end

function onKey(chord, pressed)
  if not pressed then
    return
  end
  if chord == "space" then
    sendCmd("TOGGLE")
  elseif chord == "ctrl+Return" then
    sendCmd("FINISH")
  end
end
