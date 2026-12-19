local outputs = require("wattle.outputs")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local image = require("wattle.image")
local keyboard = require("wattle.keyboard")
local popup = require("wattle.popup")
local workspaces = require("snowman.workspaces")
local windows = require("snowman.windows")
local focus = require("snowman.focus")
local notifications = require("wayspot.notifications")
local tray = require("wayspot.tray")
local apps = require("wayspot.apps")

local previous_key, next_key = "Left", "Right"

local function application_label(row, label, row_width, row_height, color)
    if row_width < 52 then return text.new { text = label, color = color } end
    local source = apps.icon(row)
    local side = math.min(18, row_height)
    local icon = source and image.new { source = source, width = side, height = side }
        or text.new { width = side, height = side, text = "◇", color = color }
    local top = (row_height - side) // 2
    local gutter = {}
    if top > 0 then gutter[1] = layout.row { height = top, children = {} } end
    gutter[#gutter + 1] = icon
    return layout.row {
        gap = 4, children = {
            layout.row { width = 6, children = {} },
            layout.column { width = side, children = gutter },
            text.new { width = row_width - side - 14, text = label, color = color },
        },
    }
end

local function taskbar(output)
    -- Each output owns its own keyboard selection. Never derive logical size from mode pixels.
    local selected, visible_workspaces = nil, {}
    local query, app_index, visible_apps = "", 1, {}
    local shortcut_down = false
    local bar_height = output.logical and math.max(32, math.min(56, output.logical.height // 16)) or 44

    local function launcher_key(key)
        if key.name == "space" then
            if key.pressed and key.logo and not key.control and not key.alt and not key.shift then
                shortcut_down = true
                return
            elseif not key.pressed and shortcut_down then
                shortcut_down = false
                return keyboard.leave()
            end
        end
        if key.control or key.alt or key.logo then return end
        if key.text then
            local input = string.gsub(key.text, "%c", "")
            if input ~= "" and #query + #input <= 80 then
                query, app_index = query .. input, 1
                return true
            end
            return
        end
        if key.name == "Escape" then return keyboard.leave() end
        if key.name == "BackSpace" and #query > 0 then
            local index = #query
            -- Skip UTF-8 continuation bytes so Backspace never splits a codepoint.
            while index > 1 and (string.byte(query, index) & 0xc0) == 0x80 do
                index = index - 1
            end
            query, app_index = string.sub(query, 1, index - 1), 1
            return true
        end
        if key.name == "Return" and visible_apps[app_index] then
            return apps.launch(visible_apps[app_index].id)
        end
        if #visible_apps == 0 then return end
        local backwards = key.name == "Up" or key.name == "Left" or key.name == "ISO_Left_Tab"
        local forwards = key.name == "Down" or key.name == "Right" or key.name == "Tab"
        if backwards or forwards then
            local delta = (backwards or key.name == "Tab" and key.shift) and -1 or 1
            app_index = (app_index - 1 + delta) % #visible_apps + 1
            return true
        end
    end

    return layer.new {
        output = output.name,
        edge = "bottom", width = "fill", height = bar_height, margin = 8, reserve = true,
        popup = popup.new {
            width = 360, height = 302,
            on_key = launcher_key,
            view = function()
                local width, height = layer.size()
                local inset, gap, row_height = 10, 5, 35
                if width <= 2 * inset or height <= 2 * inset + 44 then return text.new { fill = 0x121623 } end
                local content_width = width - 2 * inset
                local rows = {
                    layout.row { height = inset - gap, children = {} },
                    text.new {
                        width = content_width, height = 40, radius = 10, fill = 0x31537a,
                        text = query ~= "" and query or "Search apps · Esc closes",
                        color = 0xf4eeff,
                    },
                }
                local results, status = apps.search(query)
                visible_apps = {}
                if results then
                    local capacity = (height - inset - 40 - gap) // (row_height + gap)
                    if app_index > #results then app_index = 1 end
                    if capacity > 0 then
                        local first = ((app_index - 1) // capacity) * capacity + 1
                        for i = first, math.min(#results, first + capacity - 1) do
                            local app = results[i]
                            rows[#rows + 1] = button.new {
                                width = content_width, height = row_height, radius = 8,
                                fill = i == app_index and 0x81e5c4 or 0x252d40,
                                child = application_label(app, string.gsub(app.name, "%c", " "), content_width,
                                    row_height, i == app_index and 0x182b29 or 0xd3deff),
                                action = apps.launch(app.id),
                            }
                        end
                        visible_apps = results
                    end
                    if #results == 0 and height >= 85 then
                        rows[#rows + 1] = text.new { height = 30, text = "No matching apps", color = 0xd3deff }
                    end
                elseif status ~= "pending" and height >= 85 then
                    rows[#rows + 1] = text.new { height = 30, text = "Apps unavailable", color = 0xd3deff }
                end
                return layout.row {
                    fill = 0x121623,
                    children = {
                        layout.row { width = inset, children = {} },
                        layout.column { width = content_width, gap = gap, children = rows },
                    },
                }
            end,
        },
        on_key = function(key)
            if key.control or key.alt or key.logo then return end
            if key.name == "Escape" then return keyboard.leave() end
            if key.name == "Return" and selected then return focus.workspace(selected) end
            local delta = key.name == previous_key and -1 or key.name == next_key and 1
            if not delta then return end
            for index, workspace_id in ipairs(visible_workspaces) do
                if workspace_id == selected then
                    selected = visible_workspaces[(index - 1 + delta) % #visible_workspaces + 1]
                    return true
                end
            end
        end,
        view = function()
            local width, height = layer.size()
            local gap, padding = 6, 8
            local children, used = {}, 0
            local inset = math.min(8, math.max(0, (height - 23) // 2))
            local content_height = math.max(1, height - 1 - 2 * inset)
            local function add(node)
                local space = #children > 0 and gap or 0
                if used + space + node.width > width - 2 * padding then return false end
                children[#children + 1] = node
                used = used + space + node.width
                return true
            end

            local opened = popup.visible()
            if not opened then query, app_index, visible_apps, shortcut_down = "", 1, {}, false end
            local focused = keyboard.focused() and not opened
            if focused then
                add(text.new {
                    width = 168, radius = 14, corner_style = "continuous",
                    fill = 0x31537a, color = 0xd3deff, text = "Arrows · Enter · Esc",
                })
            else
                add(button.new {
                    width = 104, radius = 14, corner_style = "continuous",
                    fill = opened and 0x31537a or 0x273151, color = 0xd3deff, text = "Apps",
                    action = popup.toggle(),
                })
            end

            local workspace_list, workspace_status = workspaces.list()
            local workspace_room = width - 2 * padding - used + (#children == 0 and gap or 0)
            visible_workspaces = {}
            local selected_present, initial
            if not focused then selected = nil end
            for i = 1, math.min(6, #(workspace_list or {})) do
                local workspace = workspace_list[i]
                if i * (36 + gap) <= workspace_room then
                    visible_workspaces[i] = workspace.id
                    if not initial or workspace.active then initial = workspace.id end
                    if workspace.id == selected then selected_present = true end
                else
                    break
                end
            end
            if focused and not selected_present then selected = initial end
            for i, workspace_id in ipairs(visible_workspaces) do
                local workspace = workspace_list[i]
                add(button.new {
                    width = 36, radius = 8, text = tostring(workspace_id),
                    fill = workspace_id == selected and 0x81e5c4
                        or workspace.active and 0xf0bd8b or workspace.occupied and 0x333d57 or 0x1e2639,
                    color = (workspace_id == selected or workspace.active) and 0x251a16 or 0xd3deff,
                    action = focus.workspace(workspace_id),
                })
            end
            if workspace_status == "unavailable" then
                add(text.new { width = 164, radius = 8, text = "Snowman unavailable", fill = 0x333d57 })
            end

            local notice, notification_status = notifications.active()
            if notice then
                add(button.new {
                    width = 156, radius = 8, color = 0xf4eeff, fill = 0x685b9b,
                    text = (notice.label ~= "" and notice.label or "Alert") .. " ×",
                    action = notifications.dismiss(notice.generation),
                })
            else
                add(text.new {
                    width = 78, radius = 8, color = 0xd3deff,
                    text = notification_status == "unavailable" and "Alerts —" or "Alerts 0",
                    fill = 0x232d3f,
                })
            end

            local items, tray_status = tray.items()
            local menu = tray.menu()
            if tray_status == "unavailable" then
                add(text.new { width = 68, radius = 8, fill = 0x232d3f, text = "Tray —" })
            end
            if menu then
                add(button.new {
                    width = 75, radius = 8, fill = 0x31537a, text = "Menu ×",
                    action = tray.open_menu(menu.item),
                })
                for _, row in ipairs(menu.rows) do
                    local prefix = row.checked == nil and "" or row.checked and "✓ " or "○ "
                    local label = prefix .. string.gsub(row.label, "%c", " ")
                    local chip = row.separator and text.new { width = 2, fill = 0x35415d }
                        or row.enabled and not row.submenu and button.new {
                            width = 112, radius = 8, fill = 0x252d40, text = label,
                            action = tray.invoke_menu(menu.item, menu.generation, row.id),
                        }
                        or text.new { width = 112, radius = 8, fill = 0x252d40, color = 0x8b98ac, text = label }
                    if not add(chip) then break end
                end
            else
                for _, item in ipairs(items or {}) do
                    local icon_height = math.min(22, content_height)
                    local icon = item.icon and image.new { source = item.icon, width = 22, height = icon_height }
                        or text.new { width = 22, height = icon_height, text = "•" }
                    local action = item.can_activate and tray.activate(item.id)
                        or item.can_menu and tray.open_menu(item.id)
                    local chip = action and button.new {
                        width = 38, radius = 9, fill = 0x252d40, hover = 0x40516a, child = icon, action = action,
                    } or layout.row { width = 38, fill = 0x252d40, children = { icon } }
                    if not add(chip) then break end
                    if item.can_activate and item.can_menu then
                        if not add(button.new {
                            width = 24, radius = 8, fill = 0x252d40, text = "…",
                            action = tray.open_menu(item.id),
                        }) then break end
                    end
                end

                local window_list = windows.list()
                for i = 1, math.min(3, #(window_list or {})) do
                    local window = window_list[i]
                    local chip_width = 130
                    if used + gap + chip_width > width - 2 * padding then break end
                    add(button.new {
                        width = chip_width, radius = 8,
                        fill = window.active and 0xadc7fa or 0x252d40,
                        child = application_label(window, window.title, chip_width, content_height,
                            window.active and 0x18233b or 0xd3deff),
                        action = focus.window(window.id),
                    })
                end
            end

            if width <= 2 * padding or height < 2 then return text.new { fill = 0x121623 } end
            local content = {}
            if inset > 0 then content[1] = layout.row { height = inset, children = {} } end
            content[#content + 1] = layout.row { height = content_height, gap = gap, children = children }
            return layout.column {
                fill = 0x121623,
                children = {
                    text.new { height = 1, fill = 0x35415d },
                    layout.row {
                        height = height - 1,
                        children = {
                            layout.row { width = padding, children = {} },
                            layout.column { width = width - 2 * padding, children = content },
                        },
                    },
                },
            }
        end,
    }
end

return {
    layers = function()
        local bars = {}
        for _, output in ipairs(outputs.list()) do
            bars[#bars + 1] = taskbar(output)
        end
        return bars
    end,
}
