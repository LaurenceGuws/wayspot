local window = require("wattle.window")
local surface = require("wattle.surface")
local layout = require("wattle.layout")
local button = require("wattle.button")
local theme = require("theme")

-- Shared window chrome. The caller supplies the body and footer, not the grabs.
return function(spec)
    return window.new {
        title = spec.title, app_id = spec.app_id, width = spec.width, height = spec.height,
        on_action = spec.on_action, on_scroll = spec.on_scroll,
        on_key = function(key)
            if key.name == "Escape" and not key.pressed then return window.close() end
        end,
        view = function()
            local width, height = surface.size()
            if width < spec.min_width or height < spec.min_height then
                return button.new { text = "Close", action = window.close() }
            end
            local body, footer = spec.content(width, height)
            return layout.column {
                padding = 10, gap = 8, fill = theme.palette.surface,
                children = {
                    layout.row { height = 34, gap = 6, children = {
                        button.new { grow = 1, style = theme.styles.row, text = spec.title, action = window.move() },
                        button.new { width = 40, style = theme.styles.row, text = "×", action = window.close() },
                    } },
                    body,
                    layout.row { height = 28, children = {
                        footer,
                        button.new { width = 70, style = theme.styles.row, text = "Resize", action = window.resize("bottom_right") },
                    } },
                },
            }
        end,
    }
end
