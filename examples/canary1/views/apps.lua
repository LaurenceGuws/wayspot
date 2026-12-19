local apps = require("wayspot.apps")
local button = require("wattle.button")
local field = require("wattle.field")
local keyboard = require("wattle.keyboard")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local application_label = require("views.app_label")

return function()
    local previous_query, app_index, visible_apps = "", 1, {}
    local first, slots, wheel_remainder = 1, 0, 0
    local shortcut_down = false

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
        if key.name == "Escape" and not key.pressed then
            return keyboard.leave()
        elseif key.name == "Return" and not key.pressed and visible_apps[app_index] then
            return apps.launch(visible_apps[app_index].id)
        end
        if #visible_apps == 0 then return end
        local arrows_back = key.name == "Up"
        local arrows_forward = key.name == "Down"
        local tab = not key.pressed and (key.name == "Tab" or key.name == "ISO_Left_Tab")
        if not (key.pressed and (arrows_back or arrows_forward) or tab) then return end
        local backwards = arrows_back or tab and (key.shift or key.name == "ISO_Left_Tab")
        app_index = (app_index - 1 + (backwards and -1 or 1)) % #visible_apps + 1
        return true
    end

    local function launcher_scroll(delta)
        if slots == 0 or #visible_apps <= slots then return false end
        local units_per_row = 15
        if wheel_remainder * delta < 0 then wheel_remainder = 0 end
        local total = wheel_remainder + delta
        local steps = (total < 0 and -1 or 1) * math.floor(math.abs(total) / units_per_row)
        local next_first, count = layout.row_range(#visible_apps, slots, first + steps)
        wheel_remainder = next_first == first + steps and total - steps * units_per_row or 0
        if next_first == first then return false end
        first = next_first
        -- Unlike the tray, keep the current app selected until it leaves the list.
        app_index = math.max(first, math.min(app_index, first + count - 1))
        return true
    end

    return layer.new {
        width = 360, height = 302,
        on_key = launcher_key, on_scroll = launcher_scroll, key_repeat = "text",
        view = function()
            local width, height = layer.size()
            local inset, gap, row_height = 10, 5, 35
            visible_apps, slots = {}, 0
            if width <= 2 * inset or height <= 2 * inset + 44 then return text.new { fill = 0x121623 } end
            local content_width = width - 2 * inset
            local rows = {
                layout.row { height = inset - gap, children = {} },
                field.new {
                    width = content_width, height = 40, radius = 10, fill = 0x31537a,
                    placeholder = "Search apps · Esc closes", padding = { left = 10, right = 10 },
                    color = 0xf4eeff, selection_fill = 0x567bb1,
                },
            }
            local query = field.text()
            if query ~= previous_query then
                previous_query, app_index, first, wheel_remainder = query, 1, 1, 0
            end
            local results, status = apps.search(query)
            if results then
                if app_index > #results then app_index = 1 end
                local list_height = height - inset - 40 - 2 * gap
                if #results ~= 0 and list_height > 0 then
                    rows[#rows + 1] = layout.rows {
                        height = list_height, row_height = row_height, gap = gap,
                        children = function(capacity)
                            if capacity == 0 then return {} end
                            slots = capacity
                            local requested = math.max(app_index - slots + 1, math.min(first, app_index))
                            local start, count = layout.row_range(#results, slots, requested)
                            first = start
                            local children = {}
                            for i = first, first + count - 1 do
                                local app = results[i]
                                children[#children + 1] = button.new {
                                    width = content_width, height = row_height, radius = 8,
                                    fill = i == app_index and 0x81e5c4 or 0x252d40,
                                    child = application_label(app, string.gsub(app.name, "%c", " "), content_width,
                                        row_height, i == app_index and 0x182b29 or 0xd3deff),
                                    action = apps.launch(app.id),
                                }
                            end
                            visible_apps = results
                            return children
                        end,
                    }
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
    }
end
