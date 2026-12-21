-- Built-in capabilities and the profile module loader are the authored shell boundary.
local declarations, declaration_count
local in_window_view = false
local screenshot_source
local max_declarations = 32

local function copy(from)
    local to = {}
    for k, v in pairs(from) do to[k] = v end
    return to
end

local function declare(role, options)
    assert(declarations ~= nil, "declare surfaces in the profile or its output factory")
    assert(declaration_count < max_declarations, "too many surface declarations")
    assert(type(options) == "table", "expected surface options")
    local spec = copy(options)
    if type(spec.border) == "table" then spec.border = copy(spec.border) end
    -- The closure is identity only; calling it cannot read or modify the spec.
    local function handle() error(spec and "surface declarations are not callable") end
    declarations[handle] = { role = role, options = spec }
    declaration_count = declaration_count + 1
    return handle
end

-- Styles are just reusable values. Geometry and actions are authored on the box.
local style_fields = { "padding", "text_align", "font", "color", "fill", "fill_opacity", "hover", "expanded_fill", "selection_fill", "radius", "corner_style", "overflow" }
local allowed_style = {}
for _, field in ipairs(style_fields) do allowed_style[field] = true end

local function box(spec)
    local style = spec.style
    if style ~= nil then
        assert(type(style) == "table", "expected a style table")
        for key in pairs(style) do assert(allowed_style[key], "unknown style field") end
    end
    local node = { width = spec.width, height = spec.height, grow = spec.grow, text = spec.text, action = spec.action }
    for _, field in ipairs(style_fields) do
        local value = spec[field]
        if value == nil and style then value = style[field] end
        node[field] = value
    end
    return node
end

local function stack(spec, vertical)
    local node = box(spec)
    node.children, node.vertical, node.gap = spec.children, vertical, spec.gap or 0
    return node
end

local geometry
local function row_geometry(height, row_height, gap, index)
    return geometry(0, height, row_height, gap, index)
end

local function row_range(total, slots, first)
    local start, count, last_start = geometry(1, total, slots, first, 0)
    assert(start, "invalid row range")
    return start, count, last_start
end
-- A viewport owns row geometry and wheel accumulation, never selection or drawing.
local function viewport()
    local first, slots, total, remainder = 1, 0, 0, 0
    local function range()
        return row_range(total, slots, first)
    end
    return {
        reset = function()
            first, slots, total, remainder = 1, 0, 0, 0
        end,
        fit = function(row_count, capacity)
            total, slots = row_count, capacity
            local start, count, last = range()
            first = start
            return first, count, last
        end,
        range = range,
        reveal = function(row, align)
            assert(align == nil or align == "end", "expected reveal alignment")
            if slots > 0 and total > 0 then
                row = math.max(1, math.min(total, row))
                local end_start = row - slots + 1
                local requested = align == "end" and end_start or math.max(end_start, math.min(first, row))
                first = row_range(total, slots, requested)
            end
            return range()
        end,
        scroll = function(delta)
            if slots == 0 or total <= slots or delta == 0 then return 0 end
            -- The reactor forwards vertical axis distance; retain fractions
            -- across events and use one conventional wheel detent per row.
            local units_per_row = 15
            if remainder * delta < 0 then remainder = 0 end
            local distance = remainder + delta
            local steps = (distance < 0 and -1 or 1) * math.floor(math.abs(distance) / units_per_row)
            local next_first = row_range(total, slots, first + steps)
            remainder = next_first == first + steps and distance - steps * units_per_row or 0
            local moved = next_first - first
            first = next_first
            return moved
        end,
    }
end

local function page(rows, status, first, total, preferred)
    return { rows = rows, status = status, first = first or 1, total = total or 0, preferred = preferred }
end

local input, extent, output_list, needs_snowman, needs_notifications, needs_tray, focus_allowed, tray_allowed

local function list(name)
    needs_snowman = true
    if not input then return nil, "unavailable" end
    return input[name]
end

local leave_keyboard, clear_field = {}, {}
local notification_allowed, apps_allowed, keyboard_allowed, app_image_allowed, popup_allowed
local clipboard_allowed, surface_allowed, clipboard_image_allowed
local function clipboard_action(kind, entry)
    assert(type(entry) == "table" and type(entry.handle) == "number", "expected a clipboard entry")
    clipboard_allowed = true
    return { kind = kind, id = entry.handle }
end

-- One authored view holds only its current actions and two snapshots for
-- visual selection continuity. A row token never exposes its routing fields.
local tray_context

local function tray_action(token)
    return tray_context and tray_context.actions and tray_context.actions[token]
end

local function tray_model(view)
    if not view or not tray_context then return nil end
    if view == tray_context.view then return tray_context.raw end
    if view == tray_context.previous_view then return tray_context.previous_raw end
end

local function menu_action(kind, raw, row)
    local token = {}
    tray_context.actions[token] = { kind = kind, id = raw.item, generation = raw.generation, row = row }
    return token
end

local function menu_view(raw)
    if tray_context.view then return tray_context.view end
    local view = { title = raw.title, rows = {} }
    tray_context.view, tray_context.raw, tray_context.actions = view, raw, {}
    if raw.depth > 0 then view.back = menu_action("tray_back", raw) end
    for i, row in ipairs(raw.rows) do
        local presented = {
            label = row.label, checked = row.checked, submenu = row.submenu,
            enabled = row.enabled, separator = row.separator,
        }
        if row.enabled and not row.separator then
            presented.action = menu_action(row.submenu and "tray_navigate" or "tray_invoke", raw, row.id)
        end
        view.rows[i] = presented
    end
    return view
end

-- A view can display the request, but editing its table cannot change its ticket.
local portal_context
local function portal_action(request, kind, window_id)
    local context = portal_context
    assert(context and context.request == request and context.ticket, "expected a live portal request")
    assert(context.count < 32, "too many portal actions in one frame")
    context.count = context.count + 1
    local token = {}
    context.actions[token] = { kind = kind, id = window_id or context.ticket, generation = context.ticket }
    return token
end

local function private_portal_action(token)
    return portal_context and portal_context.actions and portal_context.actions[token]
end

local modules = {
    ["wayspot.recording"] = {
        status = function()
            assert(extent, "recording.status() requires a view")
            return extent.recording and copy(extent.recording) or nil
        end,
        start = function()
            local state = extent and extent.recording
            if not state or (state.phase ~= "idle" and state.phase ~= "saved" and state.phase ~= "failed") then return nil end
            return { kind = "recording_start", id = state.generation }
        end,
        cancel = function()
            local state = extent and extent.recording
            if not state or state.phase ~= "choosing" then return nil end
            return { kind = "recording_cancel", id = state.generation }
        end,
        stop = function()
            local state = extent and extent.recording
            if not state or state.phase ~= "recording" then return nil end
            return { kind = "recording_stop", id = state.generation }
        end,
    },
    ["wayspot.screencast"] = {
        active = function()
            assert(extent, "screencast.active() requires a view")
            return extent.screencast ~= nil
        end,
        stop = function()
            local ticket = extent and extent.screencast
            return ticket and { kind = "screencast_stop", id = ticket }
        end,
    },
    ["wayspot.portal"] = {
        pending = function()
            assert(extent and extent.transient, "portal.pending() requires a consent surface")
            local view = extent.portal_request
            if not view or view.phase ~= "choosing" then return nil end
            local context = portal_context
            assert(context, "portal consent context missing")
            if not context.request then
                context.request = { app_id = view.app_id, app_label = view.app_label, target = view.target, purpose = view.purpose, generation = view.ticket, area_enabled = view.area_enabled }
                context.ticket = view.ticket
            end
            return context.request
        end,
        approve = function(request, window_id)
            assert(type(window_id) == "number" and window_id > 0 and math.type(window_id) == "integer",
                   "expected a selected window ID")
            return portal_action(request, "portal_approve", window_id)
        end,
        screens = function()
            assert(extent and extent.transient and extent.portal_request, "portal.screens() requires a consent request")
            needs_snowman = true
            return extent.portal_screens
        end,
        screen = function(request, output_id)
            assert(type(output_id) == "number" and output_id > 0 and math.type(output_id) == "integer",
                   "expected a selected screen ID")
            return portal_action(request, "portal_screen", output_id)
        end,
        region = function(request, output_id)
            assert(type(output_id) == "number" and output_id > 0 and math.type(output_id) == "integer",
                   "expected a selected screen ID")
            return portal_action(request, "portal_region", output_id)
        end,
        selection = function()
            return extent and extent.portal_region
        end,
        capture_region = function(request)
            return portal_action(request, "portal_region_capture")
        end,
        cancel = function(request) return portal_action(request, "portal_cancel") end,
    },
    ["wattle.field"] = {
        new = function(spec)
            assert(extent and extent.transient, "field.new() requires an open transient surface")
            local node = box(spec)
            node.action, node.text, node.search_field = nil, spec.placeholder, true
            return node
        end,
        text = function()
            assert(extent and extent.transient, "field.text() requires an open transient surface")
            return extent.field_text
        end,
        clear = function() return clear_field end,
    },
    ["wayspot.clipboard"] = {
        list = function(query, first, slots)
            assert(extent and extent.transient, "clipboard.list() requires an open transient surface")
            if query == nil then query = "" end
            assert(type(query) == "string" and #query <= 128 and not string.find(query, "%c"), "invalid clipboard query")
            assert(extent.clipboard_query == nil or extent.clipboard_query == query, "one clipboard query per view")
            extent.needs_clipboard, extent.clipboard_query = true, query
            if extent.clipboard_listed_query ~= query then
                extent.clipboard_offset = 0
                return page(nil, "pending")
            end
            local rows = extent.clipboard_entries
            if not rows then return page(nil, "pending") end
            local origin, total = extent.clipboard_first, extent.clipboard_total
            local start, count = row_range(total, slots or 8, first or 1)
            local cursor = extent.clipboard_cursor
            local preferred
            if cursor.session ~= extent.clipboard_session
                or extent.clipboard_reset and cursor.generation ~= extent.clipboard_page then
                preferred = origin + extent.clipboard_preferred - 1
            end
            cursor.session, cursor.generation = extent.clipboard_session, extent.clipboard_page
            if count ~= 0 and (start < origin or start + count > origin + #rows) then
                extent.clipboard_offset = math.max(0, start - 5)
                return page(nil, "pending", origin, total, preferred)
            end
            extent.clipboard_offset = extent.clipboard_listed_offset
            local status = extent.clipboard_status == "loading" and "pending" or extent.clipboard_status
            return page(rows, status, origin, total, preferred)
        end,
        preview = function(entry)
            assert(extent and extent.transient, "clipboard.preview() requires an open transient surface")
            assert(type(entry) == "table" and type(entry.handle) == "number", "expected a clipboard entry")
            assert(not extent.requested_preview or extent.requested_preview == entry.handle, "one clipboard preview per view")
            extent.needs_clipboard, extent.requested_preview = true, entry.handle
            if extent.clipboard_preview_handle ~= entry.handle then return nil, "pending" end
            if entry.image then
                local source = extent.clipboard_preview_image
                if not source then return nil, "unavailable" end
                clipboard_image_allowed = entry.handle
                return source, "image"
            end
            if extent.clipboard_preview_text == nil then return nil, "unavailable" end
            return extent.clipboard_preview_text, extent.clipboard_preview_truncated and "truncated" or "ready", extent.clipboard_preview_lines
        end,
        draft = function()
            assert(extent and extent.transient, "clipboard.draft() requires an open transient surface")
            return extent.clipboard_draft, extent.clipboard_draft_notice
        end,
        edit = function(entry) return clipboard_action("clipboard_edit", entry) end,
        save_as_new = function() return clipboard_action("clipboard_save", { handle = 0 }) end,
        cancel_edit = function() return clipboard_action("clipboard_cancel", { handle = 0 }) end,
        place_caret = function(line) return clipboard_action("clipboard_caret", { handle = line.number }) end,
        restore = function(entry) return clipboard_action("clipboard_restore", entry) end,
        pin = function(entry) return clipboard_action("clipboard_pin", entry) end,
        unpin = function(entry) return clipboard_action("clipboard_unpin", entry) end,
        remove = function(entry) return clipboard_action("clipboard_remove", entry) end,
    },
    ["wayspot.tray"] = {
        items = function()
            assert(extent, "tray.items() is only available while rendering a layer")
            needs_tray = true
            if extent.tray_items == nil then return nil, "unavailable" end
            return extent.tray_items
        end,
        activate = function(id)
            tray_allowed = true
            return { kind = "tray_activate", id = id }
        end,
        menu = function()
            assert(extent, "tray.menu() is only available while rendering a layer")
            needs_tray = true
            if extent.tray_items == nil then return nil, "unavailable" end
            return extent.tray_menu and menu_view(extent.tray_menu)
        end,
        open_menu = function(id)
            tray_allowed = true
            return { kind = "tray_menu", id = id }
        end,
        same_menu = function(a, b)
            local left, right = tray_model(a), tray_model(b)
            return left ~= nil and right ~= nil and left.item == right.item
                and left.generation == right.generation and left.parent == right.parent
        end,
        corresponding_row = function(previous, current, index)
            local before, after = tray_model(previous), tray_model(current)
            if not before or not after or before.item ~= after.item then return nil end
            local id
            if before.parent == after.parent then
                local row = before.rows[index]
                id = row and row.id
            elseif before.depth == after.depth + 1 then
                id = before.parent
            end
            if not id then return nil end
            for i, row in ipairs(after.rows) do
                if row.id == id and row.enabled and not row.separator then return i end
            end
        end,
    },
    ["wattle.icon"] = {
        new = function(spec)
            local node = box(spec)
            node.action = nil
            assert(type(spec.name) == "string", "icon requires a name")
            node.control_icon = spec.name
            return node
        end,
    },
    ["wattle.image"] = {
        new = function(spec)
            local node = box(spec)
            node.action = nil
            local source = assert(spec.source, "image requires a supplied source")
            if type(source) == "table" then
                if source == screenshot_source then
                    node.screenshot_image = source
                elseif source.clipboard then
                    node.clipboard_image = source.clipboard
                else
                    node.app_image = assert(source.app, "unknown image source")
                end
            else
                node.image = source
            end
            return node
        end,
    },
    ["wayspot.screenshot"] = {
        image = function()
            if not extent or not extent.screenshot_size then return nil end
            return screenshot_source, extent.screenshot_size.width, extent.screenshot_size.height
        end,
    },
    ["wayspot.apps"] = {
        list = function()
            assert(extent, "apps.list() is only available while rendering a layer")
            extent.needs_apps = true
            if extent.apps == nil then return nil, "unavailable" end
            return extent.apps
        end,
        search = function(query, first, slots)
            assert(extent, "apps.search() is only available while rendering a layer")
            assert(type(query) == "string" and #query <= 256, "invalid application query")
            assert(extent.requested_query == nil or extent.requested_query == query, "one application query per view")
            extent.needs_apps, extent.requested_query = true, query
            if extent.apps == nil then return page(nil, "unavailable") end
            if extent.apps_query ~= query then
                extent.requested_app_offset = 0
                return page(nil, "pending")
            end
            local rows = extent.apps_matches or extent.apps
            local start, count = row_range(extent.apps_total, slots or 16, first or 1)
            if count ~= 0 and (start < extent.apps_first or start + count > extent.apps_first + #rows) then
                extent.requested_app_offset = math.max(0, start - 5)
                return page(nil, "pending", extent.apps_first, extent.apps_total)
            end
            return page(rows, "ready", extent.apps_first, extent.apps_total)
        end,
        icon = function(row)
            assert(extent, "apps.icon() is only available while rendering a layer")
            extent.needs_apps = true
            local desktop_id = row.desktop_id or (type(row.id) == "string" and row.id)
            if not desktop_id then return nil end
            if not extent.icon_set[desktop_id] and #extent.icon_requests < 24 then
                extent.icon_set[desktop_id] = true
                extent.icon_requests[#extent.icon_requests + 1] = desktop_id
            end
            if not row.icon then return nil end
            app_image_allowed = true
            return { app = row.icon }
        end,
        launch = function(desktop_id)
            apps_allowed = true
            return { kind = "app_launch", desktop_id = desktop_id }
        end,
    },
    ["wayspot.notifications"] = {
        active = function()
            assert(extent, "notifications.active() is only available while rendering a layer")
            extent.needs_active = true
            if extent.notification_count == nil then return nil, "unavailable" end
            return extent.active_notification
        end,
        icon = function()
            assert(extent, "notifications.icon() is only available while rendering a layer")
            extent.needs_notification_icon = true
            local notice = extent.active_notification
            if not notice or not notice.icon then return nil end
            app_image_allowed = true
            return { app = notice.icon }
        end,
        dismiss = function(generation)
            notification_allowed = true
            return { kind = "notification_dismiss", id = generation }
        end,
        active_count = function()
            assert(extent, "notifications.active_count() is only available while rendering a layer")
            needs_notifications = true
            if extent.notification_count == nil then return nil, "unavailable" end
            return extent.notification_count
        end,
    },
    ["wattle.surface"] = {
        size = function()
            assert(extent, "surface.size() is only available while rendering a view")
            return extent.width, extent.height
        end,
        visible = function(name)
            return extent ~= nil and (extent.active_surface == name or
                (extent.visible_windows ~= nil and extent.visible_windows[name] == true))
        end,
        toggle = function(name, placement)
            if placement ~= nil then
                assert(type(placement) == "table", "expected launcher placement options")
                for key in pairs(placement) do assert(key == "gap" or key == "align", "unknown launcher placement option") end
                assert(placement.gap ~= nil, "launcher placement requires a gap")
            end
            surface_allowed = true
            return { kind = "surface_toggle", surface_name = assert(name, "expected surface name"),
                     launcher_gap = placement and placement.gap, launcher_align = placement and placement.align }
        end,
    },
    ["wattle.window"] = {
        new = function(spec) return declare("window", spec) end,
        close = function() return { kind = "window_close" } end,
        move = function() return { kind = "window_move" } end,
        resize = function(edge) return { kind = "window_resize", resize_edge = edge } end,
    },
    ["wattle.popup"] = {
        new = function(spec) return declare("popup", spec) end,
        visible = function() return extent ~= nil and extent.popup_visible end,
        toggle = function()
            popup_allowed = true
            return { kind = "popup_toggle" }
        end,
    },
    ["wattle.keyboard"] = {
        focused = function() return extent ~= nil and extent.keyboard_focused end,
        mode = function() return extent and extent.keyboard_mode end,
        capture = function(mode)
            keyboard_allowed = true
            return { kind = "keyboard_capture", mode = mode }
        end,
        leave = function() return leave_keyboard end,
    },
    ["wattle.outputs"] = {
        list = function()
            return assert(output_list, "outputs.list() is only available while building layers")
        end,
    },
    ["wattle.layer"] = {
        new = function(spec) return declare("layer", spec) end,
        size = function()
            assert(extent, "layer.size() is only available while rendering a layer")
            return extent.width, extent.height
        end,
    },
    ["wattle.viewport"] = { new = viewport },
    ["wattle.box"] = {
        new = function(spec)
            local node = box(spec)
            node.action, node.text = nil, nil
            return node
        end,
    },
    ["wattle.layout"] = {
        row = function(spec) return stack(spec, false) end,
        column = function(spec) return stack(spec, true) end,
        overlay = function(spec)
            local node = box(spec)
            node.positioned = { base = assert(spec.base), children = { { node = assert(spec.decoration), x = spec.x, y = spec.y } } }
            return node
        end,
        positioned = function(spec)
            local node = box(spec)
            node.positioned = { base = spec.base, children = assert(spec.children) }
            return node
        end,
        detail = function(spec)
            local compact, preferred = assert(spec.compact), assert(spec.preferred)
            assert(compact.width == preferred.width and compact.height == preferred.height and compact.grow == preferred.grow,
                   "detail must keep the compact node's size")
            return { width = compact.width, height = compact.height, grow = compact.grow, detail = spec }
        end,
        row_range = row_range,
        row_capacity = function(height, stride, gap) return (assert(row_geometry(height, stride, gap or 0, 0), "invalid row geometry")) end,
        rows = function(spec)
            local node = box(spec)
            local gap = spec.gap or 0
            local count = assert(row_geometry(spec.height, spec.row_height, gap, 0), "invalid row geometry")
            assert(spec.padding == nil and (not spec.style or spec.style.padding == nil), "rows take no padding; wrap the list")
            node.rows = { children = spec.children(count), height = spec.row_height, gap = gap }
            assert(type(node.rows.children) == "table" and #node.rows.children <= count, "too many rows")
            return node
        end,
    },
    ["wattle.text"] = {
        new = function(spec)
            local node = box(spec)
            node.action = nil
            return node
        end,
    },
    ["wattle.button"] = {
        new = function(spec)
            assert(spec.action, "button requires an action")
            local node = box(spec)
            node.child, node.secondary, node.semantic_name = spec.child, spec.secondary, spec.name
            return node
        end,
    },
    ["snowman.workspaces"] = {
        list = function() return list("workspaces") end,
    },
    ["snowman.windows"] = {
        list = function() return list("windows") end,
    },
    ["snowman.focus"] = {
        workspace = function(id) focus_allowed = true; return { kind = "workspace", id = id } end,
        window = function(id) focus_allowed = true; return { kind = "window", id = id } end,
    },
}
local import_local
local function import(name)
    assert(type(name) == "string", "require expects a module name")
    if name ~= "wayspot" then
        local builtin = modules[name]
        if builtin then return copy(builtin) end
        local namespace = string.match(name, "^[^.]+")
        assert(namespace ~= "wayspot" and namespace ~= "wattle" and namespace ~= "snowman", "unknown Wayspot module: " .. name)
        assert(import_local, "unknown Wayspot module: " .. name)
        return import_local(name)
    end
    -- Construct the index without opening services. Calling a source is what
    -- declares a need for live data.
    local root = { wattle = {}, snowman = {} }
    for path, mod in pairs(modules) do
        local ns, key = string.match(path, "^([^.]+)%.(.+)$")
        if ns == "wayspot" then root[key] = copy(mod) else root[ns][key] = copy(mod) end
    end
    return root
end

local function action_available(action)
    if not action then return true end
    if tray_action(action) or private_portal_action(action) then return true end
    if action.kind == "portal_approve" or action.kind == "portal_screen" or action.kind == "portal_cancel" or action.kind == "portal_region" or action.kind == "portal_region_capture" then return false end
    if action.kind == "tray_activate" or action.kind == "tray_menu" then return tray_allowed end
    if action.kind == "tray_invoke" or action.kind == "tray_navigate" or action.kind == "tray_back" then return false end
    if action.kind == "screencast_stop" then return true end
    if action.kind == "recording_start" or action.kind == "recording_cancel" or action.kind == "recording_stop" then return true end
    if action.kind == "notification_dismiss" then return notification_allowed end
    if action.kind == "app_launch" then return apps_allowed end
    if action.kind == "clipboard_restore" or action.kind == "clipboard_pin"
       or action.kind == "clipboard_unpin" or action.kind == "clipboard_remove" or action.kind == "clipboard_edit"
       or action.kind == "clipboard_save" or action.kind == "clipboard_cancel" or action.kind == "clipboard_caret" then return clipboard_allowed end
    if action.kind == "keyboard_capture" then return keyboard_allowed end
    if action.kind == "popup_toggle" then return popup_allowed end
    if action.kind == "window_close" or action.kind == "window_move" or action.kind == "window_resize" then
        return in_window_view
    end
    if action.kind == "surface_toggle" then return surface_allowed end
    return focus_allowed
end

local function pixels(n, message)
    assert(type(n) == "number" and n >= 0 and n <= 8192 and n % 1 == 0, message)
    return n
end

local function padding(value)
    if type(value) == "number" then
        local n = pixels(value, "padding must be nonnegative logical pixels")
        return { n, n, n, n }
    end
    assert(type(value) == "table", "expected padding number or sides")
    for side in pairs(value) do
        assert(side == "top" or side == "right" or side == "bottom" or side == "left", "unknown padding side")
        pixels(value[side], "padding must be nonnegative logical pixels")
    end
    return { value.top or 0, value.right or 0, value.bottom or 0, value.left or 0 }
end

local function paints(node)
    return node.text or node.fill or node.action or node.image or node.app_image
        or node.clipboard_image or node.screenshot_image or node.control_icon or node.search_field
end

-- Compile the authored tree to bounded geometry. This is the same geometry
-- the host paints and hit-tests. No widget here knows what a workspace is.
local function resolve(node, x, y, available_w, available_h, frame, depth, font, color, limits)
    assert(depth <= 12, "view nesting exceeds 12")
    if node.detail then
        assert(limits.details, "details cannot nest")
        assert(#limits.details < limits.max, "too many optional details")
        local first = #frame + 1
        local entry = { first = first, preferred = node.detail.preferred,
            x = x, y = y, w = available_w, h = available_h, depth = depth, font = font, color = color }
        local details = limits.details
        local width, height = resolve(node.detail.compact, x, y, available_w, available_h, frame, depth, font, color,
                                      { max = limits.max })
        entry.count = #frame - first + 1
        details[#details + 1] = entry
        return width, height
    end
    -- Only typography crosses a box boundary; padding/fill are not inherited.
    if node.font ~= nil then font = node.font end
    if node.color ~= nil then color = node.color end
    local width, height = node.width or available_w, node.height or available_h
    assert(width > 0 and height > 0 and width <= available_w and height <= available_h,
           "node does not fit")
    local inset = node.padding ~= nil and padding(node.padding) or nil
    local inner_x, inner_y, inner_w, inner_h = x, y, width, height
    if inset then
        local top, right, bottom, left = inset[1], inset[2], inset[3], inset[4]
        inner_x, inner_y = x + left, y + top
        inner_w, inner_h = width - left - right, height - top - bottom
        assert(inner_w > 0 and inner_h > 0, "padding consumes the node")
    end
    if paints(node) then
        assert(action_available(node.action) and action_available(node.secondary), "action must come from a Wayspot module")
        assert(not node.image or needs_tray, "tray image source must come from the live tray")
        assert(not node.app_image or app_image_allowed, "application image source must come from a Wayspot module")
        assert(not node.clipboard_image or node.clipboard_image == clipboard_image_allowed, "clipboard image source must come from the selected preview")
        assert(not node.screenshot_image or (screenshot_source ~= nil and node.screenshot_image == screenshot_source),
               "screenshot image source must come from this window")
        assert(#frame < limits.max, "view exceeds its painted node limit")
        frame[#frame + 1] = {
            x = x, y = y, width = width, height = height, padding = inset, control_icon = node.control_icon,
            text = node.text, semantic_name = node.semantic_name, search_field = node.search_field, text_align = node.text_align, overflow = node.overflow, font = font, fill = node.fill, fill_opacity = node.fill_opacity, color = color,
            hover = node.hover, expanded_fill = node.expanded_fill, selection_fill = node.selection_fill, radius = node.radius, corner_style = node.corner_style, action = tray_action(node.action) or private_portal_action(node.action) or node.action, secondary = node.secondary, image = node.image, app_image = node.app_image, clipboard_image = node.clipboard_image, screenshot_image = node.screenshot_image and true,
        }
    end
    if node.child then
        local child_width = node.child.width or inner_w
        local child_height = node.child.height or inner_h
        assert(child_width <= inner_w and child_height <= inner_h, "button child does not fit")
        resolve(node.child, inner_x + (inner_w - child_width) // 2, inner_y + (inner_h - child_height) // 2,
                inner_w, inner_h, frame, depth + 1, font, color, limits)
    end
    if node.rows then
        for i, row in ipairs(node.rows.children) do
            local count, top, span = row_geometry(inner_h, node.rows.height, node.rows.gap, i)
            assert(count, "row exceeds list bounds")
            resolve(row, inner_x, inner_y + top, inner_w, span, frame, depth + 1, font, color, limits)
        end
    end
    if node.positioned then
        local group = node.positioned
        if group.base then resolve(group.base, inner_x, inner_y, inner_w, inner_h, frame, depth + 1, font, color, limits) end
        assert(#group.children <= limits.max, "too many positioned decorations")
        for _, placement in ipairs(group.children) do
            local dx, dy = placement.x or 0, placement.y or 0
            pixels(dx, "decoration x must be nonnegative logical pixels")
            pixels(dy, "decoration y must be nonnegative logical pixels")
            assert(dx < inner_w and dy < inner_h, "decoration origin is outside the box")
            local first = #frame + 1
            resolve(placement.node, inner_x + dx, inner_y + dy, inner_w - dx, inner_h - dy, frame, depth + 1, font, color,
                    { max = limits.max })
            -- Decorations paint last but cannot obscure the base's event targets.
            for i = first, #frame do
                assert(not frame[i].action and not frame[i].secondary and not frame[i].search_field, "positioned decoration must be passive")
            end
        end
    end
    if node.children then
        local axis = node.vertical and "height" or "width"
        local weights, siblings = 0, 0
        for _, child in ipairs(node.children) do
            siblings = siblings + 1
            if child.grow ~= nil then
                local weight = child.grow
                assert(type(weight) == "number" and weight % 1 == 0 and weight >= 1 and weight <= 64,
                       "grow must be an integer from 1 to 64")
                assert(child[axis] == nil, "grow conflicts with an explicit size on the stack axis")
                weights = weights + weight
            end
        end
        local free, used = 0, 0
        if weights > 0 then
            assert(type(node.gap) == "number" and node.gap >= 0 and node.gap % 1 == 0, "growing stacks need whole nonnegative gaps")
            free = (node.vertical and inner_h or inner_w) - (siblings - 1) * node.gap
            for _, child in ipairs(node.children) do
                if child.grow == nil then
                    local fixed = child[axis]
                    assert(type(fixed) == "number" and fixed > 0 and fixed % 1 == 0,
                           "size all non-growing siblings on the stack axis")
                    free = free - fixed
                end
            end
            assert(free > 0, "no space for growing children")
        end
        local dx, dy = 0, 0
        for _, child in ipairs(node.children) do
            local w, h = inner_w - dx, inner_h - dy
            if child.grow ~= nil then
                -- Cumulative edges put every leftover pixel in exactly one child.
                local last = free * used // weights
                used = used + child.grow
                local span = free * used // weights - last
                if node.vertical then h = span else w = span end
            end
            w, h = resolve(child, inner_x + dx, inner_y + dy, w, h, frame, depth + 1, font, color, limits)
            if node.vertical then dy = dy + h + node.gap else dx = dx + w + node.gap end
            assert(dx >= 0 and dy >= 0, "negative layout offset")
        end
    end
    return width, height
end

-- Match interactive geometry and identity before letting richer decoration
-- replace the compact nodes. Bounds and action checks still go through resolve.
local function same_action(a, b)
    if a == b then return true end
    if not a or not b then return false end
    for key, value in pairs(a) do if b[key] ~= value then return false end end
    for key in pairs(b) do if a[key] == nil then return false end end
    return true
end

local function next_control(nodes, first, last)
    for i = first, last do
        local node = nodes[i]
        if node.action or node.secondary or node.search_field then return i end
    end
end

-- Count only up to the space on offer, so an expensive variant can be
-- declined without laying it out or consuming the frame's instruction budget.
local function detail_fits(node, available, depth)
    assert(depth <= 12 and not node.detail, "invalid nested detail")
    if paints(node) then available = available - 1 end
    if available < 0 then return available end
    local group = node.positioned
    local child = node.child or (group and group.base)
    if child then available = detail_fits(child, available, depth + 1) end
    if available < 0 then return available end
    if group then
        for _, placement in ipairs(group.children) do
            available = detail_fits(placement.node, available, depth + 1)
            if available < 0 then return available end
        end
    end
    local children = node.children or (node.rows and node.rows.children)
    if children then
        for _, item in ipairs(children) do
            available = detail_fits(item, available, depth + 1)
            if available < 0 then return available end
        end
    end
    return available
end

local function choose_details(nodes, details, limit)
    if #details == 0 then return nodes end
    local result, cursor, remaining = {}, 1, limit - #nodes
    for _, detail in ipairs(details) do
        local available = remaining + detail.count
        if detail_fits(detail.preferred, available, detail.depth) >= 0 then
            local preferred = {}
            local first, last = detail.first, detail.first + detail.count - 1
            resolve(detail.preferred, detail.x, detail.y, detail.w, detail.h, preferred, detail.depth, detail.font, detail.color,
                    { max = available })
            local a, b = first, 1
            while true do
                a, b = next_control(nodes, a, last), next_control(preferred, b, #preferred)
                if a == nil and b == nil then break end
                local x, y = a and nodes[a], b and preferred[b]
                assert(x and y and x.x == y.x and x.y == y.y and x.width == y.width and x.height == y.height
                       and x.search_field == y.search_field and x.semantic_name == y.semantic_name and same_action(x.action, y.action) and same_action(x.secondary, y.secondary),
                       "detail cannot change its controls")
                a, b = a + 1, b + 1
            end
            for i = cursor, first - 1 do result[#result + 1] = nodes[i] end
            for _, node in ipairs(preferred) do result[#result + 1] = node end
            cursor, remaining = last + 1, remaining - #preferred + detail.count
        end
    end
    for i = cursor, #nodes do result[#result + 1] = nodes[i] end
    return result
end

-- The author receives only ordinary Lua tools and the import catalogue.
-- The host functions and the snapshot have no names in that environment.
local function environment()
    return {
        assert = assert, error = error, ipairs = ipairs, next = next, pairs = pairs,
        select = select, tonumber = tonumber, tostring = tostring, type = type,
        math = copy(math), string = copy(string), table = copy(table),
        require = import,
    }
end

local function wrap(spec, window_view)
    spec = copy(spec)
    assert(type(spec.view) == "function", "surface.view must be a function")
    local context, consent, clipboard = {}, {}, {}
    if spec.on_key ~= nil then
        local on_key = spec.on_key
        assert(type(on_key) == "function", "layer.on_key must be a function")
        spec.on_key = function(key)
            portal_context = consent
            local result = on_key(key)
            portal_context = nil
            if result == leave_keyboard then return { leave = true } end
            if result == clear_field then return { clear_field = true } end
            if result == true then return { redraw = true } end
            if not result then return {} end
            tray_context, portal_context = context, consent
            in_window_view = window_view == true
            local valid = type(result) == "table" and action_available(result)
            in_window_view = false
            local packed = valid and (tray_action(result) or private_portal_action(result) or result)
            tray_context, portal_context = nil, nil
            assert(valid, "invalid keyboard action")
            return { action = packed }
        end
    end
    local view = spec.view
    spec.view = function(frame)
        context.previous_view, context.previous_raw = context.view, context.raw
        context.view, context.raw, context.actions = nil, nil, nil
        tray_context, portal_context = context, consent
        consent.request, consent.ticket, consent.actions, consent.count = nil, nil, frame.portal_request and {} or nil, 0
        input, extent, needs_snowman, needs_notifications, needs_tray = frame.desktop, frame, false, false, false
        frame.icon_set, frame.icon_requests = {}, {}
        app_image_allowed, clipboard_image_allowed = false, nil
        screenshot_source = frame.screenshot_size and {} or nil
        frame.clipboard_cursor = clipboard
        local tree = view()
        input, extent = nil, nil
        local nodes, details = {}, {}
        in_window_view = window_view == true
        resolve(tree, 0, 0, frame.width, frame.height, nodes, 0, nil, nil, { max = frame.node_limit, details = details })
        nodes = choose_details(nodes, details, frame.node_limit)
        screenshot_source, in_window_view = nil, false
        tray_context, portal_context = nil, nil
        return { nodes = nodes, snowman = needs_snowman, notifications = needs_notifications,
                 active_notification = frame.needs_active or false, notification_icon_requested = frame.needs_notification_icon or false,
                 apps = frame.needs_apps or false,
                 apps_query = frame.requested_query, apps_offset = frame.requested_app_offset, icon_requests = frame.icon_requests, tray = needs_tray,
                 clipboard = frame.needs_clipboard or false, clipboard_query = frame.clipboard_query, clipboard_offset = frame.clipboard_offset,
                 clipboard_preview = frame.requested_preview }
    end
    return spec
end

local function options_for(handle, role, startup)
    local entry = declarations and declarations[handle] or startup and startup[handle]
    assert(entry and entry.role == role, "expected a wattle." .. role .. " declaration")
    return entry.options
end

local function layer_spec(handle, startup)
    local spec = wrap(options_for(handle, "layer", startup))
    if spec.popup ~= nil then
        local popup = options_for(spec.popup, "popup", startup)
        assert(popup.popup == nil, "a popup cannot declare its own popup factory")
        spec.popup = wrap(popup)
    end
    return spec
end

-- Retained by the host, never installed in either global environment.
return function(config)
    if config == 0 then
        declarations, declaration_count = {}, 0
        return environment()
    end
    if type(config) == "function" then geometry = config; return end
    if config == 1 then
        return function(compile, provider)
            local cache, loading = {}, {}
            import_local = function(name)
                if cache[name] ~= nil then return cache[name] end
                assert(not loading[name], "cyclic local Lua import: " .. name)
                loading[name] = true
                local chunk, diagnostic = compile(provider, name, environment())
                assert(chunk, diagnostic or "cannot load local Lua module: " .. name)
                local value = chunk()
                if value == nil then value = true end
                cache[name], loading[name] = value, nil
                return value
            end
        end
    end
    if config.layer ~= nil then config.layer = layer_spec(config.layer) end
    if config.notification_banner ~= nil then config.notification_banner = layer_spec(config.notification_banner) end
    if config.surfaces ~= nil then
        assert(type(config.surfaces) == "table", "surfaces must be a table")
        local surfaces = {}
        for name, handle in pairs(config.surfaces) do
            local entry = assert(declarations[handle], "expected a layer or window declaration")
            if entry.role == "window" then
                surfaces[name] = { window = wrap(entry.options, true) }
            else
                surfaces[name] = { layer = layer_spec(handle) }
            end
        end
        config.surfaces = surfaces
    end
    if type(config.layers) == "function" then
        local factory, startup = config.layers, declarations
        config.layers = function(outputs)
            declarations, declaration_count = {}, 0
            output_list = outputs
            local layers = factory()
            output_list = nil
            local specs = {}
            for key, handle in pairs(layers) do specs[key] = layer_spec(handle, startup) end
            declarations = nil
            return specs
        end
    end
    declarations = nil
    return config
end
