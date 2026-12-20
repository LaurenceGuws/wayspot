local window = require("wattle.window")
local surface = require("wattle.surface")
local layout = require("wattle.layout")
local button = require("wattle.button")
local text = require("wattle.text")
local keyboard = require("wattle.keyboard")
local theme = require("theme")

return function(title)
    return window.new {
        title = title or "Canary Workbench",
        app_id = "wayspot.workbench",
        width = 520, height = 300,
        on_key = function(key)
            if key.name == "Escape" and not key.pressed then return window.close() end
        end,
        view = function()
            local width, height = surface.size()
            if width < 140 or height < 110 then
                return button.new { text = "Close", action = window.close() }
            end
            return layout.column {
                padding = 10, gap = 8, fill = theme.palette.surface,
                children = {
                    layout.row { height = 34, gap = 6, children = {
                        button.new { grow = 1, style = theme.styles.row, text = title or "Canary Workbench", action = window.move() },
                        button.new { width = 40, style = theme.styles.row, text = "×", action = window.close() },
                    } },
                    text.new { grow = 1, color = theme.palette.text,
                        text = keyboard.focused() and "Keyboard focused" or "No keyboard focus" },
                    layout.row { height = 28, children = {
                        text.new { grow = 1, text = ("%d × %d logical pixels"):format(width, height), color = theme.palette.subheading },
                        button.new { width = 70, style = theme.styles.row, text = "Resize", action = window.resize("bottom_right") },
                    } },
                },
            }
        end,
    }
end
