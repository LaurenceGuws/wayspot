local apps = require("wayspot.apps")
local button = require("wattle.button")
local field = require("wattle.field")
local keyboard = require("wattle.keyboard")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local scroll_thumb = require("views.scroll_thumb")
local application_label = require("views.app_label")
local theme = require("theme")
local palette, space, style = theme.palette, theme.space, theme.styles

return function()
    local previous_query, app_index, visible_apps = "", 1, {}
    local first, slots, wheel_remainder = 1, 0, 0
    local total, window_first = 0, 1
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
        elseif key.name == "Return" and not key.pressed then
            local app = visible_apps[app_index - window_first + 1]
            if app then return apps.launch(app.id) end
            return
        end
        if total == 0 then return end
        local arrows_back = key.name == "Up"
        local arrows_forward = key.name == "Down"
        local tab = not key.pressed and (key.name == "Tab" or key.name == "ISO_Left_Tab")
        if not (key.pressed and (arrows_back or arrows_forward) or tab) then return end
        local backwards = arrows_back or tab and (key.shift or key.name == "ISO_Left_Tab")
        app_index = (app_index - 1 + (backwards and -1 or 1)) % total + 1
        return true
    end

    local function launcher_scroll(delta)
        if slots == 0 or total <= slots then return false end
        local units_per_row = 15
        if wheel_remainder * delta < 0 then wheel_remainder = 0 end
        local distance = wheel_remainder + delta
        local steps = (distance < 0 and -1 or 1) * math.floor(math.abs(distance) / units_per_row)
        local next_first, count = layout.row_range(total, slots, first + steps)
        wheel_remainder = next_first == first + steps and distance - steps * units_per_row or 0
        if next_first == first then return false end
        first = next_first
        -- Unlike the tray, keep the current app selected until it leaves the list.
        app_index = math.max(first, math.min(app_index, first + count - 1))
        return true
    end

    return layer.new {
        width = 360, height = 302,
        radius = style.shell_pill.radius, corner_style = style.rounded.corner_style,
        on_key = launcher_key, on_scroll = launcher_scroll, key_repeat = "text",
        view = function()
            local width, height = layer.size()
            local inset, gap, row_height = 10, 5, 35
            visible_apps, slots, total = {}, 0, 0
            if width <= 2 * inset or height <= 2 * inset + 44 then return text.new { fill = palette.shell_surface } end
            local content_width = width - 2 * inset
            local search = field.new {
                width = content_width, height = 40, style = style.rounded, radius = 10, fill = palette.search_face,
                placeholder = "Search apps · Esc closes", padding = space.horizontal,
                color = 0xf4eeff, selection_fill = 0x567bb1,
            }
            if content_width > 20 then
                search = layout.overlay {
                    width = content_width, height = 40, x = 10, y = 1, base = search,
                    decoration = text.new { width = content_width - 20, height = 1, fill = palette.search_lip },
                }
            end
            local rows = { layout.row { height = inset - gap, children = {} }, search }
            local query = field.text()
            if query ~= previous_query then
                previous_query, app_index, first, wheel_remainder = query, 1, 1, 0
            end
            local list_height = height - inset - 40 - 2 * gap
            if list_height > 0 then
                local list = layout.rows {
                    height = list_height, row_height = row_height, gap = gap,
                    children = function(capacity)
                        if capacity == 0 then return {} end
                        slots = capacity
                        local requested = math.max(app_index - slots + 1, math.min(first, app_index))
                        local results, status, page = apps.search(query, requested, slots)
                        if not results or page.total == 0 then
                            if status == "pending" then return {} end
                            return { text.new { height = row_height, text = results and "No matching apps" or "Apps unavailable", color = palette.shell_text } }
                        end
                        visible_apps, window_first, total = results, page.first, page.total
                        local start, count = layout.row_range(total, slots, requested)
                        first = start
                        app_index = math.max(first, math.min(app_index, first + count - 1))
                        local children = {}
                        for i = first, first + count - 1 do
                            local app = assert(results[i - window_first + 1], "app window does not cover visible rows")
                            children[#children + 1] = button.new {
                                width = content_width, height = row_height, style = style.shell_chip,
                                fill = i == app_index and palette.shell_accent or palette.shell_tile,
                                hover = i == app_index and palette.shell_accent_hover or palette.shell_hover,
                                child = application_label(app, app.name, content_width,
                                    row_height, i == app_index and 0x182b29 or palette.shell_text),
                                action = apps.launch(app.id),
                            }
                        end
                        return children
                    end,
                }
                rows[#rows + 1] = scroll_thumb(list, content_width, list_height, total, slots, first)
            end
            local body = layout.row {
                fill = palette.surface,
                children = {
                    layout.row { width = inset, children = {} },
                    layout.column { width = content_width, gap = gap, children = rows },
                },
            }
            -- Let the top rim catch light and fade into the matte panel before
            -- the search field. Change channels by one step, not hard stripes.
            local wash = {}
            for i, shade in ipairs({ 0x171f2e, 0x161e2d, 0x151d2c, 0x141c2b, 0x131b2a, 0x121a29 }) do
                wash[i] = text.new { height = i <= 3 and 1 or 2, fill = shade }
            end
            return theme.list_frame(layout.overlay {
                base = body, y = 1, decoration = layout.column { height = inset - 1, children = wash },
            }, width, height)
        end,
    }
end
