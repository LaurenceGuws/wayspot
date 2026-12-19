local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local focus = require("snowman.focus")
local workspaces = require("snowman.workspaces")
local windows = require("snowman.windows")

local function workspace(space)
    return button.new {
        width = 36, height = 34, radius = 8, text = tostring(space.id),
        fill = space.active and 0xf0bd8b or space.occupied and 0x333d57 or 0x1e2639,
        color = space.active and 0x251a16 or 0xd3deff,
        hover = space.active and 0xf0bd8b or 0x40516a,
        action = focus.workspace(space.id),
    }
end

local function task(window)
    return button.new {
        width = 145, height = 34, radius = 8, text = window.title,
        fill = window.active and 0xadc7fa or 0x202a3e,
        color = window.active and 0x18233b or 0xd3deff,
        hover = window.active and 0xadc7fa or 0x40516a,
        action = focus.window(window.id),
    }
end

return {
    layer = layer.new {
        edge = "bottom", margin = 8, reserve = true,
        width = 924, height = 52,
        view = function()
            local spaces, tasks = {}, {}
            local workspace_list, workspace_status = workspaces.list()
            local window_list = windows.list()
            for i = 1, math.min(6, #(workspace_list or {})) do
                spaces[i] = workspace(workspace_list[i])
            end
            for i = 1, math.min(3, #(window_list or {})) do
                tasks[i] = task(window_list[i])
            end
            if workspace_status == "unavailable" then
                spaces[1] = text.new {
                    width = 240, text = "Snowman unavailable", radius = 8,
                    fill = 0x333d57, color = 0xd3deff,
                }
            end

            -- Box sizes and composition belong to this config, not the host.
            return layout.column {
                fill = 0x121623,
                children = {
                    text.new { height = 1, fill = 0x35415d },
                    layout.row { height = 8, children = {} },
                    layout.row {
                        height = 34, gap = 7,
                        children = {
                            layout.row { width = 2, children = {} },
                            text.new { width = 102, radius = 8, text = "WAYSPOT", fill = 0x273151, color = 0xd3deff },
                            layout.row { width = 252, gap = 6, children = spaces },
                            layout.row { width = 445, gap = 5, children = tasks },
                            text.new { width = 70, radius = 8, text = "SNOW", fill = 0x232d3f, color = 0x9db7cc },
                        },
                    },
                },
            }
        end,
    },
}
