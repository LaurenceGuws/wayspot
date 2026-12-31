local layout = require("wattle.layout")
local text = require("wattle.text")
local style = require("theme").styles

-- Only decoration: the caller owns its viewport, input, and row selection.
return function(rows, width, height, total, slots, first)
    if slots < 1 or total <= slots or width < 4 then return rows end
    local start, _, last = layout.row_range(total, slots, first)
    local thumb = math.min(height, math.max(12, height * slots // total))
    local offset = (height - thumb) * (start - 1) // (last - 1)
    return layout.overlay {
        height = height, base = rows, x = width - 4, y = offset,
        decoration = text.new { width = 2, height = thumb, style = style.rounded, radius = 1,
            fill = 0x9bb5df, fill_opacity = 36 },
    }
end
