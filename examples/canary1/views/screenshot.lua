local portal = require("wayspot.portal")
local windows = require("snowman.windows")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local button = require("wattle.button")
local keyboard = require("wattle.keyboard")
local theme = require("theme")
local palette, space = theme.palette, theme.space

local slots = 4

return function()
    local offset, maximum = 0, 0
    local latest, latest_purpose
    local groups, selection, confirm = {}, nil, nil

    local function location()
        if not selection then return end
        for column, group in ipairs(groups) do
            if group.kind == selection.kind then
                for index, row in ipairs(group.rows) do
                    if row.id == selection.id then return column, index end
                end
            end
        end
    end

    local function select_row(column, index)
        local group = groups[column]
        if not group or #group.rows == 0 then return end
        index = math.max(1, math.min(index, #group.rows))
        selection = { kind = group.kind, id = group.rows[index].id }
        offset = math.min(offset, math.max(0, #group.rows - slots))
        offset = math.max(index - slots, math.min(index - 1, offset))
        return true
    end

    local function navigate(key)
        if key.control or key.alt or key.logo then return end
        if not key.pressed then
            if key.name == "Escape" then return keyboard.leave() end
            if key.name == "Return" then return confirm end
        end
        local tab = not key.pressed and (key.name == "Tab" or key.name == "ISO_Left_Tab")
        local back = key.name == "Left" and key.pressed or tab and (key.shift or key.name == "ISO_Left_Tab")
        local forward = key.name == "Right" and key.pressed or tab and not back
        local vertical = key.pressed and (key.name == "Up" or key.name == "Down")
        if not (back or forward or vertical) then return end
        local column, index = location()
        if not column then
            local reverse = back or key.name == "Up"
            for c = reverse and #groups or 1, reverse and 1 or #groups, reverse and -1 or 1 do
                local visible = math.min(offset, math.max(0, #groups[c].rows - slots))
                if select_row(c, visible + (reverse and slots or 1)) then return true end
            end
            return
        end
        if vertical then
            return select_row(column, index + (key.name == "Down" and 1 or -1))
        end
        local delta = back and -1 or 1
        if tab and #groups > 0 then
            for step = 1, #groups do
                local c = (column - 1 + step * delta) % #groups + 1
                if select_row(c, index) then return true end
            end
            return
        end
        for c = column + delta, back and 1 or #groups, delta do
            if select_row(c, index) then return true end
        end
    end

    local function choices(request, group)
        local rows = group.rows
        local children = {
            text.new { height = 22, text = group.label, color = palette.subheading, text_align = "left" },
        }
        local first = math.min(offset, math.max(0, #rows - slots)) + 1
        for i = first, math.min(first + slots - 1, #rows) do
            local row = rows[i]
            local action = group.action(request, row.id)
            local selected = selection and selection.kind == group.kind and selection.id == row.id
            if selected then confirm = action end
            children[#children + 1] = button.new {
                height = 33, style = theme.styles.row,
                text = row[group.caption], color = palette.text, overflow = "ellipsis",
                fill = selected and palette.selected or nil, action = action,
            }
        end
        if #rows == 0 then
            children[#children + 1] = text.new { height = 33, text = "No targets available", color = palette.subheading }
        end
        return layout.column { grow = 1, gap = 5, children = children }
    end

    return layer.new(theme.floating_options {
        edge = "center", level = "overlay",
        width = 552, height = 300, key_repeat = "navigation",
        on_key = navigate,
        on_scroll = function(delta)
            if delta == 0 then return false end
            local next_offset = math.max(0, math.min(maximum, offset + (delta < 0 and -1 or 1)))
            if next_offset == offset then return false end
            offset, selection = next_offset, nil
            return true
        end,
        view = function()
            confirm, groups, maximum = nil, {}, 0
            local request = portal.pending()
            if not request then
                latest, selection = nil, nil
                return text.new { text = "No capture request", fill = palette.surface }
            end
            if latest ~= request.generation or latest_purpose ~= request.purpose then
                latest, latest_purpose, offset, selection = request.generation, request.purpose, 0, nil
            end
            local sharing = request.purpose == "screencast"
            local app = request.app_id == "" and "A desktop application" or request.app_label
            local function offer(kind, label, rows, caption, action)
                groups[#groups + 1] = { kind = kind, label = label, rows = rows, caption = caption, action = action }
                maximum = math.max(maximum, #rows - slots)
            end
            if request.target == "choose" or request.target == "window" then
                offer("window", "Window", windows.list() or {}, "title", portal.approve)
            end
            local screen = request.target == "choose" or request.target == "screen"
            local region = request.area_enabled and (request.target == "choose" or request.target == "area")
            if screen or region then
                local screens = portal.screens()
                if screen then offer("screen", "Screen", screens, "name", portal.screen) end
                if region then offer("area", "Region", screens, "name", portal.region) end
            end
            offset = math.min(offset, maximum)
            local column, index = location()
            if column then select_row(column, index) else selection = nil end
            local columns = {}
            for i, group in ipairs(groups) do columns[i] = choices(request, group) end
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
    })
end
