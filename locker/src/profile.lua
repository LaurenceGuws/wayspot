-- Trusted role bootstrap. Only presentation facts and one opaque intent.
local frame, declaration, authored
local configuring = false
local submit_token = {}
local compiler = viewCompiler(function(node)
    assert(not node.secondary and not node.image and not node.app_image
        and not node.clipboard_image and not node.screenshot_image
        and not node.control_icon and not node.search_field, "unsupported lock content")
    if node.action ~= nil then
        assert(node.action == submit_token and frame.feedback ~= "checking", "expected lock.submit()")
        return {kind="submit"}
    end
end)
local modules = {
    ["wayspot.lock"] = {
        new = function(spec)
            assert(configuring and declaration == nil, "expected one lock declaration")
            assert(type(spec) == "table" and type(spec.view) == "function", "lock.view must be a function")
            for key in pairs(spec) do assert(key == "view", "unknown lock option") end
            declaration, authored = {}, spec.view
            return declaration
        end,
        size = function()
            assert(frame, "lock.size() requires a view")
            return frame.width, frame.height
        end,
        state = function()
            assert(frame, "lock.state() requires a view")
            return { feedback=frame.feedback, interaction=frame.interaction, window=frame.window, synthetic=frame.synthetic }
        end,
        submit = function()
            assert(frame and frame.feedback ~= "checking", "submit unavailable")
            return submit_token
        end,
    },
}
for name, module in pairs(compiler.modules) do modules[name] = module end
local loader = profileLoader(modules)

return function(config)
    if config == 0 then
        configuring, declaration, authored = true, nil, nil
        return loader.environment()
    end
    if config == 1 then return loader.install end
    if type(config) == "function" then compiler.geometry = config; return end
    assert(configuring and declaration ~= nil and config == declaration, "return a wayspot.lock declaration")
    configuring = false
    local view = authored
    declaration, authored = nil, nil
    return { view = function(next)
        frame = next
        local tree = view()
        local nodes = compiler.compile(tree, frame.width, frame.height, frame.node_limit)
        frame = nil
        return { nodes = nodes }
    end }
end
