local apps = require("wayspot.apps")
local image = require("wattle.image")
local layout = require("wattle.layout")
local text = require("wattle.text")

return function(row, label, row_width, row_height, color)
    if row_width < 52 then return text.new { text = label, color = color, overflow = "ellipsis" } end
    local source = apps.icon(row)
    local side = math.min(18, row_height)
    local icon = source and image.new { source = source, width = side, height = side }
        or text.new { width = side, height = side, text = "◇", color = color }
    local top = (row_height - side) // 2
    local gutter = {}
    if top > 0 then gutter[1] = layout.row { height = top, children = {} } end
    gutter[#gutter + 1] = icon
    return layout.row {
        gap = 4, children = {
            layout.row { width = 6, children = {} },
            layout.column { width = side, children = gutter },
            text.new { width = row_width - side - 14, text = label, color = color, overflow = "ellipsis" },
        },
    }
end
