local window = require("wattle.window")
local surface = require("wattle.surface")
local layout = require("wattle.layout")
local image = require("wattle.image")
local text = require("wattle.text")
local button = require("wattle.button")
local screenshot = require("wayspot.screenshot")
local theme = require("theme")

return function()
    return window.new {
        title = "Screenshot Preview", app_id = "wayspot.screenshot-preview",
        width = 872, height = 580,
        on_key = function(key)
            if key.name == "Escape" and not key.pressed then return window.close() end
        end,
        view = function()
            local width, height = surface.size()
            if width < 160 or height < 118 then
                return button.new { text = "Close", action = window.close() }
            end
            local source, pixels_w, pixels_h = screenshot.image()
            return layout.column {
                padding = 10, gap = 8, fill = theme.palette.surface,
                children = {
                    layout.row { height = 34, gap = 6, children = {
                        button.new { grow = 1, style = theme.styles.row, text = "Screenshot Preview", action = window.move() },
                        button.new { width = 40, style = theme.styles.row, text = "×", action = window.close() },
                    } },
                    source and image.new { grow = 1, source = source, fill = 0x10131e }
                        or text.new { grow = 1, text = "No screenshot", color = theme.palette.subheading },
                    layout.row { height = 28, children = {
                        text.new { grow = 1, text = source and ("%d × %d px"):format(pixels_w, pixels_h) or "",
                            color = theme.palette.subheading },
                        button.new { width = 70, style = theme.styles.row, text = "Resize", action = window.resize("bottom_right") },
                    } },
                },
            }
        end,
    }
end
