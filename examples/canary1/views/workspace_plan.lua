local layout = require("wattle.layout")
local text = require("wattle.text")

-- Passive mini-map for a complete set of small, readable, non-overlapping tiles.
return function(plan, height, number, inks)
    if not plan or height < 18 then return nil end
    local width, map_height = 30, 18
    local fitted_width = math.min(width, map_height * plan.width // plan.height)
    local fitted_height = math.min(map_height, width * plan.height // plan.width)
    local left, top = (width - fitted_width) // 2, (map_height - fitted_height) // 2
    local tiles = {}
    for _, region in ipairs(plan.tiles) do
        local x = left + region.x * fitted_width // plan.width
        local y = top + region.y * fitted_height // plan.height
        local right = left + (region.x + region.width) * fitted_width // plan.width
        local bottom = top + (region.y + region.height) * fitted_height // plan.height
        if right - x < 5 or bottom - y < 5 then return nil end
        for _, tile in ipairs(tiles) do
            if x < tile.right and right > tile.x and y < tile.bottom and bottom > tile.y then return nil end
        end
        tiles[#tiles + 1] = { x = x, y = y, right = right, bottom = bottom }
    end

    local map = text.new { width = width, height = 18, fill = inks.background }
    for _, tile in ipairs(tiles) do
        map = layout.overlay {
            width = width, height = 18, base = map, x = tile.x + 1, y = tile.y + 1,
            decoration = text.new {
                width = tile.right - tile.x - 2, height = tile.bottom - tile.y - 2,
                radius = 1, fill = inks.tile,
            },
        }
    end
    return layout.row {
        width = 50, height = 18, gap = 2,
        children = { text.new { width = 18, padding = 0, text = number }, map },
    }
end
