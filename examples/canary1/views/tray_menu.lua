local tray = require("wayspot.tray")
local popup = require("wattle.popup")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local keyboard = require("wattle.keyboard")
local button = require("wattle.button")
local text = require("wattle.text")

local inset, header, gap, row_height = 8, 27, 2, 26
local max_rows = 12

local function menu_height(rows)
    return 2 * inset + header + math.max(1, math.min(rows, max_rows)) * (row_height + gap)
end

return function()
    local menu, generation, selected
    local first, slots, wheel_remainder = 1, 0, 0

    local function last_start()
        return math.max(1, #menu.rows - slots + 1)
    end

    local function reveal_selected()
        if selected and slots > 0 then
            first = math.max(selected - slots + 1, math.min(first, selected))
        end
        first = math.min(first, last_start())
    end
    local function action(row)
        if not row or row.separator or not row.enabled then return end
        local activate = row.submenu and tray.navigate_menu or tray.invoke_menu
        return activate(menu.item, menu.generation, row.id)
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
        width = 260, height = menu_height(max_rows), height_for_rows = menu_height,
        key_repeat = "navigation",
        view = function()
            local previous = menu
            menu = tray.menu()
            if menu and menu.generation ~= generation then
                local wanted
                if previous and previous.item == menu.item then
                    if previous.parent == menu.parent then
                        wanted = selected and previous.rows[selected].id
                    else
                        wanted = previous.parent -- Return to the row that opened the child.
                    end
                end
                generation, selected = menu.generation, nil
                first, wheel_remainder = 1, 0
                for i, row in ipairs(menu.rows) do
                    if row.id == wanted and row.enabled and not row.separator then selected = i; break end
                end
                if not selected then move(1) end
            end
            local width, height = layer.size()
            local side = { left = 8, right = 8 }
            slots = 0
            if width <= 2 * inset + 24 or height <= 2 * inset + header + gap then
                return text.new { fill = 0x121a29, text = "Menu needs more room" }
            end
            local heading
            if not menu then
                heading = text.new { height = header, text = "Loading menu…", text_align = "left", padding = side }
            elseif menu.parent ~= 0 then
                heading = button.new { height = header, radius = 5, fill = 0x263651,
                    text = "‹ Back", text_align = "left", padding = side,
                    action = tray.navigate_menu(menu.item, menu.generation, -1),
                }
            else
                local items = tray.items()
                local title
                for _, item in ipairs(items or {}) do
                    if item.id == menu.item then title = item.title; break end
                end
                title = title and string.gsub(title, "%c", " "):match("^%s*(.-)%s*$")
                heading = text.new { height = header, text = title and title ~= "" and title or "Tray menu",
                    text_align = "left", padding = side, overflow = "ellipsis", color = 0xc8d7f2,
                }
            end
            local body_height = height - 2 * inset - header - gap
            local rows, track
            if menu then
                slots = math.min(max_rows, (body_height + gap) // (row_height + gap))
                reveal_selected()
                local clipped = slots > 0 and #menu.rows > slots
                local rail, rail_gap = 4, 5
                local list_width = width - 2 * inset - (clipped and rail + rail_gap or 0)
                rows = layout.rows {
                    width = list_width, height = body_height, row_height = row_height, gap = gap,
                    children = function(capacity)
                        local visible = {}
                        if capacity < 1 then return visible end
                        for i = first, math.min(#menu.rows, first + slots - 1) do
                            local row = menu.rows[i]
                            if row.separator then
                                visible[#visible + 1] = layout.column { height = row_height, fill = i == selected and 0x344d72 or nil, children = {
                                    layout.row { height = (row_height - 1) // 2, children = {} },
                                    text.new { height = 1, fill = 0x364359 },
                                } }
                            else
                                local prefix = row.checked == nil and "" or row.checked and "✓ " or "○ "
                                local label = prefix .. string.gsub(row.label, "%c", " ") .. (row.submenu and "  ›" or "")
                                local invoke = action(row)
                                local box = {
                                    height = row_height, text = label, text_align = "left", overflow = "ellipsis", padding = side,
                                    radius = 5, fill = i == selected and 0x344d72 or 0x1b263a,
                                    color = row.enabled and 0xe0eaf6 or 0x8b98ac,
                                    hover = invoke and 0x415d85 or nil, action = invoke,
                                }
                                visible[#visible + 1] = invoke and button.new(box) or text.new(box)
                            end
                        end
                        return visible
                    end,
                }
                if clipped then
                    local thumb = math.max(12, body_height * slots // #menu.rows)
                    local offset = (body_height - thumb) * (first - 1) // (#menu.rows - slots)
                    local segments = {}
                    if offset > 0 then segments[1] = text.new { height = offset } end
                    segments[#segments + 1] = text.new { height = thumb, radius = 2, fill = 0x9bb5df }
                    track = layout.column { width = rail, height = body_height, fill = 0x263651, children = segments }
                end
                rows = layout.row { height = body_height, gap = rail_gap, children = { rows, track } }
            end
            return layout.column { width = width, height = height, padding = inset, gap = gap,
                fill = 0x121a29, children = { heading, rows },
            }
        end,
        on_scroll = function(delta)
            if not menu or slots < 1 or last_start() == 1 then return false end
            -- Accumulate small trackpad deltas; one ordinary wheel detent is 15 units.
            local units_per_row = 15
            if wheel_remainder * delta < 0 then wheel_remainder = 0 end
            local total = wheel_remainder + delta
            local steps = (total < 0 and -1 or 1) * math.floor(math.abs(total) / units_per_row)
            local next_first = math.max(1, math.min(last_start(), first + steps))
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
            if key.name == "Escape" and (not menu or menu.parent == 0) then return keyboard.leave() end
            if not menu then return end
            local row = selected and menu.rows[selected]
            if (key.name == "Left" or key.name == "Escape") and menu.parent ~= 0 then
                return tray.navigate_menu(menu.item, menu.generation, -1)
            end
            if key.name == "Return" or (key.name == "Right" and row and row.submenu) then
                return action(row)
            end
        end,
    }
end
