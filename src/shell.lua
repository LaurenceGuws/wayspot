-- The only import path is this built-in module catalogue. No filesystem loader.
local function copy(from)
    local to = {}
    for k, v in pairs(from) do to[k] = v end
    return to
end

local function box(spec)
    return {
        width = spec.width, height = spec.height,
        text = spec.text, fill = spec.fill, color = spec.color,
        hover = spec.hover, radius = spec.radius, action = spec.action,
    }
end

local function stack(spec, vertical)
    local node = box(spec)
    node.children, node.vertical, node.gap = spec.children, vertical, spec.gap or 0
    return node
end

local input, needs_snowman, focus_allowed

local function list(name)
    needs_snowman = true
    if not input then return nil, "unavailable" end
    return input[name]
end

local modules = {
    ["wattle.layer"] = {
        new = function(spec) return spec end,
    },
    ["wattle.layout"] = {
        row = function(spec) return stack(spec, false) end,
        column = function(spec) return stack(spec, true) end,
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
            return box(spec)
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
local function import(name)
    if name ~= "wayspot" then
        return copy(assert(modules[name], "unknown Wayspot module"))
    end
    -- Construct the index without opening services. Calling a source is what
    -- declares a need for live data.
    local root = { wattle = {}, snowman = {} }
    for path, mod in pairs(modules) do
        local ns, key = string.match(path, "^([^.]+)%.(.+)$")
        root[ns][key] = copy(mod)
    end
    return root
end

-- Compile the authored tree to bounded geometry. This is the same geometry
-- the host paints and hit-tests. No widget here knows what a workspace is.
local function resolve(node, x, y, available_w, available_h, frame, depth)
    assert(depth <= 12, "view nesting exceeds 12")
    local width, height = node.width or available_w, node.height or available_h
    assert(width > 0 and height > 0 and width <= available_w and height <= available_h,
           "node does not fit")
    if node.text or node.fill or node.action then
        assert(not node.action or focus_allowed, "import and use snowman.focus for focus actions")
        assert(#frame < 64, "view has more than 64 painted nodes")
        frame[#frame + 1] = {
            x = x, y = y, width = width, height = height,
            text = node.text, fill = node.fill, color = node.color,
            hover = node.hover, radius = node.radius, action = node.action,
        }
    end
    if node.children then
        local dx, dy = 0, 0
        for _, child in ipairs(node.children) do
            local w, h = resolve(child, x + dx, y + dy, width - dx, height - dy, frame, depth + 1)
            if node.vertical then dy = dy + h + node.gap else dx = dx + w + node.gap end
            assert(dx >= 0 and dy >= 0, "negative layout offset")
        end
    end
    return width, height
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

-- Retained by the host, never installed in either global environment.
return function(config)
    if config == 0 then return environment() end
    if type(config.layer) ~= "table" then return config end
    local spec = config.layer
    assert(type(spec.view) == "function", "layer.view must be a function")
    local view, width, height = spec.view, spec.width or 928, spec.height or 52
    spec.view = function(snapshot)
        input, needs_snowman = snapshot, false
        local tree = view()
        input = nil
        local nodes = {}
        resolve(tree, 0, 0, width, height, nodes, 0)
        return { nodes = nodes, snowman = needs_snowman }
    end
    return config
end
