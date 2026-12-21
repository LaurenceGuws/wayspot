local apps = require("wayspot.apps")
local button = require("wattle.button")
local field = require("wattle.field")
local keyboard = require("wattle.keyboard")
local layer = require("wattle.layer")
local surface = require("wattle.surface")
local viewport = require("wattle.viewport")
local layout = require("wattle.layout")
local text = require("wattle.text")
local scroll_thumb = require("views.scroll_thumb")
local application_label = require("views.app_label")
local theme = require("theme")
local palette, space, style = theme.palette, theme.space, theme.styles

return function()
    local previous_query, app_index, visible_apps = "", 1, {}
    local view_range = viewport.new()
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
        if total == 0 or #visible_apps == 0 then return end
        local arrows_back = key.name == "Up"
        local arrows_forward = key.name == "Down"
        local tab = not key.pressed and (key.name == "Tab" or key.name == "ISO_Left_Tab")
        if not (key.pressed and (arrows_back or arrows_forward) or tab) then return end
        local backwards = arrows_back or tab and (key.shift or key.name == "ISO_Left_Tab")
        app_index = (app_index - 1 + (backwards and -1 or 1)) % total + 1
        return true
    end

    local function launcher_scroll(delta)
        if view_range.scroll(delta) == 0 then return false end
        local first, count = view_range.range()
        -- Unlike the tray, keep the current app selected until it leaves the list.
        app_index = math.max(first, math.min(app_index, first + count - 1))
        return true
    end

    return layer.new(theme.floating_options {
        edge = "center", level = "overlay",
        width = 360, height = 302,
        on_key = launcher_key, on_scroll = launcher_scroll, key_repeat = "text",
        view = function()
            local width, height = surface.size()
            local inset, gap, row_height = 10, 5, 35
            visible_apps = {}
            if width <= 2 * inset or height <= 2 * inset + 44 then
                view_range.fit(total, 0)
                return text.new { fill = palette.shell_surface }
            end
            local content_width = width - 2 * inset
            local search = theme.search_box(content_width, 40, "Search apps · Esc closes")
            local rows = { layout.row { height = inset - gap, children = {} }, search }
            local query = field.text()
            if query ~= previous_query then
                previous_query, app_index, total = query, 1, 0
                view_range.reset()
            end
            local list_height = height - inset - 40 - 2 * gap
            if list_height > 0 then
                local list = layout.rows {
                    height = list_height, row_height = row_height, gap = gap,
                    children = function(capacity)
                        view_range.fit(total, capacity)
                        if capacity == 0 then return {} end
                        local requested = view_range.reveal(app_index)
                        local page = apps.search(query, requested, capacity)
                        total = page.total
                        local first, count = view_range.fit(total, capacity)
                        local results = page.rows
                        if not results or total == 0 then
                            if page.status == "pending" then return {} end
                            return { text.new { height = row_height, text = results and "No matching apps" or "Apps unavailable", color = palette.shell_text } }
                        end
                        visible_apps, window_first = results, page.first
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
                local first, count = view_range.range()
                rows[#rows + 1] = scroll_thumb(list, content_width, list_height, total, count, first)
            end
            local body = layout.row {
                fill = palette.surface,
                children = {
                    layout.row { width = inset, children = {} },
                    layout.column { width = content_width, gap = gap, children = rows },
                },
            }
            return theme.satin(body, inset)
        end,
    })
end
