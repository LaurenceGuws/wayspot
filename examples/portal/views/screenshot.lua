local portal = require("wayspot.portal")
local windows = require("snowman.windows")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local keyboard = require("wattle.keyboard")

return layer.new {
width = 400, height = 280,
radius = 12, corner_style = "continuous",
on_key = function(key)
    if key.name == "Escape" and not key.pressed then return keyboard.leave() end
end,
view = function()
    local request = portal.pending()
    if not request then return text.new { text = "No screenshot request", fill = 0x161d2b } end
    local app = request.app_id == "" and "A desktop application" or request.app_id
    local children = {
        text.new { height = 26, text = "Share a screenshot", color = 0xf1f5ff, text_align = "left" },
        text.new { height = 24, text = app .. " is asking for a window.", color = 0xc0cde1, text_align = "left", overflow = "ellipsis" },
    }
    local available = windows.list() or {}
    for i = 1, math.min(4, #available) do
        local window = available[i]
        children[#children + 1] = button.new {
            height = 34, radius = 6, fill = 0x29405c, hover = 0x365576,
            text = window.title, color = 0xffffff, overflow = "ellipsis",
            action = portal.approve(request, window.id),
        }
    end
    if #available == 0 then
        children[#children + 1] = text.new { height = 34, text = "No windows on this workspace", color = 0xc0cde1 }
    end
    children[#children + 1] = button.new {
        height = 30, radius = 6, text = "Cancel", fill = 0x232f43, hover = 0x394963,
        action = portal.cancel(request),
    }
    return layout.column { padding = 14, gap = 6, fill = 0x161d2b, children = children }
end,
}
