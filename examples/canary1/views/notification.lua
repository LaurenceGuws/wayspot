local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local notifications = require("wayspot.notifications")
local palette = require("theme").palette

return layer.new {
    edge = "top", align = "end", margin = 14,
    width = 362, height = 104,
    view = function()
        local notice = notifications.active()
        if not notice then return text.new {} end
        return layout.column {
            fill = palette.surface,
            children = {
                text.new { height = 2, fill = palette.gutter },
                layout.column {
                    height = 102, padding = { top = 9, bottom = 9, left = 14, right = 12 },
                    children = {
                        layout.row {
                            height = 27, gap = 8,
                            children = {
                                text.new {
                                    grow = 1, text_align = "left", color = palette.muted,
                                    overflow = "ellipsis", text = notice.app ~= "" and notice.app or "Notification",
                                },
                                button.new {
                                    width = 28, text = "×", radius = 7, color = palette.heading,
                                    fill = palette.button, hover = palette.hover,
                                    action = notifications.dismiss(notice.generation),
                                },
                            },
                        },
                        text.new {
                            height = 27, text_align = "left", color = palette.heading,
                            overflow = "ellipsis", text = notice.label ~= "" and notice.label or "Notification",
                        },
                        text.new {
                            height = 25, text_align = "left", color = palette.subheading,
                            overflow = "ellipsis", text = notice.body_label,
                        },
                    },
                },
            },
        }
    end,
}
