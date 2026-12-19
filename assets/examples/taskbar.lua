local ui = require("wayspot.ui")
local desktop = require("wayspot.desktop")

local function workspace(space)
    return ui.button {
        width = 36, height = 34, radius = 8, text = tostring(space.id),
        fill = space.active and 0xf0bd8b or space.occupied and 0x333d57 or 0x1e2639,
        color = space.active and 0x251a16 or 0xd3deff,
        hover = space.active and 0xf0bd8b or 0x40516a,
        action = desktop.focusWorkspace(space.id),
    }
end

local function task(window)
    return ui.button {
        width = 145, height = 34, radius = 8, text = window.title,
        fill = window.active and 0xadc7fa or 0x202a3e,
        color = window.active and 0x18233b or 0xd3deff,
        hover = window.active and 0xadc7fa or 0x40516a,
        action = desktop.focusWindow(window.id),
    }
end

return {
    layer = ui.layer {
        edge = "bottom", margin = 8, reserve = true,
        width = 924, height = 52,
        view = function(state)
            local workspaces, tasks = {}, {}
            for i = 1, math.min(6, #state.workspaces) do
                workspaces[i] = workspace(state.workspaces[i])
            end
            for i = 1, math.min(3, #state.windows) do
                tasks[i] = task(state.windows[i])
            end

            -- Box sizes and composition belong to this config, not the host.
            return ui.column {
                fill = 0x121623,
                children = {
                    ui.text { height = 1, fill = 0x35415d },
                    ui.row { height = 8, children = {} },
                    ui.row {
                        height = 34, gap = 7,
                        children = {
                            ui.row { width = 2, children = {} },
                            ui.text { width = 102, radius = 8, text = "WAYSPOT", fill = 0x273151, color = 0xd3deff },
                            ui.row { width = 252, gap = 6, children = workspaces },
                            ui.row { width = 445, gap = 5, children = tasks },
                            ui.text { width = 70, radius = 8, text = "SNOW", fill = 0x232d3f, color = 0x9db7cc },
                        },
                    },
                },
            }
        end,
    },
}
