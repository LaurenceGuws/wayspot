local appearance = require("views.appearance")
local window = require("wattle.window")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local displays = require("snowman.displays")
local framed_window = require("views.framed_window")
local theme = require("theme")
local palette = theme.palette

local colors = { 0x81e5c4, 0x98bdff, 0xffc692, 0xd2aeff }
local function color(index) return colors[1 + (index - 1) % #colors] end
local function timing(mode)
    return string.format("%d × %d   %.3f Hz", mode.width, mode.height, mode.refresh_mhz / 1000)
end

-- All rectangles use the same logical coordinate transform, not their mode pixels.
local function diagram(monitors, width, height, selected)
    local left, top, right, bottom
    for _, monitor in ipairs(monitors) do
        local b = monitor.bounds
        if b then
            left, top = math.min(left or b.x, b.x), math.min(top or b.y, b.y)
            right = math.max(right or b.x, b.x + b.width)
            bottom = math.max(bottom or b.y, b.y + b.height)
        end
    end
    if not left then
        return text.new { height = height, text = "No active displays", color = palette.muted, fill = palette.pane, radius = 9 }
    end
    local scale = math.min((width - 24) / (right - left), (height - 24) / (bottom - top))
    local x0, y0 = (width - (right - left) * scale) / 2, (height - (bottom - top) * scale) / 2
    local children = {}
    for index, monitor in ipairs(monitors) do
        local b = monitor.bounds
        if b then
            local x = math.floor(x0 + (b.x - left) * scale)
            local y = math.floor(y0 + (b.y - top) * scale)
            local w = math.max(1, math.floor(x0 + (b.x + b.width - left) * scale) - x - 2)
            local h = math.max(1, math.floor(y0 + (b.y + b.height - top) * scale) - y - 2)
            local label = (w >= 76 and h >= 24) and monitor.name or (w >= 24 and h >= 20) and tostring(index) or nil
            children[#children + 1] = { x = x + 1, y = y + 1, node = text.new {
                width = w, height = h, fill = color(index), fill_opacity = index == selected and 255 or 180,
                color = palette.pane, radius = math.min(7, w // 2, h // 2), text = label, padding = 0, overflow = "ellipsis",
            } }
        end
    end
    return layout.positioned { height = height, fill = 0x0b101b, radius = 10, children = children }
end

local function plain(label, height)
    return text.new { text = label, height = height or 26, text_align = "left", color = palette.muted, overflow = "ellipsis" }
end

return function()
    local page = "displays"
    local last, selected, chosen = nil, 1, nil
    local connector_page, mode_page = 1, 1
    local connector_slots, mode_slots = 1, 1
    local actions = {}

    -- Tokens are valid only for this painted view; data choices also include
    -- the display revision, connector ID, and advertised-mode row.
    local function control(token, callback, spec)
        actions[token] = callback
        spec.action = window.action(token)
        spec.style = spec.style or theme.styles.button
        return button.new(spec)
    end

    local appearance_page = appearance(control, plain)

    local function select_connector(index)
        selected, chosen, mode_page = index, nil, 1
        return true
    end

    local function sync(display)
        if not display or not last or last.revision ~= display.revision then
            selected, chosen, connector_page, mode_page = 1, nil, 1, 1
        elseif chosen then
            local previous, current = last.monitors[selected], display.monitors[selected]
            local a = previous and previous.modes and previous.modes[chosen]
            local b = current and current.modes and current.modes[chosen]
            if not previous or not current or previous.id ~= current.id or not a or not b or
                a.width ~= b.width or a.height ~= b.height or a.refresh_mhz ~= b.refresh_mhz or a.preferred ~= b.preferred then
                chosen, mode_page = nil, 1
            end
        end
        last = display
    end

    local function display_page(width, height)
        local display = displays.get()
        sync(display)
        if not display then
            return text.new { grow = 1, fill = palette.pane, radius = 9, text = "Waiting for Snowman display inventory", color = palette.muted }
        end
        local monitors = display.monitors
        if #monitors == 0 then
            return text.new { grow = 1, fill = palette.pane, radius = 9, text = "No connected displays", color = palette.muted }
        end
        selected = math.max(1, math.min(#monitors, selected))
        local monitor = monitors[selected]
        local modes = monitor.modes or {}
        local b = monitor.bounds
        local map_height = math.min(380, math.max(64, height < 400 and height // 3 or height * 2 // 5))
        if height < 284 then return text.new { grow = 1, text = "Enlarge window to browse display modes", color = palette.muted } end

        local prefix = tostring(display.revision) .. ":"
        connector_slots = math.max(1, math.min(4, (width - 80) // 112))
        local max_connector_page = math.max(1, #monitors - connector_slots + 1)
        connector_page = math.min(connector_page, max_connector_page)
        local tabs = {}
        if max_connector_page > 1 then tabs[#tabs + 1] = control("connectors-prev:" .. prefix, function()
            connector_page = math.max(1, connector_page - connector_slots)
            return true
        end, { width = 28, text = "<" }) end
        for index = connector_page, math.min(#monitors, connector_page + connector_slots - 1) do
            local item = monitors[index]
            tabs[#tabs + 1] = control("connector:" .. prefix .. tostring(item.id), function()
                return select_connector(index)
            end, { grow = 1, text = item.name, text_align = "left", padding = 6, overflow = "ellipsis",
                color = color(index), fill = index == selected and palette.selected or palette.row })
        end
        if max_connector_page > 1 then tabs[#tabs + 1] = control("connectors-next:" .. prefix, function()
            connector_page = math.min(max_connector_page, connector_page + connector_slots)
            return true
        end, { width = 28, text = ">" }) end

        local actual = b and timing { width = monitor.width_px, height = monitor.height_px, refresh_mhz = monitor.refresh_mhz } or "Disabled"
        local logical = b and string.format("%d × %d at %d, %d · %.4g×", b.width, b.height, b.x, b.y, monitor.scale.numerator/monitor.scale.denominator) or "No logical output"
        local children = {
            plain(string.format("DISPLAY ARRANGEMENT   ·   %d connected", #monitors)),
            diagram(monitors, width, map_height, selected),
            layout.row { height = 34, gap = 6, children = tabs },
            layout.row { height = 26, gap = 8, children = {
                text.new { grow = 1, text = actual, text_align = "left", color = palette.text, overflow = "ellipsis" },
                text.new { grow = 1, text = logical, text_align = "right", color = palette.muted, overflow = "ellipsis" },
            } },
        }
        -- Reserve enough painted nodes for every connector and for the chrome.
        mode_slots = math.max(1, math.min(24, (height - map_height - 157) // 31, 34 - #monitors))
        local max_mode_page = math.max(1, #modes - mode_slots + 1)
        mode_page = math.min(mode_page, max_mode_page)
        local last_mode = math.min(#modes, mode_page + mode_slots - 1)
        local status = monitor.modes == nil and "Mode inventory unavailable" or #modes == 0 and "No advertised modes" or
            string.format("MODES   %d–%d of %d%s", mode_page, last_mode, #modes, monitor.modes_truncated and " (partial)" or "")
        local heading = { text.new { grow = 1, text = status, text_align = "left", color = palette.muted, overflow = "ellipsis" } }
        if max_mode_page > 1 then
            heading[#heading + 1] = control("modes-prev:" .. prefix, function() mode_page = math.max(1, mode_page - mode_slots); return true end, { width = 28, text = "<" })
            heading[#heading + 1] = control("modes-next:" .. prefix, function() mode_page = math.min(max_mode_page, mode_page + mode_slots); return true end, { width = 28, text = ">" })
        end
        children[#children + 1] = layout.row { height = 24, gap = 6, children = heading }
        for index = mode_page, last_mode do
            local mode = modes[index]
            local current = monitor.enabled and mode.width == monitor.width_px and mode.height == monitor.height_px and mode.refresh_mhz == monitor.refresh_mhz
            local badges = current and "  ·  Current" or ""
            if mode.preferred then badges = badges .. "  ·  Preferred" end
            if chosen == index then badges = badges .. "  ·  Selected" end
            children[#children + 1] = control("mode:" .. prefix .. tostring(monitor.id) .. ":" .. tostring(index), function()
                chosen = index
                return true
            end, { height = 26, text = timing(mode) .. badges, overflow = "ellipsis", text_align = "left",
                fill = chosen == index and palette.selected or palette.row, color = chosen == index and palette.heading or palette.text })
        end
        if chosen then
            children[#children + 1] = plain("Preview only: " .. timing(modes[chosen]) .. " · not applied", 22)
        else
            children[#children + 1] = plain("Select a timing to preview your choice. No display settings change.", 22)
        end
        return layout.column { grow = 1, gap = 5, children = children }
    end

    return framed_window {
        title = "Settings", app_id = "wayspot.settings",
        width = 900, height = 620, min_width = 360, min_height = 270,
        on_action = function(token)
            local callback = actions[token]
            return callback and callback() or false
        end,
        on_scroll = function(delta)
            if page ~= "displays" or not last or not last.monitors[selected] then return false end
            local count = #(last.monitors[selected].modes or {})
            local next_page = math.max(1, math.min(math.max(1, count - mode_slots + 1), mode_page + (delta > 0 and 1 or -1)))
            if next_page == mode_page or delta == 0 then return false end
            mode_page = next_page
            return true
        end,
        content = function(width, height)
            actions = {}
            local sidebar = width >= 720
            local body_width, body_height = width - 20, height - 98
            local navigation, content
            if sidebar then
                navigation = layout.column { width = 146, padding = 8, gap = 8, fill = palette.pane, radius = 9, children = {
                    plain("SETTINGS", 24),
                    control("displays", function() page = "displays"; return true end,
                        { height = 36, text = "Displays", fill = page == "displays" and palette.selected or palette.row }),
                    control("appearance", function() page = "appearance"; return true end,
                        { height = 36, text = "Appearance", fill = page == "appearance" and palette.selected or palette.row }),
                } }
                body_width = body_width - 154
            else
                navigation = layout.row { height = 36, gap = 6, children = {
                    control("displays", function() page = "displays"; return true end,
                        { grow = 1, text = "Displays", fill = page == "displays" and palette.selected or palette.row }),
                    control("appearance", function() page = "appearance"; return true end,
                        { grow = 1, text = "Appearance", fill = page == "appearance" and palette.selected or palette.row }),
                } }
                body_height = body_height - 44
            end
            if page == "displays" then content = display_page(body_width, body_height)
            else
                last, chosen = nil, nil
                content = appearance_page(body_height)
            end
            local container = sidebar and layout.row or layout.column
            return container { grow = 1, gap = 8, children = { navigation, content } },
                text.new { grow = 1, text = page == "appearance" and "Gaps apply to this session only" or "Local preview · no changes applied", color = palette.muted, text_align = "left", overflow = "ellipsis" }
        end,
    }
end
