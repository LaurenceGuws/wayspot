local image = require("wattle.image")
local text = require("wattle.text")
local screenshot = require("wayspot.screenshot")
local framed_window = require("views.framed_window")
local palette = require("theme").palette

return function()
    return framed_window {
        title = "Screenshot Preview", app_id = "wayspot.screenshot-preview",
        width = 872, height = 580, min_width = 160, min_height = 118,
        content = function()
            local source, pixels_w, pixels_h = screenshot.image()
            local preview = source and image.new { grow = 1, source = source, fill = 0x10131e }
                or text.new { grow = 1, text = "No screenshot", color = palette.subheading }
            return preview, text.new { grow = 1, color = palette.subheading,
                text = source and ("%d × %d px"):format(pixels_w, pixels_h) or "" }
        end,
    }
end
