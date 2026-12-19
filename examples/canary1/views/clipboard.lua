local clipboard = require("wayspot.clipboard")
local button = require("wattle.button")
local keyboard = require("wattle.keyboard")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")

local function age(seconds)
    if seconds < 60 then return "just now" end
    if seconds < 3600 then return string.format("%dm ago", math.floor(seconds / 60)) end
    if seconds < 86400 then return string.format("%dh ago", math.floor(seconds / 3600)) end
    return string.format("%dd ago", math.floor(seconds / 86400))
end

local function label(entry)
    local kind = entry.image and "Image" or "Text"
    local size = entry.bytes < 1024 and string.format("%d B", entry.bytes)
        or string.format("%.1f KiB", entry.bytes / 1024)
    return string.format("%s%s   %s   %s", entry.pinned and "Pinned · " or "", kind, size, age(entry.age))
end

local function preview_line(line)
    if #line <= 120 then return line end
    local cut = 121
    while cut > 1 and string.byte(line, cut) & 0xc0 == 0x80 do cut = cut - 1 end
    return string.sub(line, 1, cut - 1) .. "…"
end

local function preview_pane(entry, width, height)
    local content, status
    if entry then content, status = clipboard.preview(entry) end
    local rows = {
        text.new {
            height = 30, text = "Preview", text_align = "left", fill = 0x1c2433,
            color = 0xcbdaec,
        },
        layout.row { height = 10, children = {} },
    }
    local body = {}
    if content == nil then
        local caption = ({
            pending = "Loading preview…",
            unavailable = "Preview unavailable",
            image = "No image preview",
        })[status] or "Select a copy"
        body[1] = text.new { height = 25, text = caption, text_align = "left", color = 0xa1b0c3 }
    else
        local limit = math.min(12, math.max(0, (height - 70) // 21))
        local lines, clipped = 0, status == "truncated"
        for line in string.gmatch(content .. "\n", "([^\n]*)\n") do
            if lines == limit then
                clipped = true
                break
            end
            lines = lines + 1
            clipped = clipped or #line > 120
            local columns = {
                text.new { width = 28, text = tostring(lines), text_align = "right", color = 0x6b7e96 },
            }
            if line ~= "" then
                columns[2] = text.new {
                    width = width - 60, text = preview_line(line), text_align = "left", color = 0xe0eaf6,
                }
            end
            body[#body + 1] = layout.row { height = 21, gap = 10, children = columns }
        end
        if clipped then
            body[#body + 1] = text.new { height = 24, text = "Preview shortened", text_align = "left", color = 0xa1b0c3 }
        end
    end
    rows[#rows + 1] = layout.row {
        height = height - 40,
        children = {
            layout.row { width = 10, children = {} },
            layout.column { width = width - 20, children = body },
        },
    }
    return layout.column { width = width, height = height, fill = 0x111822, radius = 9, children = rows }
end

return function()
    local selected, visible, last_handle = 1, {}, nil
    return layer.new {
        width = 648, height = 356,
        view = function()
            local entries, status = clipboard.list()
            local width, height = layer.size()
            local gap = 12
            local list_width = math.min(252, math.floor((width - gap) / 2))
            local header = ({
                loading = "Loading clipboard history…",
                unavailable = "Clipboard history unavailable",
                restoring = "Restoring to clipboard…",
                refused = "Restore refused · Esc to reopen",
            })[status]
            visible = entries or {}
            if #visible == 0 and not header then header = "Clipboard history is empty" end
            if visible[1] and visible[1].handle ~= last_handle then
                last_handle, selected = visible[1].handle, 1
            end
            local rows = {
                text.new { height = 34, text = header or "Clipboard history", text_align = "left", fill = 0x25334c, color = 0xdce7fa, radius = 7 },
            }
            local count = math.min(#visible, math.max(0, math.floor((height - 42) / 36)))
            for i = count + 1, #visible do visible[i] = nil end
            for i, entry in ipairs(visible) do
                local row = { height = 32, text = label(entry), text_align = "left", fill = i == selected and 0x344d72 or 0x1c273b, color = 0xdce7fa, radius = 6 }
                if status == "ready" or status == "refused" then
                    row.action = clipboard.restore(entry)
                    row.hover = 0x415d85
                    rows[#rows + 1] = button.new(row)
                else
                    rows[#rows + 1] = text.new(row)
                end
            end
            return layout.row {
                width = width, height = height, gap = gap, fill = 0x121a29, children = {
                    layout.column { width = list_width, height = height, gap = 4, children = rows },
                    preview_pane(visible[selected], width - list_width - gap, height),
                },
            }
        end,
        on_key = function(key)
            if key.pressed or key.control or key.alt or key.logo then return end
            if key.name == "Escape" then return keyboard.leave() end
            if #visible == 0 then return end
            if key.name == "Down" and selected < #visible then
                selected = selected + 1
                return true
            elseif key.name == "Up" and selected > 1 then
                selected = selected - 1
                return true
            elseif key.name == "Return" and visible[selected] then
                return clipboard.restore(visible[selected])
            end
        end,
    }
end
