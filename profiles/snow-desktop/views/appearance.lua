local displays = require("snowman.displays")
local button = require("wattle.button")
local layout = require("wattle.layout")
local text = require("wattle.text")
local box = require("wattle.box")
local theme = require("theme")
local palette = theme.palette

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
    local selected, observed, draft
    local function gap_editor()
        local display = displays.get()
        local outputs, index = {}, 1
        for _, monitor in ipairs(display and display.monitors or {}) do
            if monitor.output_id and monitor.gap ~= nil then
                outputs[#outputs + 1] = monitor
                if monitor.output_id == selected then index = #outputs end
            end
        end
        local monitor = outputs[index]
        if not monitor then
            selected, observed, draft = nil, nil, nil
            return plain("Output spacing unavailable", 70)
        end
        -- Only the watch confirms a change. Never transfer a draft to another output.
        if selected ~= monitor.output_id or observed ~= monitor.gap then
            selected, observed, draft = monitor.output_id, monitor.gap, monitor.gap
        end
        local function step(name, label, value)
            return control(name, function() draft = value; return true end,
                { width = 40, text = label, padding = 0 })
        end
        local function cycle(delta)
            return function()
                selected, observed = outputs[1 + (index - 1 + delta) % #outputs].output_id, nil
                return true
            end
        end
        local heading = plain(string.format("Gaps · %s   /   Live: %d px", monitor.name, observed), 30)
        if #outputs > 1 then
            heading.grow = 1
            heading = layout.row { height = 30, gap = 6, children = {
                control("gap-prev", cycle(-1), { width = 30, text = "<" }), heading,
                control("gap-next", cycle(1), { width = 30, text = ">" }),
            } }
        end
        local apply = draft ~= observed and button.new { width = 80, text = "Apply", style = theme.styles.button,
            fill = palette.shell_accent, color = palette.pane, action = displays.set_gap(selected, draft) }
            or text.new { width = 80, text = "Current", color = palette.muted }
        return layout.column { height = 70, gap = 6, children = {
            heading,
            layout.row { height = 34, gap = 6, children = {
                step("gap-zero", "0", 0),
                step("gap-less", "−", math.max(0, draft - 1)),
                text.new { grow = 1, text = draft .. " px", color = palette.text },
                step("gap-more", "+", math.min(255, draft + 1)),
                apply,
            } },
        } }
    end

    return function(height)
        local gaps = gap_editor()
        if height < 360 then return gaps end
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
        local preview_height = math.max(88, height - 272)
        local bar = layout.row { height = bar_height, gap = 5, padding = 6, fill = palette.shell_surface, radius = 12, children = {
            text.new { width = 35, fill = accent_color, radius = 6, color = palette.pane, text = "1", padding = 0 },
            text.new { width = 35, fill = palette.shell_tile, radius = 6, text = "2", padding = 0 },
            text.new { grow = 1, fill = palette.shell_tile, radius = 6, text = "Terminal", color = palette.shell_text, overflow = "ellipsis" },
            text.new { width = 64, fill = palette.shell_action, radius = 6, text = "12:45", color = palette.shell_text, padding = 0 },
        } }
        return layout.column { grow = 1, gap = 6, children = {
            gaps,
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
            plain("Accent and density are previews only", 22),
        } }
    end
end
