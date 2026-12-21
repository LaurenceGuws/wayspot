local recording = require("wayspot.recording")
local button = require("wattle.button")
local icon = require("wattle.icon")
local layout = require("wattle.layout")
local surface = require("wattle.surface")
local text = require("wattle.text")
local theme = require("theme")
local palette, chip = theme.palette, theme.styles.shell_chip

return function(state, width, height, show_timer, gap)
    local phase = state.phase
    local active, pending, saving = phase == "recording", phase == "choosing", phase == "saving"
    local cancelling = phase == "cancelling"
    local warm = active or phase == "failed"
    local ink = warm and palette.warning_text or palette.shell_text
    local side = math.min(18, height)
    local glyph = icon.new {
        name = active and "wattle_stop" or (pending or cancelling) and "lucide_x"
            or saving and "wattle_hourglass" or "wattle_video",
        width = side, height = side, color = ink,
    }
    if saving or cancelling then
        return layout.column {
            width = width, padding = { top = (height - side) // 2, left = (width - side) // 2 },
            style = chip, fill = palette.shell_tile, children = { glyph },
        }
    end
    local face = show_timer and layout.row {
        width = 61, height = side, gap = 4,
        children = {
            glyph,
            text.new { grow = 1, height = side, padding = 0, font = "monospace", color = ink,
                text = string.format("%d:%02d", state.seconds // 60, state.seconds % 60) },
        },
    } or glyph
    local action
    if active then action = recording.stop()
    elseif pending then action = recording.cancel()
    else action = surface.toggle("capture", { gap = gap, align = "end" }) end
    return button.new {
        width = width, style = chip, fill = warm and palette.warning or palette.shell_action,
        hover = warm and palette.warning_hover or palette.shell_hover, child = face, action = action,
    }
end
