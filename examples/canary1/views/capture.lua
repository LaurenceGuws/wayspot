local recording = require("wayspot.recording")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local keyboard = require("wattle.keyboard")
local text = require("wattle.text")
local button = require("wattle.button")
local theme = require("theme")
local palette, style = theme.palette, theme.styles

return function()
    return layer.new {
        edge = "center", width = 288, height = 136, level = "overlay",
        radius = style.shell_pill.radius, corner_style = style.rounded.corner_style,
        on_key = function(key)
            if key.name == "Escape" and not key.pressed then return keyboard.leave() end
        end,
        view = function()
            local state = recording.status()
            local record = recording.start()
            local description = state and "One monitor · video only · pointer included" or "Recording is unavailable"
            if state and state.phase == "saved" then description = "Last clip saved in your home folder" end
            if state and state.phase == "failed" then description = "Recording failed. See the resident log." end
            local inset = 13
            return theme.satin(layout.column {
                padding = inset, gap = 9, fill = palette.surface,
                children = {
                    text.new { height = 23, style = style.label, text = "Screen capture" },
                    text.new { height = 21, style = style.metadata, text = description, overflow = "ellipsis" },
                    record and button.new { height = 34, style = style.button, text = "Record monitor", action = record }
                        or text.new { height = 34, style = style.metadata, text = "Use the bar to control recording" },
                },
            }, inset)
        end,
    }
end
