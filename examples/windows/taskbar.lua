local apps = require("wayspot.apps")
local box = require("wattle.box")
local button = require("wattle.button")
local focus = require("snowman.focus")
local image = require("wattle.image")
local keyboard = require("wattle.keyboard")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local outputs = require("wattle.outputs")
local surface = require("wattle.surface")
local text = require("wattle.text")
local tray = require("wayspot.tray")
local viewport = require("wattle.viewport")
local windows = require("snowman.windows")
local tray_menu = require("tray_menu")
local look = require("look")

local function start_mark()
    local function pair()
        return layout.row { height = 7, gap = 2, children = {
            box.new { width = 7, fill = look.blue }, box.new { width = 7, fill = look.blue },
        } }
    end
    return layout.column { width = 16, height = 16, gap = 2, children = { pair(), pair() } }
end

local function task_groups(rows)
    local groups, by_desktop_id = {}, {}
    for _, window in ipairs(rows) do
        local group = window.desktop_id and by_desktop_id[window.desktop_id]
        if not group then
            group = { window = window, first_id = window.id, count = 0 }
            groups[#groups + 1] = group
            if window.desktop_id then by_desktop_id[window.desktop_id] = group end
        end
        group.count = group.count + 1
        group.first_id = math.min(group.first_id, window.id)
        if window.active or (not group.window.active and window.id < group.window.id) then group.window = window end
    end
    -- Compositor stacking can change on focus; that must not reshuffle the strip.
    table.sort(groups, function(a, b) return a.first_id < b.first_id end)
    return groups
end

local function bar(output)
    local tasks = viewport.new()
    local selected, visible, task_navigation = 1, {}, false
    local gap, size = 4, 40
    return layer.new {
        output = output.name, edge = "bottom", height = 46, width = "fill", reserve = true,
        popup = tray_menu(), key_repeat = "navigation",
        on_scroll = function(delta)
            return task_navigation and tasks.scroll(delta) ~= 0
        end,
        on_key = function(key)
            if not task_navigation or key.control or key.alt or key.logo then return end
            local backwards = key.name == "Left" or key.name == "Up"
            local forwards = key.name == "Right" or key.name == "Down"
            if key.pressed and (backwards or forwards) then
                selected = selected + (backwards and -1 or 1)
                tasks.reveal(selected)
                return true
            elseif not key.pressed then
                if key.name == "Escape" then return keyboard.leave() end
                if key.name == "Return" and visible[selected] then return focus.window(visible[selected].id) end
            end
        end,
        view = function()
            local width, height = surface.size()
            if width < size + 4 or height < 43 then return box.new { fill = look.bar } end
            local rail = math.min(112, width // 5, (width - size - 2) // 2)
            local capacity = math.max(0, math.min(12, (width - 2 * rail) // (size + gap) - 1))
            local groups = task_groups(windows.list() or {})
            local overflow = #groups > capacity
            task_navigation = keyboard.mode() == "tasks"
            if not task_navigation then tasks.reset() end
            local first, count = tasks.fit(#groups, math.max(0, capacity - (overflow and 1 or 0)))
            selected = math.max(first, math.min(selected, first + count - 1))
            visible = {}
            local center = { button.new {
                width = size, height = size, radius = 7,
                name = "Start", hover = look.hover, fill = surface.visible("apps") and look.selected or nil,
                child = start_mark(), action = surface.toggle("apps", { gap = 6 }),
            } }
            for i = first, first + count - 1 do
                local group, window = groups[i], groups[i].window
                visible[i] = window
                local icon = apps.icon(window)
                local child = icon and image.new { source = icon, width = 22, height = 22 }
                    or text.new { width = 22, height = 22, text = "□", color = look.muted }
                local tile = button.new {
                    width = size, height = size, radius = 6, child = child, hover = look.hover,
                    fill = task_navigation and i == selected and look.selected or window.active and look.hover or nil,
                    action = focus.window(window.id),
                }
                center[#center + 1] = layout.overlay { width = size, height = size, base = tile, x = 12, y = size - 4,
                    decoration = box.new { width = 16, height = 2, radius = 1,
                        fill = window.active and look.blue or group.count > 1 and look.muted or 0x586178 },
                }
            end
            if overflow and capacity > 0 then
                center[#center + 1] = button.new { width = size, height = size, radius = 6, name = "More running apps",
                    text = "…", color = look.ink, hover = look.hover, action = keyboard.capture("tasks"),
                }
            end
            local status = {}
            for i, item in ipairs(tray.items() or {}) do
                if i * 28 >= rail then break end
                local menu = item.can_menu and tray.open_menu(item.id)
                local action = item.can_activate and tray.activate(item.id) or menu
                local child = item.icon and image.new { source = item.icon, width = 16, height = 16 }
                    or text.new { width = 16, height = 16, text = "•", color = look.muted }
                if action then
                    status[#status + 1] = button.new { width = 28, height = size, radius = 5,
                        hover = look.hover, child = child, secondary = menu or nil, action = action,
                    }
                else
                    status[#status + 1] = layout.column { width = 28, padding = { top = 12, left = 6 }, children = { child } }
                end
            end
            table.insert(status, 1, box.new { grow = 1 })
            return layout.column { fill = look.bar, children = {
                box.new { height = 1, fill = look.rim },
                box.new { height = 2 },
                layout.row { height = size, children = {
                    rail > 0 and box.new { width = rail } or box.new { width = 1 },
                    box.new { grow = 1 },
                    layout.row { width = #center * (size + gap) - gap, gap = gap, children = center },
                    box.new { grow = 1 },
                    rail > 0 and layout.row { width = rail, children = status } or box.new { width = 1 },
                } },
            } }
        end,
    }
end

return function()
    local bars = {}
    for _, output in ipairs(outputs.list()) do bars[#bars + 1] = bar(output) end
    return bars
end
