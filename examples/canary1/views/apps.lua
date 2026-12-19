local apps = require("wayspot.apps")
local button = require("wattle.button")
local keyboard = require("wattle.keyboard")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local application_label = require("views.app_label")

return function()
    local query, app_index, visible_apps = "", 1, {}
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
        if key.name == "BackSpace" then
            if not key.pressed or #query == 0 then return end
            local index = #query
            -- Skip UTF-8 continuation bytes so Backspace never splits a codepoint.
            while index > 1 and (string.byte(query, index) & 0xc0) == 0x80 do index = index - 1 end
            query, app_index = string.sub(query, 1, index - 1), 1
            return true
        elseif key.text then
            local input = string.gsub(key.text, "%c", "")
            if input ~= "" and #query + #input <= 80 then
                query, app_index = query .. input, 1
                return true
            end
            return
        elseif key.name == "Escape" and not key.pressed then
            return keyboard.leave()
        elseif key.name == "Return" and not key.pressed and visible_apps[app_index] then
            return apps.launch(visible_apps[app_index].id)
        end
        if #visible_apps == 0 then return end
        local arrows_back = key.name == "Up" or key.name == "Left"
        local arrows_forward = key.name == "Down" or key.name == "Right"
        local tab = not key.pressed and (key.name == "Tab" or key.name == "ISO_Left_Tab")
        if not (key.pressed and (arrows_back or arrows_forward) or tab) then return end
        local backwards = arrows_back or tab and (key.shift or key.name == "ISO_Left_Tab")
        app_index = (app_index - 1 + (backwards and -1 or 1)) % #visible_apps + 1
        return true
    end

    return layer.new {
        width = 360, height = 302,
        on_key = launcher_key, key_repeat = "text",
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
    }
end
