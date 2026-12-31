-- Local preview state belongs to this Settings window, never the mounted bar.
local layout = require("wattle.layout")
local text = require("wattle.text")
local box = require("wattle.box")
local palette = require("theme").palette

local accents = {
    { name = "Mint", value = palette.shell_accent },
    { name = "Glacier", value = 0x98bdff },
    { name = "Amber", value = 0xffc692 },
}
local densities = {
    { name = "Compact", height = 32 },
    { name = "Comfortable", height = 44 },
    { name = "Spacious", height = 56 },
}

return function(control, plain)
    local accent, density = 1, 2
    return function(height)
        if height < 284 then return text.new { grow = 1, text = "Enlarge window to preview appearance", color = palette.muted } end
        local accent_color, bar_height = accents[accent].value, densities[density].height
        local swatches, spacing = {}, {}
        for index, item in ipairs(accents) do
            swatches[#swatches + 1] = control("accent:" .. index, function() accent = index; return true end,
                { grow = 1, text = item.name, fill = item.value, hover = item.value, color = palette.pane,
                    radius = accent == index and 10 or 4 })
        end
        for index, item in ipairs(densities) do
            spacing[#spacing + 1] = control("density:" .. index, function() density = index; return true end,
                { grow = 1, text = item.name, fill = density == index and palette.selected or palette.row, overflow = "ellipsis" })
        end
        local preview_height = math.max(88, height - 196)
        local bar = layout.row { height = bar_height, gap = 5, padding = 6, fill = palette.shell_surface, radius = 12, children = {
            text.new { width = 35, fill = accent_color, radius = 6, color = palette.pane, text = "1", padding = 0 },
            text.new { width = 35, fill = palette.shell_tile, radius = 6, text = "2", padding = 0 },
            text.new { grow = 1, fill = palette.shell_tile, radius = 6, text = "Terminal", color = palette.shell_text, overflow = "ellipsis" },
            text.new { width = 64, fill = palette.shell_action, radius = 6, text = "12:45", color = palette.shell_text, padding = 0 },
        } }
        return layout.column { grow = 1, gap = 6, children = {
            plain("TASKBAR PREVIEW"),
            layout.column { height = preview_height, gap = 4, padding = 10, fill = palette.pane, radius = 9, children = {
                preview_height < 200 and box.new { grow = 1 } or layout.row {
                    grow = 1, padding = 12, gap = 12, children = {
                        layout.column { grow = 2, fill = 0x0b101b, radius = 9, padding = 12, gap = 10, children = {
                            text.new { height = 24, text = "Terminal", color = palette.muted },
                            text.new { grow = 1, text = "  >  _", text_align = "left", color = accent_color },
                        } },
                        layout.column { grow = 1, gap = 12, children = {
                            box.new { grow = 1, fill = palette.row, radius = 9 },
                            box.new { grow = 1, fill = palette.shell_tile, radius = 9 },
                        } },
                    },
                },
                bar,
            } },
            plain("Accent · " .. accents[accent].name, 22),
            layout.row { height = 34, gap = 6, children = swatches },
            plain("Density · " .. densities[density].name, 22),
            layout.row { height = 34, gap = 6, children = spacing },
            plain("Preview only · live taskbar and profile remain unchanged", 22),
        } }
    end
end
