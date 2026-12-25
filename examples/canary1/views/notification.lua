local image = require("wattle.image")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local notifications = require("wayspot.notifications")
local theme = require("theme")
local palette, style = theme.palette, theme.styles

return layer.new(theme.floating_options {
    level = "overlay",
    edge = "top", align = "end", margin = 14,
    width = 362, height = 104,
    view = function()
        local notice = notifications.active()
        if not notice then return text.new {} end
        local header = {}
        local icon = notifications.icon()
        if icon then
            header[#header + 1] = layout.row {
                width = 25,
                children = { image.new { width = 21, source = icon } },
            }
        end
        header[#header + 1] = text.new {
            grow = 1, text_align = "left", color = palette.muted,
            overflow = "ellipsis", text = notice.app ~= "" and notice.app or "Notification",
        }
        header[#header + 1] = button.new {
            width = 28, text = "×", style = style.rounded, radius = 7, color = palette.heading,
            fill = palette.button, hover = palette.hover,
            action = notifications.dismiss(notice.generation),
        }
        local children = {
            layout.row { height = 27, gap = 8, children = header },
            text.new {
                height = 27, text_align = "left", color = palette.heading,
                overflow = "ellipsis", text = notice.label ~= "" and notice.label or "Notification",
            },
        }
        if notice.body_label ~= "" then
            children[#children + 1] = text.new {
                height = 25, text_align = "left", color = palette.subheading,
                overflow = "ellipsis", text = notice.body_label,
            }
        end
        return theme.satin(layout.column {
            fill = palette.surface, padding = { top = 10, bottom = 10, left = 14, right = 12 },
            children = children,
        }, 10)
    end,
})
