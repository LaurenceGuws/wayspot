local button = require("wattle.button")
local keyboard = require("wattle.keyboard")
local layout = require("wattle.layout")
local popup = require("wattle.popup")
local surface = require("wattle.surface")
local text = require("wattle.text")
local tray = require("wayspot.tray")
local viewport = require("wattle.viewport")
local look = require("look")

return function()
    local previous, range = nil, viewport.new()
    local function height_for_rows(count)
        return 40 + 28 * math.max(1, math.min(count, 10))
    end
    return popup.new {
        width = 248, height = height_for_rows(10), height_for_rows = height_for_rows,
        gap = 6, radius = 8, border = { width = 1, color = look.rim },
        on_scroll = function(delta) return range.scroll(delta) ~= 0 end,
        on_key = function(key)
            if key.pressed or key.name ~= "Escape" then return end
            return previous and previous.back or keyboard.leave()
        end,
        view = function()
            local menu = tray.menu()
            if not tray.same_menu(previous, menu) then range.reset() end
            previous = menu
            local _, height = surface.size()
            local label = menu and menu.title
            if not label or label == "" then label = "System tray" end
            if height < 40 then return text.new { fill = look.panel } end
            local heading = menu and menu.back and button.new {
                height = 24, text = "‹ Back", hover = look.hover, style = look.item, action = menu.back,
            } or text.new { height = 24, text = label, color = look.ink, overflow = "ellipsis" }
            return layout.column { fill = look.panel, padding = 8, children = {
                heading,
                layout.rows { height = height - 40, row_height = 28,
                    children = function(capacity)
                        local entries = menu and menu.rows or {}
                        local first, count = range.fit(#entries, capacity)
                        local rows = {}
                        for i = first, first + count - 1 do
                            local item = entries[i]
                            local mark = item.checked == nil and "" or item.checked and "✓  " or "○  "
                            local caption = mark .. item.label .. (item.submenu and "  ›" or "")
                            rows[#rows + 1] = item.action and button.new {
                                style = look.item, text = caption, text_align = "left", padding = { left = 8 },
                                hover = look.hover, action = item.action,
                            } or text.new { text = item.separator and "────────────" or caption, color = look.muted, overflow = "ellipsis" }
                        end
                        return rows
                    end,
                },
            } }
        end,
    }
end
