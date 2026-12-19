-- A quiet top panel: numbered workspaces at left, focused window in the center.
local outputs = require("wattle.outputs")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local workspaces = require("snowman.workspaces")
local windows = require("snowman.windows")
local focus = require("snowman.focus")

local function panel(output)
    return layer.new {
        output = output.name, edge = "top", width = "fill", height = 38, reserve = true,
        view = function()
            local width, height = layer.size()
            if width < 240 then return text.new { fill = 0x202124 } end

            local side = math.min(240, math.floor(width / 3))
            local chips = { layout.row { width = 8, children = {} } }
            local choices = workspaces.list() or {}
            for i = 1, math.min(#choices, math.floor((side - 8) / 32)) do
                local workspace = choices[i]
                chips[#chips + 1] = button.new {
                    width = 28, height = height, text = tostring(workspace.id), radius = 10,
                    fill = workspace.active and 0x495471 or nil,
                    hover = 0x343846, color = 0xeff1f7, action = focus.workspace(workspace.id),
                }
            end

            local title = "Activities"
            for _, window in ipairs(windows.list() or {}) do
                if window.active and window.title ~= "" then
                    title = string.gsub(window.title, "%c", " ")
                    break
                end
            end

            return layout.row {
                fill = 0x202124, children = {
                    layout.row { width = side, gap = 4, children = chips },
                    text.new { width = width - 2 * side, text = title, color = 0xf2f2f6 },
                    text.new { width = side, text = "WAYSPOT", color = 0xb1bad6 },
                },
            }
        end,
    }
end

return {
    notifications = false,
    tray = false,
    layers = function()
        local bars = {}
        for _, output in ipairs(outputs.list()) do bars[#bars + 1] = panel(output) end
        return bars
    end,
}
