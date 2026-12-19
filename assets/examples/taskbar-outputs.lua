local outputs = require("wattle.outputs")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local workspaces = require("snowman.workspaces")
local windows = require("snowman.windows")
local focus = require("snowman.focus")

local function bar(output)
    -- A small example of sizing against logical output height, not mode pixels.
    local bar_height = output.logical and math.max(32, math.min(56, output.logical.height // 16)) or 44
    return layer.new {
        output = output.name,
        edge = "bottom", width = "fill", height = bar_height,
        margin = 8, reserve = true,
        view = function()
            local width, height = layer.size()
            local label_width = math.min(152, width)
            local row = {
                text.new {
                    width = label_width, fill = 0x273151, radius = 8,
                    text = output.name .. " · " .. width,
                },
            }
            local room = width - label_width
            local workspace_list = workspaces.list()
            local window_list = windows.list()
            if workspace_list then
                for i = 1, math.min(6, #workspace_list, math.floor(room / 42)) do
                    local workspace = workspace_list[i]
                    row[#row + 1] = button.new {
                        width = 36, radius = 8, text = tostring(workspace.id),
                        fill = workspace.active and 0xf0bd8b or 0x252d40,
                        color = workspace.active and 0x251a16 or 0xe8edff,
                        action = focus.workspace(workspace.id),
                    }
                    room = room - 42
                end
            elseif room >= 170 then
                row[#row + 1] = text.new {
                    width = 164, radius = 8, text = "Snowman unavailable", fill = 0x333d57,
                }
                room = room - 170
            end
            if window_list then
                for i = 1, math.min(3, #window_list, math.floor(room / 136)) do
                    local window = window_list[i]
                    row[#row + 1] = button.new {
                        width = 130, radius = 8, text = window.title,
                        fill = window.active and 0xadc7fa or 0x252d40,
                        color = window.active and 0x18233b or 0xe8edff,
                        action = focus.window(window.id),
                    }
                end
            end
            return layout.row { height = height, gap = 6, fill = 0x121623, children = row }
        end,
    }
end

return {
    layers = function()
        local bars = {}
        for _, output in ipairs(outputs.list()) do
            bars[#bars + 1] = bar(output)
        end
        return bars
    end,
}
