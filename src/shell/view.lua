-- Trusted bounded authored layout; the resident owns action and image admission.
-- Loaded lexically with its owner, never installed in the author's environment.
local function viewCompiler(admit)
    local owner = {}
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

    local function row_geometry(height, row_height, gap, index)
        return owner.geometry(0, height, row_height, gap, index)
    end

    local function row_range(total, slots, first)
        local start, count, last_start = owner.geometry(1, total, slots, first, 0)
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
            local action = admit(node)
            assert(#frame < limits.max, "view exceeds its painted node limit")
            frame[#frame + 1] = {
                x = x, y = y, width = width, height = height, padding = inset, control_icon = node.control_icon,
                text = node.text, semantic_name = node.semantic_name, search_field = node.search_field, text_align = node.text_align, overflow = node.overflow, font = font, fill = node.fill, fill_opacity = node.fill_opacity, color = color,
                hover = node.hover, expanded_fill = node.expanded_fill, selection_fill = node.selection_fill, radius = node.radius, corner_style = node.corner_style, action = action, secondary = node.secondary, image = node.image, app_image = node.app_image, clipboard_image = node.clipboard_image, screenshot_image = node.screenshot_image and true,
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

    owner.modules = {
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
    }

    owner.box = box
    owner.row_range = row_range
    function owner.compile(tree, width, height, limit)
        local nodes, details = {}, {}
        resolve(tree, 0, 0, width, height, nodes, 0, nil, nil, { max = limit, details = details })
        return choose_details(nodes, details, limit)
    end
    return owner
end
