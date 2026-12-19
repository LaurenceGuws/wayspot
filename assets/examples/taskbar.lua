local outputs = require("wattle.outputs")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local image = require("wattle.image")
local keyboard = require("wattle.keyboard")
local workspaces = require("snowman.workspaces")
local windows = require("snowman.windows")
local focus = require("snowman.focus")
local notifications = require("wayspot.notifications")
local tray = require("wayspot.tray")

local previous_key, next_key = "Left", "Right"

local function taskbar(output)
    -- Each output owns its own keyboard selection. Never derive logical size from mode pixels.
    local selected, visible_workspaces = nil, {}
    local bar_height = output.logical and math.max(32, math.min(56, output.logical.height // 16)) or 44

    return layer.new {
        output = output.name,
        edge = "bottom", width = "fill", height = bar_height, margin = 8, reserve = true,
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

            local focused = keyboard.focused()
            add(text.new {
                width = focused and 168 or 104, radius = 14, corner_style = "continuous",
                fill = focused and 0x31537a or 0x273151, color = 0xd3deff,
                text = focused and "Arrows · Enter · Esc" or "WAYSPOT",
            })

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

            local active_count = notifications.active_count()
            add(text.new {
                width = 78, radius = 8, color = 0xd3deff,
                text = active_count == nil and "Alerts —" or "Alerts " .. active_count,
                fill = active_count == nil and 0x262d3c or active_count > 0 and 0x685b9b or 0x232d3f,
            })

            local items, tray_status = tray.items()
            if tray_status == "unavailable" then
                add(text.new { width = 68, radius = 8, fill = 0x232d3f, text = "Tray —" })
            end
            for i = 1, math.min(16, #(items or {})) do
                local item = items[i]
                local icon_height = math.min(22, content_height)
                local icon = item.icon and image.new { source = item.icon, width = 22, height = icon_height }
                    or text.new { width = 22, height = icon_height, text = "•" }
                local chip = item.can_activate and button.new {
                    width = 38, radius = 9, fill = 0x252d40, hover = 0x40516a,
                    child = icon, action = tray.activate(item.id),
                } or layout.row { width = 38, fill = 0x252d40, children = { icon } }
                if not add(chip) then break end
            end

            local window_list = windows.list()
            for i = 1, math.min(3, #(window_list or {})) do
                local window = window_list[i]
                if not add(button.new {
                    width = 130, radius = 8, text = window.title,
                    fill = window.active and 0xadc7fa or 0x252d40,
                    color = window.active and 0x18233b or 0xd3deff,
                    action = focus.window(window.id),
                }) then break end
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
