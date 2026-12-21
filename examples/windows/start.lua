local apps = require("wayspot.apps")
local button = require("wattle.button")
local field = require("wattle.field")
local image = require("wattle.image")
local keyboard = require("wattle.keyboard")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local surface = require("wattle.surface")
local text = require("wattle.text")
local viewport = require("wattle.viewport")
local look = require("look")

return function()
    local range = viewport.new()
    local query, selected, total, page = "", 1, 0, nil

    return layer.new {
        edge = "center", level = "overlay",
        width = 536, height = 424, radius = 11,
        border = { width = 1, color = look.rim },
        key_repeat = "text",
        on_key = function(key)
            if key.control or key.alt or key.logo then return end
            if not key.pressed then
                if key.name == "Escape" then return keyboard.leave() end
                if key.name == "Return" then
                    local app = page and page.rows and page.rows[selected - page.first + 1]
                    if app then return apps.launch(app.id) end
                end
            elseif total > 0 and (key.name == "Up" or key.name == "Down") then
                selected = math.max(1, math.min(total, selected + (key.name == "Up" and -1 or 1)))
                range.reveal(selected)
                return true
            end
        end,
        on_scroll = function(delta)
            if range.scroll(delta) == 0 then return false end
            local first, count = range.range()
            selected = math.max(first, math.min(selected, first + count - 1))
            return true
        end,
        view = function()
            local width, height = surface.size()
            local inset, gap, search_height, heading_height = 22, 10, 40, 25
            local list_height = height - 2 * inset - search_height - heading_height - 2 * gap
            if width < 180 or list_height < 32 then return text.new { fill = look.panel } end
            local content_width = width - 2 * inset
            local typed = field.text()
            if typed ~= query then
                query, selected, total, page = typed, 1, 0, nil
                range.reset()
            end
            return layout.column {
                fill = look.panel, padding = inset, gap = gap,
                children = {
                    field.new { height = search_height, style = look.field, placeholder = "Search for apps", selection_fill = look.selected },
                    text.new { height = heading_height, text = query == "" and "All apps" or "Search results", text_align = "left", color = look.ink },
                    layout.rows {
                        height = list_height, row_height = 32, gap = 4,
                        children = function(capacity)
                            local first = range.fit(total, capacity)
                            page = apps.search(query, first, capacity)
                            total = page.total
                            range.fit(total, capacity)
                            if not page.rows or #page.rows == 0 then
                                if page.status == "pending" then return {} end
                                return { text.new { text = "No apps found", color = look.muted } }
                            end
                            selected = math.max(page.first, math.min(selected, page.first + #page.rows - 1))
                            local rows = {}
                            for i, app in ipairs(page.rows) do
                                local source = apps.icon(app)
                                local artwork = source and image.new { source = source, width = 18, height = 18 }
                                    or text.new { width = 18, height = 18, text = "□", color = look.muted }
                                rows[i] = button.new {
                                    style = look.item, padding = { left = 10, right = 10 },
                                    fill = page.first + i - 1 == selected and look.selected or nil, hover = look.hover,
                                    action = apps.launch(app.id),
                                    child = layout.row { gap = 10, children = {
                                        artwork,
                                        text.new { width = content_width - 48, text = app.name, text_align = "left", overflow = "ellipsis", color = look.ink },
                                    } },
                                }
                            end
                            return rows
                        end,
                    },
                },
            }
        end,
    }
end
