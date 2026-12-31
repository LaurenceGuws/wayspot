-- Logical bounds define placement. Pixel dimensions describe the active mode.
local displays = require("snowman.displays")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local surface = require("wattle.surface")
local text = require("wattle.text")
local rows = require("wattle.viewport").new()
local colors = { 0x81e5c4, 0x98bdff, 0xffc692, 0xd2aeff }
local ink, muted, background = 0xe0eaf6, 0xa6b8ce, 0x121623

local function color(i)
    return colors[1 + (i - 1) % #colors]
end

local function diagram(monitors, width, height)
    local left, top, right, bottom
    for _, monitor in ipairs(monitors) do
        local b = monitor.bounds
        if b then
            left, top = math.min(left or b.x, b.x), math.min(top or b.y, b.y)
            right = math.max(right or b.x, b.x + b.width)
            bottom = math.max(bottom or b.y, b.y + b.height)
        end
    end
    if not left then return text.new { height = height, text = "No active outputs" } end

    local ratio = math.min((width - 32) / (right - left), (height - 32) / (bottom - top))
    local x0 = (width - (right - left) * ratio) / 2
    local y0 = (height - (bottom - top) * ratio) / 2
    local tiles = {}
    for i, monitor in ipairs(monitors) do
        local b = monitor.bounds
        if b then
            -- Round shared edges, not individual dimensions, to keep neighbours aligned.
            local x, y = math.floor(x0 + (b.x - left) * ratio), math.floor(y0 + (b.y - top) * ratio)
            local w = math.max(1, math.floor(x0 + (b.x + b.width - left) * ratio) - x - 2)
            local h = math.max(1, math.floor(y0 + (b.y + b.height - top) * ratio) - y - 2)
            local label = w >= 80 and h >= 26 and monitor.name or tostring(i)
            tiles[#tiles + 1] = { x = x + 1, y = y + 1, node = text.new {
                width = w, height = h, fill = color(i), color = background, radius = math.min(7, w // 2, h // 2),
                text = w >= 22 and h >= 20 and label or nil, overflow = "ellipsis", padding = 0,
            } }
        end
    end
    return layout.positioned { height = height, fill = 0x0b101b, radius = 10, children = tiles }
end

local function details(monitor, index)
    local b = monitor.bounds
    local mode, placement = "Disabled", nil
    if b then
        local hz = monitor.refresh_mhz > 0 and string.format("%.6g Hz", monitor.refresh_mhz / 1000) or "Unknown Hz"
        mode = string.format("%d × %d   %s", monitor.width_px, monitor.height_px, hz)
        placement = string.format("%d × %d at %d, %d    %.4g×", b.width, b.height, b.x, b.y,
            monitor.scale.numerator / monitor.scale.denominator)
    end
    return layout.row { height = 32, gap = 8, children = {
        text.new { width = 128, text = monitor.name, text_align = "left", color = color(index), overflow = "ellipsis" },
        text.new { width = 218, text = mode, text_align = "left" },
        text.new { grow = 1, text = placement, text_align = "left", color = muted, overflow = "ellipsis" },
    } }
end

return { layer = layer.new {
    edge = "center", width = 700, height = 420, radius = 14, border = { width = 1, color = 0x394961 },
    on_scroll = function(delta) return rows.scroll(delta) ~= 0 end,
    view = function()
        local display = displays.get()
        local width, height = surface.size()
        if not display or width < 640 or height < 220 then
            return text.new { fill = background, color = muted, text = display and "Display map needs more space" or "Waiting for Snowman" }
        end
        local monitors = display.monitors
        local first, count = rows.fit(#monitors, math.min(4, (height - 180) // 40))
        local caption = string.format("%d connected", #monitors)
        if count < #monitors then caption = string.format("%d–%d of %d   •   Scroll", first, first + count - 1, #monitors) end
        local children = {
            layout.row { height = 28, children = {
                text.new { grow = 1, text = "Displays", text_align = "left" },
                text.new { width = 196, text = caption, color = muted },
            } },
            diagram(monitors, width - 40, height - 108 - 40 * count),
            layout.row { height = 24, color = muted, gap = 8, children = {
                text.new { width = 128, text = "Connector", text_align = "left" },
                text.new { width = 218, text = "Physical mode", text_align = "left" },
                text.new { grow = 1, text = "Logical size, origin and scale", text_align = "left" },
            } },
        }
        for i = first, first + count - 1 do children[#children + 1] = details(monitors[i], i) end
        return layout.column { padding = 20, gap = 8, fill = background, color = ink, children = children }
    end,
} }
