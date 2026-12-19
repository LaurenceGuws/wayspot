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

local function metadata(entry)
    local size = entry.bytes < 1024 and string.format("%d B", entry.bytes)
        or string.format("%.1f KiB", entry.bytes / 1024)
    return string.format("%s%s  ·  %s", entry.pinned and "Pinned  ·  " or "", size, age(entry.age))
end

local function shorten(line, limit)
    if #line <= limit then return line end
    local cut = limit + 1
    while cut > 1 and string.byte(line, cut) & 0xc0 == 0x80 do cut = cut - 1 end
    return string.sub(line, 1, cut - 1) .. "…"
end

local function history_row(entry, width, selected, interactive)
    local caption = entry.excerpt
    if entry.image then
        caption = "Image"
    elseif not caption or caption == "" then
        caption = "Text without an excerpt"
    end
    local fill = selected and 0x344d72 or 0x1c273b
    local content = layout.column {
        width = width - 12, height = 38,
        children = {
            text.new { height = 19, text = shorten(caption, math.max(4, (width - 28) // 8)), text_align = "left", color = 0xe0eaf6 },
            text.new { height = 19, text = metadata(entry), text_align = "left", color = 0xa6b8ce },
        },
    }
    if interactive then
        return button.new {
            height = 38, fill = fill, hover = 0x415d85, radius = 6,
            action = clipboard.restore(entry), child = content,
        }
    end
    return layout.row {
        height = 38, fill = fill, radius = 6,
        children = { layout.row { width = 6, children = {} }, content },
    }
end

local function pin_action(entry)
    return (entry.pinned and clipboard.unpin or clipboard.pin)(entry)
end

local function history_actions(entry, width)
    local hints = width >= 264
    local pin = entry.pinned and "Unpin" or "Pin"
    return layout.row {
        width = width, height = 36, gap = 8,
        children = {
            button.new {
                width = (width - 16) // 3, text = hints and "Copy  [Enter]" or "Copy", radius = 6,
                fill = 0x344d72, hover = 0x415d85, color = 0xe0eaf6, action = clipboard.restore(entry),
            },
            button.new {
                width = (width - 16) // 3, text = hints and pin .. "  [P]" or pin,
                radius = 6, fill = 0x223248, hover = 0x344d72, color = 0xe0eaf6, action = pin_action(entry),
            },
            button.new {
                text = hints and "Remove  [Del]" or "Remove", radius = 6, fill = 0x402b39, hover = 0x573748,
                color = 0xf2c4ce, action = clipboard.remove(entry),
            },
        },
    }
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
                    width = width - 60, text = shorten(line, 120), text_align = "left", color = 0xe0eaf6,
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
        width = 684, height = 390,
        view = function()
            local entries, status, preferred = clipboard.list()
            local width, height = layer.size()
            local gap = 12
            local list_width = math.min(272, math.floor((width - gap) / 2))
            local header = ({
                loading = "Loading clipboard history…",
                unavailable = "Clipboard history unavailable",
                restoring = "Restoring to clipboard…",
                refused = "Restore refused · Esc to reopen",
                updating = "Updating history…",
                edit_refused = "Change not confirmed · reopen",
            })[status]
            visible = entries or {}
            if #visible == 0 and not header then header = "Clipboard history is empty" end
            if visible[1] and visible[1].handle ~= last_handle then
                last_handle, selected = visible[1].handle, preferred or 1
            end
            local refused = status == "edit_refused" or status == "refused"
            local rows = {
                text.new {
                    height = 34, text = header or "Clipboard history", text_align = "left", radius = 7,
                    fill = refused and 0x402b39 or 0x25334c, color = refused and 0xf2c4ce or 0xdce7fa,
                },
            }
            local count = math.min(#visible, math.max(0, math.floor((height - 42) / 42)))
            selected = math.max(1, math.min(selected, count))
            for i = count + 1, #visible do visible[i] = nil end
            local interactive = status == "ready" or status == "refused" or status == "edit_refused"
            for i, entry in ipairs(visible) do
                rows[#rows + 1] = history_row(entry, list_width, i == selected, interactive)
            end
            local right_width = width - list_width - gap
            local entry = visible[selected]
            local actions = entry and interactive and height >= 130 and right_width >= 150
            local right = { preview_pane(entry, right_width, actions and height - 44 or height) }
            if actions then right[2] = history_actions(entry, right_width) end
            return layout.row {
                width = width, height = height, gap = gap, fill = 0x121a29, children = {
                    layout.column { width = list_width, height = height, gap = 4, children = rows },
                    layout.column { width = right_width, height = height, gap = 8, children = right },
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
            elseif key.name == "Return" then
                return clipboard.restore(visible[selected])
            elseif key.name == "p" or key.name == "P" then
                return pin_action(visible[selected])
            elseif key.name == "Delete" then
                return clipboard.remove(visible[selected])
            end
        end,
    }
end
