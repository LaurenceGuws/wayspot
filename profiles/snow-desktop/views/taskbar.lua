local outputs = require("wattle.outputs")
local layer = require("wattle.layer")
local box = require("wattle.box")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local keyboard = require("wattle.keyboard")
local surface = require("wattle.surface")
local workspaces = require("snowman.workspaces")
local windows = require("snowman.windows")
local focus = require("snowman.focus")
local notifications = require("wayspot.notifications")
local tray = require("wayspot.tray")
local recording = require("wayspot.recording")
local screencast = require("wayspot.screencast")
local recording_control = require("views.recording_control")
local popup = require("wattle.popup")
local image = require("wattle.image")
local icon = require("wattle.icon")
local tray_menu = require("views.tray_menu")
local workspace_plan = require("views.workspace_plan")
local application_label = require("views.app_label")
local theme = require("theme")
local palette, space, style = theme.palette, theme.space, theme.styles

local previous_key, next_key = "Left", "Right"

-- The compact control always works; a rich label only changes its artwork.
local function rich_button(spec, child)
    local compact = button.new(spec)
    if not child then return compact end
    spec.text, spec.child = nil, child
    return layout.detail { compact = compact, preferred = button.new(spec) }
end

local function taskbar(output)
    -- Each output owns its own keyboard selection. Never derive logical size from mode pixels.
    local selected, visible_workspaces = nil, {}
    local output_height = output.logical and output.logical.height
    local bar_height = output_height and math.max(32, math.min(56, output_height // 16)) or 44
    local bar_gap = space.bar_gap(output_height)

    return layer.new(theme.floating_options {
        output = output.name,
        edge = "bottom", width = "fill", height = bar_height, reserve = true,
        margin = bar_gap, reserve_gap = bar_gap,
        radius = style.shell_pill.radius, corner_style = style.rounded.corner_style,
        key_repeat = "navigation",
        popup = tray_menu(bar_gap),
        on_key = function(key)
            if key.control or key.alt or key.logo then return end
            if not key.pressed then
                if key.name == "Escape" then return keyboard.leave() end
                if key.name == "Return" and selected then return focus.workspace(selected) end
                return
            end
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
            local width, height = surface.size()
            local gap, padding = 6, space.compact_inset
            if width <= 2 * padding or height < 2 then return box.new { fill = palette.shell_surface } end
            local children, used = {}, 0
            local inset = math.min(8, math.max(0, (height - 23) // 2))
            local content_height = math.max(1, height - 1 - 2 * inset)
            local right = {}
            local items = tray.items()
            local icon_width, button_width, workspace_width = 38, 36, 58
            local inner_width = width - 2 * padding
            local alerts_width = 48
            local rec = recording.status()
            local recording_active = rec and rec.phase == "recording"
            local sharing = screencast.active()
            local sharing_width = sharing and (inner_width >= 116 and 116 or math.min(52, inner_width)) or 0
            local sharing_space = sharing_width > 0 and sharing_width + gap or 0
            local right_room = inner_width - sharing_space
            local show_timer = recording_active and right_room >= 90
            local capture_width = rec and right_room >= button_width + gap and (show_timer and 78 or button_width) or 0
            local capture_space = capture_width > 0 and capture_width + gap or 0
            local show_clipboard = right_room - capture_space >= 2 * button_width + gap
            local show_alerts = right_room - capture_space >= 2 * button_width + alerts_width + 2 * gap
            local right_width = capture_width + (capture_width > 0 and (show_alerts or show_clipboard) and gap or 0)
                + (show_clipboard and button_width or 0) + (show_alerts and alerts_width + gap or 0)
            if sharing_width > 0 then
                right_width = right_width + sharing_width + (right_width > 0 and gap or 0)
            end
            local limit = show_clipboard and math.max(0, (inner_width - button_width - gap - right_width) // (icon_width + gap)) or 0
            for i = 1, math.min(limit, #(items or {})) do
                local item = items[i]
                local icon_height = math.min(22, content_height)
                local icon = item.icon and image.new { source = item.icon, width = 22, height = icon_height }
                    or text.new { width = 22, height = icon_height, text = "•" }
                local menu_action = item.can_menu and tray.open_menu(item.id) or nil
                local action = item.can_activate and tray.activate(item.id) or menu_action
                if action then
                    right[#right + 1] = rich_button({
                        width = icon_width, style = style.rounded, radius = 9, fill = palette.shell_tile, hover = palette.shell_hover,
                        text = "•", action = action, secondary = menu_action,
                    }, icon)
                else
                    right[#right + 1] = layout.detail {
                        compact = text.new { width = icon_width, fill = palette.shell_tile, text = "•" },
                        preferred = layout.row { width = icon_width, fill = palette.shell_tile, children = { icon } },
                    }
                end
            end
            right_width = right_width + #right * (icon_width + gap)
            local left_width = math.max(0, inner_width - (right_width > 0 and right_width + gap or 0))
            local function add(node)
                local leading = #children > 0 and gap or 0
                if used + leading + node.width > left_width then return false end
                children[#children + 1] = node
                used = used + leading + node.width
                return true
            end

            local focused = keyboard.focused() and not popup.visible()
            local function launcher(surface_name, icon_name, align)
                local side = math.min(18, content_height)
                local open = surface.visible(surface_name)
                return button.new {
                    width = button_width, style = style.shell_chip, color = palette.shell_text,
                    name = surface_name == "clipboard" and "Clipboard" or nil,
                    fill = open and palette.shell_active or palette.shell_action,
                    hover = open and palette.shell_active_hover
                        or (surface_name == "apps" and palette.launcher_hover or palette.shell_hover),
                    child = icon.new { name = icon_name, width = side, height = side },
                    action = surface.toggle(surface_name, { gap = bar_gap, align = align }),
                }
            end
            add(launcher("apps", "lucide_layout_grid", "start"))
            if show_clipboard then right[#right + 1] = launcher("clipboard", "lucide_clipboard", "end") end
            if show_alerts then
                local count, status = notifications.active_count()
                local side = math.min(18, content_height)
                local top = (content_height - side) // 2
                local rows = {}
                if top > 0 then rows[1] = box.new { height = top } end
                rows[#rows + 1] = layout.row {
                    height = side, gap = 2,
                    children = {
                        box.new { width = 5 },
                        icon.new { name = "lucide_bell", width = side, height = side },
                        text.new { width = 20, padding = 0, text = status == "unavailable" and "—" or tostring(count) },
                    },
                }
                right[#right + 1] = layout.column {
                    width = alerts_width, style = style.shell_chip,
                    fill = 0x232d3f, color = palette.shell_text, children = rows,
                }
            end

            if capture_width > 0 then
                right[#right + 1] = recording_control(rec, capture_width, content_height, show_timer, bar_gap)
            end

            if sharing then
                right[#right + 1] = button.new {
                    width = sharing_width, style = style.shell_chip,
                    text = sharing_width >= 116 and "Sharing · Stop" or "Stop",
                    color = palette.warning_text, fill = palette.warning, hover = palette.warning_hover,
                    action = screencast.stop(),
                }
            end

            -- Preserve room for the active workspace on narrow outputs.
            if left_width - used >= 84 + workspace_width + 2 * gap then
                add(button.new {
                    width = 84, style = style.shell_chip, text = "Settings",
                    fill = surface.visible("settings") and palette.shell_active or palette.shell_action,
                    hover = palette.shell_hover, color = palette.shell_text,
                    action = surface.toggle("settings"),
                })
            end
            local workspace_list, workspace_status = workspaces.list()
            local workspace_room = left_width - used + (#children == 0 and gap or 0)
            visible_workspaces = {}
            local selected_present, initial
            if not focused then selected = nil end
            local shown, has_empty = {}, false
            for _, workspace in ipairs(workspace_list or {}) do
                if workspace.active or workspace.occupied or focused then
                    shown[#shown + 1] = workspace
                else
                    has_empty = true
                end
            end
            -- Reserve the reveal button only if it will not crowd out the
            -- current workspace. It uses the bar's existing keyboard mode.
            local reveal_cost = button_width + gap
            local show_empty_button = has_empty
                and workspace_room >= workspace_width + gap + reveal_cost
            if show_empty_button then
                workspace_room = workspace_room - reveal_cost
            end
            local slots = math.max(0, workspace_room // (workspace_width + gap))
            if #shown > slots then
                -- Keep the local active workspace, keyboard target and busy
                -- workspaces before spending the remaining slots on empty ones.
                local function rank(workspace)
                    if workspace.active then return 0 end
                    if workspace.id == selected then return 1 end
                    return workspace.occupied and 2 or 3
                end
                table.sort(shown, function(a, b)
                    local left, right = rank(a), rank(b)
                    if left == right then return a.id < b.id end
                    return left < right
                end)
                for i = #shown, slots + 1, -1 do shown[i] = nil end
            end
            table.sort(shown, function(a, b) return a.id < b.id end)
            for i, workspace in ipairs(shown) do
                visible_workspaces[i] = workspace.id
                if not initial or workspace.active then initial = workspace.id end
                if workspace.id == selected then selected_present = true end
            end
            if focused and not selected_present then selected = initial end
            for _, workspace in ipairs(shown) do
                local workspace_id = workspace.id
                local colors = workspace_id == selected and palette.workspace.selected
                    or workspace.active and palette.workspace.active
                    or workspace.occupied and palette.workspace.occupied or palette.workspace.empty
                local number = tostring(workspace_id)
                local count = workspace.window_count or 0
                local preview
                if workspace.plan then
                    local tile = colors.tile or (workspace.plan.retained and colors.retained or colors.live)
                    preview = workspace_plan(workspace.plan, workspace_width, content_height, number, tile)
                end
                add(rich_button({
                    width = workspace_width, style = style.shell_chip,
                    text = count > 1 and number .. " · " .. count or number,
                    fill = colors.fill, hover = colors.hover, color = colors.text or palette.shell_text,
                    action = focus.workspace(workspace_id),
                }, preview))
            end
            if show_empty_button then
                add(button.new {
                    width = button_width, style = style.shell_chip, text = "…",
                    color = palette.shell_text, fill = palette.shell_action, hover = palette.shell_hover,
                    action = keyboard.capture("workspaces"),
                })
            end
            if workspace_status == "unavailable" then
                add(text.new { width = 164, style = style.rounded, radius = 8, text = "Snowman unavailable", fill = 0x333d57 })
            end

            local window_list = windows.list()
            for i = 1, math.min(3, #(window_list or {})) do
                local window = window_list[i]
                local chip_width = 130
                if not add(rich_button({
                    width = chip_width, style = style.shell_chip,
                    fill = window.active and palette.shell_window_active or palette.shell_tile,
                    hover = window.active and palette.shell_window_active_hover or palette.shell_hover,
                    text = window.title, overflow = "ellipsis", color = window.active and 0x18233b or palette.shell_text,
                    action = focus.window(window.id),
                }, application_label(window, window.title, chip_width, content_height,
                    window.active and 0x18233b or palette.shell_text))) then break end
            end
            local groups = {}
            if left_width > 0 then groups[1] = layout.row { width = left_width, gap = gap, children = children } end
            if #right > 0 then
                groups[#groups + 1] = layout.row { width = right_width, gap = gap, children = right }
            end
            local content = {}
            if inset > 0 then content[1] = box.new { height = inset } end
            content[#content + 1] = layout.row { height = content_height, gap = gap, children = groups }
            return layout.column {
                fill = palette.shell_surface,
                children = {
                    box.new { height = 1 },
                    layout.row {
                        height = height - 1,
                        children = {
                            box.new { width = padding },
                            layout.column { width = width - 2 * padding, children = content },
                        },
                    },
                },
            }
        end,
    })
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
