local layout = require("wattle.layout")
local text = require("wattle.text")

-- Passive mini-map for a complete set of small, readable, non-overlapping tiles.
return function(plan, width, height, number, ink)
    if not plan or height < 18 then return nil end
    -- Fill the chip interior without painting over its rounded outline.
    local inset = 1
    local inner_width, inner_height = width - 2 * inset, height - 2 * inset
    local tiles = {}
    for _, region in ipairs(plan.tiles) do
        local x = inset + region.x * inner_width // plan.width
        local y = inset + region.y * inner_height // plan.height
        local right = inset + (region.x + region.width) * inner_width // plan.width
        local bottom = inset + (region.y + region.height) * inner_height // plan.height
        if right - x < 5 or bottom - y < 5 then return nil end
        for _, tile in ipairs(tiles) do
            if x < tile.right and right > tile.x and y < tile.bottom and bottom > tile.y then return nil end
        end
        tiles[#tiles + 1] = { x = x, y = y, right = right, bottom = bottom }
    end

    local map = layout.row { width = width, height = height, children = {} }
    for _, tile in ipairs(tiles) do
        map = layout.overlay {
            width = width, height = height, base = map, x = tile.x + 1, y = tile.y + 1,
            decoration = text.new {
                width = tile.right - tile.x - 2, height = tile.bottom - tile.y - 2,
                -- Keep hover visible through the map; the seams show the full chip color.
                radius = 1, fill = ink, fill_opacity = 190,
            },
        }
    end
    return layout.overlay {
        width = width, height = height, base = map, x = 0, y = 0,
        decoration = text.new { width = width, height = height, padding = 0, text = number },
    }
end
