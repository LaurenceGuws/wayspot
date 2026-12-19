local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local keyboard = require("wattle.keyboard")
local workspaces = require("snowman.workspaces")
local focus = require("snowman.focus")

local previous_key, next_key = "Left", "Right"
local selected, workspace_list = nil, {}
local function move_selection(delta)
    for index, workspace in ipairs(workspace_list) do
        if workspace.id == selected then
            selected = workspace_list[(index - 1 + delta) % #workspace_list + 1].id
            return true
        end
    end
end

return {
    layer = layer.new {
        edge = "bottom", width = 540, height = 44, margin = 8, reserve = true,
        on_key = function(key)
            if key.control or key.alt or key.logo then return end
            if key.name == previous_key then return move_selection(-1) end
            if key.name == next_key then return move_selection(1) end
            if key.name == "Escape" then return keyboard.leave() end
            if key.name == "Return" and selected then return focus.workspace(selected) end
        end,
        view = function()
            local focused = keyboard.focused()
            local row = {
                text.new {
                    width = 192, radius = 8,
                    text = focused and "Arrows · Enter · Escape" or "Right-click for keys",
                    fill = focused and 0x31537a or 0x273151,
                },
            }
            local list = workspaces.list() or {}
            workspace_list = {}
            local initial, selected_present
            for i = 1, math.min(6, #list) do
                local workspace = list[i]
                workspace_list[i] = workspace
                if initial == nil or workspace.active then initial = workspace.id end
                if workspace.id == selected then selected_present = true end
            end
            if not focused then selected = nil
            elseif not selected_present then selected = initial end
            for _, workspace in ipairs(workspace_list) do
                row[#row + 1] = button.new {
                    width = 44, radius = 8, text = tostring(workspace.id),
                    fill = focused and workspace.id == selected and 0x81e5c4
                        or workspace.active and 0xf0bd8b or 0x252d40,
                    action = focus.workspace(workspace.id),
                }
            end
            return layout.row { gap = 8, fill = 0x121623, children = row }
        end,
    },
}
