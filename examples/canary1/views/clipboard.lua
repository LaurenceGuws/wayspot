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
    if #line <= 52 then return line end
    local cut = 53
    while cut > 1 and string.byte(line, cut) & 0xc0 == 0x80 do cut = cut - 1 end
    return string.sub(line, 1, cut - 1) .. "…"
end

local function preview_rows(entry, height)
    local content, status
    if entry then content, status = clipboard.preview(entry) end
    local rows = {
        text.new {
            height = 34, text = "Text preview", fill = 0x25334c,
            color = 0xdce7fa, radius = 7,
        },
    }
    if content == nil then
        local caption = ({
            pending = "Loading preview…",
            unavailable = "Preview unavailable",
            image = "Image preview isn’t enabled",
        })[status] or "Select a copy"
        rows[#rows + 1] = text.new { height = 28, text = caption, color = 0xb3c2d6 }
        return rows
    end

    local limit = math.min(8, math.max(0, (height - 68) // 28))
    local lines, clipped = 0, status == "truncated"
    for line in string.gmatch(content .. "\n", "([^\n]*)\n") do
        if lines == limit then
            clipped = true
            break
        end
        lines = lines + 1
        if line == "" then
            rows[#rows + 1] = layout.row { height = 24, children = {} }
        else
            rows[#rows + 1] = text.new {
                height = 24, text = preview_line(line), fill = 0x212c42, color = 0xf0f4fc, radius = 4,
            }
        end
    end
    if clipped then rows[#rows + 1] = text.new { height = 24, text = "Preview shortened", color = 0xb3c2d6 } end
    return rows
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
                text.new { height = 38, text = header or "Clipboard history   ↑↓ / Enter / Esc", fill = 0x25334c, color = 0xdce7fa, radius = 7 },
            }
            local count = math.min(#visible, math.max(0, math.floor((height - 42) / 36)))
            for i = count + 1, #visible do visible[i] = nil end
            for i, entry in ipairs(visible) do
                local row = { height = 32, text = label(entry), fill = i == selected and 0x344d72 or 0x1c273b, color = 0xdce7fa, radius = 6 }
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
                    layout.column {
                        width = width - list_width - gap, height = height, gap = 4,
                        children = preview_rows(visible[selected], height),
                    },
                },
            }
        end,
        on_key = function(key)
            if key.pressed or key.control or key.alt or key.logo then return end
            if key.name == "Escape" then return keyboard.leave() end
            if #visible == 0 then return end
            if key.name == "Down" then
                selected = math.min(selected + 1, #visible)
                return true
            elseif key.name == "Up" then
                selected = math.max(selected - 1, 1)
                return true
            elseif key.name == "Return" and visible[selected] then
                return clipboard.restore(visible[selected])
            end
        end,
    }
end
