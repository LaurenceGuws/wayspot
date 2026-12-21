local layer = require("wattle.layer")
local surface = require("wattle.surface")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local keyboard = require("wattle.keyboard")
local portal = require("wayspot.portal")
local theme = require("theme")

return function()
    local confirm
    return layer.new {
        edge = "center", level = "overlay", cover_output = true, transparent = true,
        on_key = function(key)
            if key.pressed then return end
            if key.name == "Escape" then return keyboard.leave() end
            if key.name == "Return" then return confirm end
        end,
        view = function()
            confirm = nil
            local request = portal.pending()
            local width = surface.size()
            if not request or width < 250 then return text.new {} end
            local box = portal.selection()
            if box and box.ready then confirm = portal.capture_region(request) end
            local guide = box and ("%d × %d  ·  Drag to reselect"):format(box.width, box.height) or "Drag to select a region"
            local tools = layout.row {
                width = 408, height = 36, gap = 6, fill = theme.palette.surface,
                children = {
                    text.new { width = 216, text = guide, color = theme.palette.text },
                    confirm and button.new { width = 100, text = "Capture", action = confirm, style = theme.styles.row }
                        or text.new { width = 100, text = "Capture", color = theme.palette.subheading },
                    button.new { width = 76, text = "Cancel", action = portal.cancel(request), style = theme.styles.row },
                },
            }
            local tree = text.new {}
            if width >= 428 then
                tree = layout.column { children = {
                    text.new { height = 12 },
                    layout.row { height = 36, children = { text.new { width = (width - 408) // 2 }, tools } },
                } }
            end
            local function edge(x, y, w, h)
                tree = layout.overlay {
                    base = tree, x = x, y = y,
                    decoration = text.new { width = w, height = h, fill = 0x9fe2d0 },
                }
            end
            if box then
                edge(box.x, box.y, box.width, 1)
                if box.height > 1 then edge(box.x, box.y + box.height - 1, box.width, 1) end
                if box.height > 2 then
                    edge(box.x, box.y + 1, 1, box.height - 2)
                    if box.width > 1 then edge(box.x + box.width - 1, box.y + 1, 1, box.height - 2) end
                end
            end
            return tree
        end,
    }
end
