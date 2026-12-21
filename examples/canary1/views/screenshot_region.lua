local box = require("wattle.box")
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
            if not request or width < 250 then return box.new {} end
            local selection = portal.selection()
            if selection and selection.ready then confirm = portal.capture_region(request) end
            local guide = selection and ("%d × %d  ·  Drag to reselect"):format(selection.width, selection.height) or "Drag to select a region"
            local tools = layout.row {
                width = 408, height = 36, gap = 6, fill = theme.palette.surface,
                children = {
                    text.new { width = 216, text = guide, color = theme.palette.text },
                    confirm and button.new { width = 100, text = "Capture", action = confirm, style = theme.styles.row }
                        or text.new { width = 100, text = "Capture", color = theme.palette.subheading },
                    button.new { width = 76, text = "Cancel", action = portal.cancel(request), style = theme.styles.row },
                },
            }
            local top
            if width >= 428 then
                top = layout.column { children = {
                    box.new { height = 12 },
                    layout.row { height = 36, children = { box.new { width = (width - 408) // 2 }, tools } },
                } }
            end
            local outline = {}
            local function edge(x, y, w, h)
                outline[#outline + 1] = { x = x, y = y, node = box.new { width = w, height = h, fill = 0x9fe2d0 } }
            end
            if selection then
                edge(selection.x, selection.y, selection.width, 1)
                if selection.height > 1 then edge(selection.x, selection.y + selection.height - 1, selection.width, 1) end
                if selection.height > 2 then
                    edge(selection.x, selection.y + 1, 1, selection.height - 2)
                    if selection.width > 1 then edge(selection.x + selection.width - 1, selection.y + 1, 1, selection.height - 2) end
                end
            end
            return layout.positioned { base = top, children = outline }
        end,
    }
end
