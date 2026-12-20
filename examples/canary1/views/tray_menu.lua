local tray = require("wayspot.tray")
local popup = require("wattle.popup")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local keyboard = require("wattle.keyboard")
local button = require("wattle.button")
local text = require("wattle.text")
local scroll_thumb = require("views.scroll_thumb")
local theme = require("theme")
local palette, space, style = theme.palette, theme.space, theme.styles

local inset, header, gap, row_height = space.compact_inset, 27, 2, 26
local max_rows = 12

local function menu_height(rows)
    return 2 * inset + header + math.max(1, math.min(rows, max_rows)) * (row_height + gap)
end

return function(bar_gap)
    local menu, selected
    local first, slots, wheel_remainder = 1, 0, 0

    local function last_start()
        local _, _, last = layout.row_range(#menu.rows, slots, first)
        return last
    end

    local function reveal_selected()
        if selected and slots > 0 then
            first = math.max(selected - slots + 1, math.min(first, selected))
        end
        local start, visible = layout.row_range(#menu.rows, slots, first)
        first = start
        return visible
    end
    local function move(delta)
        if not menu then return end
        local rows = menu.rows
        local start = selected or (delta > 0 and 0 or #rows + 1)
        local index = start + delta
        while rows[index] do
            if rows[index].enabled and not rows[index].separator then
                selected = index
                reveal_selected()
                return true
            end
            index = index + delta
        end
    end

    return popup.new {
        width = 260, height = menu_height(max_rows), height_for_rows = menu_height, gap = bar_gap,
        radius = theme.floating.radius, corner_style = theme.floating.corner_style, border = theme.floating.border,
        key_repeat = "navigation",
        view = function()
            local previous = menu
            menu = tray.menu()
            if menu and not tray.same_menu(previous, menu) then
                selected = tray.corresponding_row(previous, menu, selected)
                first, wheel_remainder = 1, 0
                if not selected then move(1) end
            end
            local width, height = layer.size()
            slots = 0
            if width <= 2 * inset + 24 or height <= 2 * inset + header + gap then
                return text.new { fill = palette.surface, text = "Menu needs more room" }
            end
            local heading
            if not menu then
                heading = text.new { height = header, text = "Loading menu…", style = style.menu_caption }
            elseif menu.back then
                heading = button.new { height = header, radius = 5, fill = 0x263651,
                    text = "‹ Back", style = style.menu_caption,
                    action = menu.back,
                }
            else
                local title = menu.title
                heading = text.new { height = header, text = title and title ~= "" and title or "Tray menu",
                    style = style.menu_caption, color = 0xc8d7f2,
                }
            end
            local body_height = height - 2 * inset - header - gap
            local rows
            if menu then
                local list_width = width - 2 * inset
                rows = layout.rows {
                    width = list_width, height = body_height, row_height = row_height, gap = gap,
                    children = function(capacity)
                        slots = math.min(max_rows, capacity)
                        local count = reveal_selected()
                        local visible = {}
                        for i = first, first + count - 1 do
                            local row = menu.rows[i]
                            if row.separator then
                                visible[#visible + 1] = layout.column { height = row_height, fill = i == selected and palette.selected or nil, children = {
                                    layout.row { height = (row_height - 1) // 2, children = {} },
                                    text.new { height = 1, fill = 0x364359 },
                                } }
                            else
                                local prefix = row.checked == nil and "" or row.checked and "✓ " or "○ "
                                local label = prefix .. row.label .. (row.submenu and "  ›" or "")
                                local invoke = row.action
                                local box = {
                                    height = row_height, text = label, style = style.rounded, radius = 5,
                                    fill = i == selected and palette.selected or 0x1b263a,
                                    color = not row.enabled and 0x8b98ac or (i == selected and palette.shell_accent or palette.text),
                                    hover = invoke and (i == selected and 0x3b587e or 0x29374e) or nil,
                                    expanded_fill = row.submenu and 0x2a4553 or nil, action = invoke,
                                }
                                visible[#visible + 1] = invoke and button.new(box) or text.new(box)
                            end
                        end
                        return visible
                    end,
                }
                rows = scroll_thumb(rows, list_width, body_height, #menu.rows, slots, first)
            end
            return theme.satin(layout.column { width = width, height = height, padding = inset, gap = gap,
                fill = palette.surface, children = { heading, rows },
            }, inset)
        end,
        on_scroll = function(delta)
            if not menu or slots < 1 or last_start() == 1 then return false end
            -- Accumulate small trackpad deltas; one ordinary wheel detent is 15 units.
            local units_per_row = 15
            if wheel_remainder * delta < 0 then wheel_remainder = 0 end
            local total = wheel_remainder + delta
            local steps = (total < 0 and -1 or 1) * math.floor(math.abs(total) / units_per_row)
            local next_first = layout.row_range(#menu.rows, slots, first + steps)
            wheel_remainder = next_first == first + steps and total - steps * units_per_row or 0
            if next_first == first then return false end
            -- Anchor the highlight to its slot, not to the item passing beneath it.
            if selected then selected = selected + next_first - first end
            first = next_first
            return true
        end,
        on_key = function(key)
            if key.control or key.alt or key.logo then return end
            if key.pressed then
                if key.name == "Up" then return move(-1) end
                if key.name == "Down" then return move(1) end
                return
            end
            if key.name == "Escape" and (not menu or not menu.back) then return keyboard.leave() end
            if not menu then return end
            local row = selected and menu.rows[selected]
            if (key.name == "Left" or key.name == "Escape") and menu.back then
                return menu.back
            end
            if key.name == "Return" or (key.name == "Right" and row and row.submenu) then
                return row and row.action
            end
        end,
    }
end
