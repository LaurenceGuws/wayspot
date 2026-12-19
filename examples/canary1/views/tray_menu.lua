local tray = require("wayspot.tray")
local popup = require("wattle.popup")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local keyboard = require("wattle.keyboard")
local button = require("wattle.button")
local text = require("wattle.text")

return function()
    local menu, generation, selected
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
                return true
            end
            index = index + delta
        end
    end

    return popup.new {
        width = 260, height = 246, key_repeat = "navigation",
        view = function()
            menu = tray.menu()
            if menu and menu.generation ~= generation then
                generation, selected = menu.generation, nil
                move(1)
            end
            local width, height = layer.size()
            local inset, header, gap, row_height = 8, 27, 2, 26
            local side = { left = 8, right = 8 }
            if width <= 2 * inset + 24 or height <= 2 * inset + header then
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
                heading = text.new { height = header, text = title and title ~= "" and string.gsub(title, "%c", " ") or "Tray menu",
                    text_align = "left", padding = side, overflow = "ellipsis", color = 0xc8d7f2,
                }
            end
            local rows = menu and layout.rows {
                height = height - 2 * inset - header - gap,
                row_height = row_height, gap = gap,
                children = function(slots)
                    local visible = {}
                    if slots < 1 then return visible end
                    local first = math.max(1, (selected or 1) - slots + 1)
                    for i = first, math.min(#menu.rows, first + slots - 1) do
                        local row = menu.rows[i]
                        if row.separator then
                            visible[#visible + 1] = layout.column { height = row_height, children = {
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
            } or nil
            return layout.column { width = width, height = height, padding = inset, gap = gap,
                fill = 0x121a29, children = { heading, rows },
            }
        end,
        on_key = function(key)
            if key.control or key.alt or key.logo then return end
            if key.pressed then
                if key.name == "Up" then return move(-1) end
                if key.name == "Down" then return move(1) end
                return
            end
            if key.name == "Escape" then return keyboard.leave() end
            if not menu then return end
            local row = selected and menu.rows[selected]
            if key.name == "Left" and menu.parent ~= 0 then
                return tray.navigate_menu(menu.item, menu.generation, -1)
            end
            if key.name == "Return" or (key.name == "Right" and row and row.submenu) then
                return action(row)
            end
        end,
    }
end
