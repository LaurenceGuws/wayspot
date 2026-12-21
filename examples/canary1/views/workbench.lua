local text = require("wattle.text")
local keyboard = require("wattle.keyboard")
local framed_window = require("views.framed_window")
local palette = require("theme").palette

return function(title)
    return framed_window {
        title = title or "Canary Workbench", app_id = "wayspot.workbench",
        width = 520, height = 300, min_width = 140, min_height = 110,
        content = function(width, height)
            return text.new { grow = 1, color = palette.text,
                    text = keyboard.focused() and "Keyboard focused" or "No keyboard focus" },
                text.new { grow = 1, color = palette.subheading,
                    text = ("%d × %d logical pixels"):format(width, height) }
        end,
    }
end
