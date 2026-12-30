-- Shared trusted profile environment and startup-only module cache.
local function copy(from)
    local to = {}
    for k, v in pairs(from) do to[k] = v end
    return to
end

local function profileLoader(modules)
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

    local function install(compile, provider)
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

    return { environment=environment, install=install }
end
