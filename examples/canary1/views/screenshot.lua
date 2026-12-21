local portal = require("wayspot.portal")
local windows = require("snowman.windows")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local keyboard = require("wattle.keyboard")
local theme = require("theme")
local palette, space, chrome = theme.palette, theme.space, theme.floating

local slots = 4

local function choices(label, rows, caption, action, offset)
    local children = {
        text.new { height = 22, text = label, color = palette.subheading, text_align = "left" },
    }
    local first = math.min(offset, math.max(0, #rows - slots)) + 1
    for i = first, math.min(first + slots - 1, #rows) do
        children[#children + 1] = button.new {
            height = 33, style = theme.styles.row,
            text = caption(rows[i]), color = palette.text, overflow = "ellipsis",
            action = action(rows[i]),
        }
    end
    if #rows == 0 then
        children[#children + 1] = text.new { height = 33, text = "No targets available", color = palette.subheading }
    end
    return layout.column { grow = 1, gap = 5, children = children }
end

return function()
    local offset, maximum, latest, latest_purpose = 0, 0, nil, nil
    return layer.new {
        edge = "center", level = "overlay",
        width = 552, height = 300,
        radius = chrome.radius, corner_style = chrome.corner_style, border = chrome.border,
        on_key = function(key)
            if key.name == "Escape" and not key.pressed then return keyboard.leave() end
        end,
        on_scroll = function(delta)
            if delta == 0 then return false end
            local next_offset = math.max(0, math.min(maximum, offset + (delta < 0 and -1 or 1)))
            if next_offset == offset then return false end
            offset = next_offset
            return true
        end,
        view = function()
            local request = portal.pending()
            if not request then
                latest = nil
                return text.new { text = "No screenshot request", fill = palette.surface }
            end
            if latest ~= request.generation or latest_purpose ~= request.purpose then
                latest, latest_purpose, offset = request.generation, request.purpose, 0
            end
            local sharing = request.purpose == "screencast"
            local app = request.app_id == "" and "A desktop application" or request.app_label
            local columns = {}
            maximum = 0
            if request.target == "choose" or request.target == "window" then
                local rows = windows.list() or {}
                maximum = math.max(maximum, #rows - slots)
                columns[#columns + 1] = choices("Window", rows, function(row) return row.title end,
                    function(row) return portal.approve(request, row.id) end, offset)
            end
            if request.target == "choose" or request.target == "screen" then
                local rows = portal.screens()
                maximum = math.max(maximum, #rows - slots)
                columns[#columns + 1] = choices("Screen", rows, function(row) return row.name end,
                    function(row) return portal.screen(request, row.id) end, offset)
            end
            if request.area_enabled and (request.target == "choose" or request.target == "area") then
                local rows = portal.screens()
                maximum = math.max(maximum, #rows - slots)
                columns[#columns + 1] = choices("Region", rows, function(row) return row.name end,
                    function(row) return portal.region(request, row.id) end, offset)
            end
            local inset = space.inset + 2
            local body = layout.column {
                padding = inset, gap = 6, fill = palette.surface,
                children = {
                    text.new { height = 26, text = sharing and "Share a screen" or "Share a screenshot", color = palette.heading, text_align = "left" },
                    text.new { height = 24, text = app .. (sharing and " is asking to share a screen." or " is asking for a screenshot."), color = palette.subheading, text_align = "left", overflow = "ellipsis" },
                    layout.row { height = 174, gap = 10, children = columns },
                    button.new { height = 30, style = theme.styles.button, text = "Cancel", action = portal.cancel(request) },
                },
            }
            return theme.satin(body, inset)
        end,
    }
end
