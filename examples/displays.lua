-- Logical bounds define placement. Pixel dimensions describe the active mode.
local displays = require("snowman.displays")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local surface = require("wattle.surface")
local text = require("wattle.text")
local button = require("wattle.button")
local keyboard = require("wattle.keyboard")
local rows = require("wattle.viewport").new()
local revision, monitors, selected, mode_index, choice = nil, {}, 1, nil, nil
local wheel = 0
local colors = { 0x81e5c4, 0x98bdff, 0xffc692, 0xd2aeff }
local ink, muted, background = 0xe0eaf6, 0xa6b8ce, 0x121623

local function color(i)
    return colors[1 + (i - 1) % #colors]
end

local function diagram(monitors, width, height)
    local left, top, right, bottom
    for _, monitor in ipairs(monitors) do
        local b = monitor.bounds
        if b then
            left, top = math.min(left or b.x, b.x), math.min(top or b.y, b.y)
            right = math.max(right or b.x, b.x + b.width)
            bottom = math.max(bottom or b.y, b.y + b.height)
        end
    end
    if not left then return text.new { height = height, text = "No active outputs" } end

    local ratio = math.min((width - 32) / (right - left), (height - 32) / (bottom - top))
    local x0 = (width - (right - left) * ratio) / 2
    local y0 = (height - (bottom - top) * ratio) / 2
    local tiles = {}
    for i, monitor in ipairs(monitors) do
        local b = monitor.bounds
        if b then
            -- Round shared edges, not individual dimensions, to keep neighbours aligned.
            local x, y = math.floor(x0 + (b.x - left) * ratio), math.floor(y0 + (b.y - top) * ratio)
            local w = math.max(1, math.floor(x0 + (b.x + b.width - left) * ratio) - x - 2)
            local h = math.max(1, math.floor(y0 + (b.y + b.height - top) * ratio) - y - 2)
            local label = w >= 80 and h >= 26 and monitor.name or tostring(i)
            tiles[#tiles + 1] = { x = x + 1, y = y + 1, node = text.new {
                width = w, height = h, fill = color(i), color = background, radius = math.min(7, w // 2, h // 2),
                text = w >= 22 and h >= 20 and label or nil, overflow = "ellipsis", padding = 0,
            } }
        end
    end
    return layout.positioned { height = height, fill = 0x0b101b, radius = 10, children = tiles }
end

local function details(monitor, index)
    local b = monitor.bounds
    local mode, placement = "Disabled", nil
    if b then
        local hz = monitor.refresh_mhz > 0 and string.format("%.6g Hz", monitor.refresh_mhz / 1000) or "Unknown Hz"
        mode = string.format("%d × %d   %s", monitor.width_px, monitor.height_px, hz)
        placement = string.format("%d × %d at %d, %d    %.4g×", b.width, b.height, b.x, b.y,
            monitor.scale.numerator / monitor.scale.denominator)
    end
    return layout.row { height = 32, gap = 8, fill = index == selected and 0x24374a or nil, radius = 5, children = {
        text.new { width = 128, text = monitor.name, text_align = "left", color = color(index), overflow = "ellipsis" },
        text.new { width = 218, text = mode, text_align = "left" },
        text.new { grow = 1, text = placement, text_align = "left", color = muted, overflow = "ellipsis" },
    } }
end

local function mode_label(mode)
    return string.format("%d × %d    %.3f Hz", mode.width, mode.height, mode.refresh_mhz / 1000)
end

local function same_modes(a, b)
    if a == nil or b == nil then return a == b end
    if #a ~= #b then return false end
    for i, mode in ipairs(a) do
        local other = b[i]
        if mode.width ~= other.width or mode.height ~= other.height or mode.refresh_mhz ~= other.refresh_mhz or mode.preferred ~= other.preferred then return false end
    end
    return true
end

local function mode_view(monitor, height)
    local modes = monitor.modes or {}
    local first, count = rows.fit(#modes, (height - 138) // 34)
    local caption = choice and "Local choice only: " .. mode_label(modes[choice]) or "Enter selects locally; Esc returns to map"
    local children = {
        text.new { height = 28, text = monitor.name .. " — advertised modes", text_align = "left" },
        text.new { height = 24, text = caption, color = muted, text_align = "left" },
    }
    if monitor.modes_truncated then
        children[#children + 1] = text.new { height = 22, color = 0xffc692, text = "Inventory truncated; only reported modes shown" }
    elseif monitor.modes == nil then
        children[#children + 1] = text.new { height = 22, color = muted, text = "Awaiting mode inventory" }
    elseif #modes == 0 then
        children[#children + 1] = text.new { height = 22, color = muted, text = "No advertised alternatives" }
    else
        children[#children + 1] = text.new { height = 22, color = muted, text = string.format("%d–%d of %d", first, first + count - 1, #modes) }
    end
    for i = first, first + count - 1 do
        local mode = modes[i]
        local current = monitor.enabled and mode.width == monitor.width_px and mode.height == monitor.height_px and mode.refresh_mhz == monitor.refresh_mhz
        children[#children + 1] = layout.row { height = 26, gap = 8, fill = i == mode_index and 0x24374a or nil, radius = 5, children = {
            text.new { width = 350, text = mode_label(mode), text_align = "left" },
            text.new { width = 80, text = current and "Current" or nil, color = muted },
            text.new { width = 100, text = mode.preferred and "Preferred" or nil, color = muted },
            text.new { grow = 1, text = i == choice and "Chosen" or nil, color = 0x81e5c4 },
        } }
    end
    return layout.column { padding = 20, gap = 8, fill = background, color = ink, children = children }
end

local function step_selection(step)
    if mode_index and monitors[selected] then
        local count = #(monitors[selected].modes or {})
        local next_index = math.max(1, math.min(count, mode_index + step))
        if next_index == mode_index then return false end
        mode_index = next_index
        rows.reveal(mode_index)
    else
        local next_index = math.max(1, math.min(#monitors, selected + step))
        if next_index == selected then return false end
        selected = next_index
        rows.reveal(selected)
    end
    return true
end

local function navigate(key)
    if key.name == "Up" or key.name == "Down" then
        if not key.pressed then return end
        return step_selection(key.name == "Up" and -1 or 1)
    end
    if key.pressed then return end
    if key.name == "Escape" then
        if mode_index then
            mode_index, choice, wheel = nil, nil, 0
            rows.reset()
            return true
        end
        return keyboard.leave()
    end
    if key.name ~= "Return" or not monitors[selected] then return end
    if mode_index then
        if (monitors[selected].modes or {})[mode_index] then choice = mode_index end
    else
        mode_index, choice, wheel = 1, nil, 0
        rows.reset()
    end
    return true
end

return { layer = layer.new {
    edge = "center", width = 700, height = 420, radius = 14, border = { width = 1, color = 0x394961 },
    on_key = navigate, key_repeat = "navigation",
    on_scroll = function(delta)
        if wheel * delta < 0 then wheel = 0 end
        wheel = wheel + delta
        local step = (wheel < 0 and -1 or 1) * math.floor(math.abs(wheel) / 15)
        if step == 0 then return false end
        wheel = wheel - step * 15
        return step_selection(step)
    end,
    view = function()
        local display = displays.get()
        local width, height = surface.size()
        if not display or display.revision ~= revision then
            revision, selected, mode_index, choice = display and display.revision, 1, nil, nil
            wheel = 0
            rows.reset()
        end
        local next_monitors = display and display.monitors or {}
        if mode_index then
            local old, new = monitors[selected], next_monitors[selected]
            if not old or not new or old.id ~= new.id or old.modes_truncated ~= new.modes_truncated or not same_modes(old.modes, new.modes) then
                mode_index, choice, wheel = nil, nil, 0
                rows.reset()
            end
        end
        monitors = next_monitors
        if not display or width < 640 or height < 220 then
            return text.new { fill = background, color = muted, text = display and "Display map needs more space" or "Waiting for Snowman" }
        end
        if mode_index and monitors[selected] then return mode_view(monitors[selected], height) end
        local first, count = rows.fit(#monitors, math.min(4, (height - 180) // 40))
        local caption = string.format("%d connected", #monitors)
        if count < #monitors then caption = string.format("%d–%d of %d   •   Scroll", first, first + count - 1, #monitors) end
        local children = {
            layout.row { height = 28, children = {
                button.new { width = 130, text = "Browse modes", fill = 0x24374a, radius = 6,
                    action = keyboard.capture("displays") },
                text.new { grow = 1, text = "Up / Down, then Enter", color = muted, overflow = "ellipsis" },
                text.new { width = 196, text = caption, color = muted },
            } },
            diagram(monitors, width - 40, height - 108 - 40 * count),
            layout.row { height = 24, color = muted, gap = 8, children = {
                text.new { width = 128, text = "Connector", text_align = "left" },
                text.new { width = 218, text = "Physical mode", text_align = "left" },
                text.new { grow = 1, text = "Logical size, origin and scale", text_align = "left" },
            } },
        }
        for i = first, first + count - 1 do children[#children + 1] = details(monitors[i], i) end
        return layout.column { padding = 20, gap = 8, fill = background, color = ink, children = children }
    end,
} }
