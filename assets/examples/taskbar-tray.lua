local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local image = require("wattle.image")
local button = require("wattle.button")
local tray = require("wayspot.tray")

return {
    layer = layer.new {
        edge = "bottom", width = 720, height = 46, margin = 8, reserve = true,
        view = function()
            local items = tray.items()
            local row = {
                text.new {
                    width = 128, radius = 12, corner_style = "continuous",
                    fill = 0x273151, text = items and "Tray · " .. #items or "Tray unavailable",
                },
            }
            for _, item in ipairs(items or {}) do
                local icon = item.icon and image.new { source = item.icon, width = 22, height = 22 }
                    or text.new { width = 22, height = 22, text = "•" }
                if item.can_activate then
                    row[#row + 1] = button.new {
                        width = 38, radius = 9, fill = 0x252d40, hover = 0x40516a,
                        child = icon, action = tray.activate(item.id),
                    }
                else
                    row[#row + 1] = layout.row { width = 38, fill = 0x252d40, children = { icon } }
                end
            end
            return layout.row { fill = 0x121623, gap = 8, children = row }
        end,
    },
}
