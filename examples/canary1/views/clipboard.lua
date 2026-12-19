local clipboard = require("wayspot.clipboard")
local button = require("wattle.button")
local field = require("wattle.field")
local keyboard = require("wattle.keyboard")
local image = require("wattle.image")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local text = require("wattle.text")
local scroll_thumb = require("views.scroll_thumb")

local theme = require("theme")
local palette, space, style = theme.palette, theme.space, theme.styles

local title_height, row_height = 34, 42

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

local function history_row(entry, selected, interactive)
    local caption = entry.excerpt
    if entry.image then
        caption = "Image"
    elseif not caption or caption == "" then
        caption = "Text without an excerpt"
    end
    local fill = selected and palette.selected or nil
    local line_height = (row_height - style.row.padding.top - style.row.padding.bottom) // 2
    local children = {
        text.new {
            height = line_height, style = style.label,
            text = caption, overflow = "ellipsis",
        },
        text.new { height = line_height, style = style.metadata, text = metadata(entry) },
    }
    if interactive then
        return button.new {
            height = row_height, style = style.row, fill = fill,
            action = clipboard.restore(entry), child = layout.column { children = children },
        }
    end
    return layout.column { height = row_height, style = style.row, fill = fill, children = children }
end

local function pin_action(entry)
    return (entry.pinned and clipboard.unpin or clipboard.pin)(entry)
end

local function history_actions(entry, width)
    local hints = not entry.editable and width >= 264
    local pin = entry.pinned and "Unpin" or "Pin"
    local actions = {
        button.new {
            grow = 1, style = style.copy,
            text = hints and "Copy  [Enter]" or "Copy", action = clipboard.restore(entry),
        },
        button.new {
            grow = 1, style = style.button,
            text = hints and pin .. "  [P]" or pin, action = pin_action(entry),
        },
        button.new {
            grow = 1, style = style.warning_button,
            text = hints and "Remove  [Del]" or width >= 188 and "Remove" or "Del",
            action = clipboard.remove(entry),
        },
    }
    if entry.editable then
        actions[#actions + 1] = button.new {
            grow = 1, style = style.button,
            text = width >= 340 and "Edit  [E]" or "Edit", action = clipboard.edit(entry),
        }
    end
    return layout.row { width = width, height = 36, gap = space.gap, children = actions }
end

local function draft_pane(width, height, status)
    local draft, notice = clipboard.draft()
    local message = ({
        limit = "Text limit: 4 KiB", empty = "Start typing before saving",
        full = "History is full · draft kept", changed = "Original changed · draft kept",
        refused = "Save refused · draft kept",
    })[notice] or ({
        draft_loading = "Opening original text…",
        draft_saving = "Saving a new history entry…",
        draft_unconfirmed = "Save not confirmed · Cancel to check history",
    })[status] or "Edit clipboard text"
    local rows = {}
    if draft then
        for _, line in ipairs(draft.lines) do
            rows[#rows + 1] = layout.row {
                height = 21, gap = space.gap, fill = line.active and palette.selected or nil,
                children = {
                    text.new { width = 32, style = style.gutter, text = tostring(line.number) },
                    button.new {
                        -- A blank row still has a caret target, not a caption.
                        style = style.code_line,
                        text = line.text ~= "" and line.text or nil,
                        selection_fill = palette.selected,
                        action = clipboard.place_caret(line),
                    },
                },
            }
        end
    end
    local footer = {}
    if draft and status ~= "draft_saving" then
        footer[1] = button.new {
            width = 156, style = style.button, text = "Cancel  [Esc]", action = clipboard.cancel_edit(),
        }
        if status == "draft_ready" then
            footer[2] = button.new {
                grow = 1, style = style.copy, text = "Save as new  [Ctrl+S]", action = clipboard.save_as_new(),
            }
        end
    end
    return layout.column {
        width = width, height = height, style = style.surface, gap = space.gap, children = {
            text.new { height = title_height, style = style.title, text = message, overflow = "ellipsis" },
            layout.column { grow = 1, style = style.code, children = rows },
            layout.row { height = 36, gap = space.gap, children = footer },
        },
    }
end

local function preview_pane(entry, height)
    local content, status
    if entry then content, status = clipboard.preview(entry) end
    local heading = text.new {
        height = title_height, style = style.pane_heading, text = "Preview",
    }
    local body_height = height - title_height
    local line_height, footer_height = 21, 24
    local body = {}
    if status == "image" then
        local available = body_height - 2 * space.inset
        if available >= line_height + footer_height then
            body[1] = image.new { height = available - footer_height, source = content }
            body[2] = text.new { height = footer_height, style = style.hint,
                text = string.format("%d × %d px", content.width, content.height),
            }
        end
    elseif content == nil then
        local caption = ({
            pending = "Loading preview…",
            unavailable = entry and entry.image and "Image preview unavailable" or "Preview unavailable",
        })[status] or "Select a copy"
        body[1] = text.new { height = line_height, style = style.hint, text = caption }
    else
        local limit = math.min(12, math.max(0, (body_height - 2 * space.inset - footer_height) // line_height))
        local lines, clipped = 0, status == "truncated"
        for line in string.gmatch(content .. "\n", "([^\n]*)\n") do
            if lines == limit then
                clipped = true
                break
            end
            lines = lines + 1
            clipped = clipped or #line > 120
            local columns = {
                text.new { width = 28, style = style.gutter, text = tostring(lines) },
            }
            if line ~= "" then
                columns[2] = text.new {
                    style = style.code_line, text = shorten(line, 120),
                }
            end
            body[#body + 1] = layout.row { height = line_height, gap = space.gap, children = columns }
        end
        if clipped then
            body[#body + 1] = text.new { height = footer_height, style = style.hint, text = "Preview shortened" }
        end
    end
    return layout.column {
        height = height, style = style.pane,
        children = {
            heading,
            layout.column { height = body_height, style = style.code, children = body },
        },
    }
end

return function()
    local selected, first, slots, total = 1, 1, 0, 0
    local entries, window_first, last_slots = {}, 1, 0
    local session, generation, previous_query
    local searching, wheel_remainder = false, 0

    local function entry_at(index)
        return entries[index - window_first + 1]
    end

    local function fit_view()
        local requested = math.max(selected - slots + 1, math.min(first, selected))
        local start, count = layout.row_range(total, slots, requested)
        first = start
        selected = math.max(first, math.min(selected, first + math.max(1, count) - 1))
        return count
    end

    local function history_scroll(delta)
        if slots == 0 or total <= slots then return false end
        local units_per_row = 15
        if wheel_remainder * delta < 0 then wheel_remainder = 0 end
        local distance = wheel_remainder + delta
        local steps = (distance < 0 and -1 or 1) * math.floor(math.abs(distance) / units_per_row)
        local next_first, count = layout.row_range(total, slots, first + steps)
        wheel_remainder = next_first == first + steps and distance - steps * units_per_row or 0
        if next_first == first then return false end
        first = next_first
        selected = math.max(first, math.min(selected, first + count - 1))
        return true
    end

    return layer.new {
        width = 684, height = 426, monospace_font = theme.monospace_font, key_repeat = "text",
        on_scroll = history_scroll,
        view = function()
            local width, height = layer.size()
            local inner_w, inner_h = width - 2 * space.inset, height - 2 * space.inset
            if inner_w < 180 or inner_h < 96 then
                slots = 0
                return text.new { fill = palette.surface, text = "Clipboard needs more room" }
            end
            local query = searching and field.text() or ""
            if query ~= previous_query then
                previous_query, selected, first, total, wheel_remainder = query, 1, 1, 0, 0
            end
            local list_height = inner_h - (title_height + space.rows) * (searching and 2 or 1)
            slots = layout.row_capacity(list_height, row_height, space.rows)
            if slots > 0 and last_slots > 0 and slots ~= last_slots then
                first = math.max(1, selected - slots + 1)
            end
            last_slots = slots
            local rows_in_window, status, preferred, window = clipboard.list(query, first, slots)
            if window and (session ~= window.session or window.reset and generation ~= window.generation) then
                session = window.session
                selected = window.first + (preferred or 1) - 1
                first, wheel_remainder = 1, 0
                total = window.total
                fit_view()
                rows_in_window, status, preferred, window = clipboard.list(query, first, slots)
            end
            if window then
                generation, window_first, total = window.generation, window.first, window.total
                fit_view()
            end
            entries = rows_in_window or {}
            if status == "draft_loading" or status == "draft_ready" or status == "draft_saving" or status == "draft_unconfirmed" then
                slots = 0
                return draft_pane(width, height, status)
            end
            local list_width = math.min(272, (inner_w - space.pane_gap) // 2)
            local header = ({
                loading = query ~= "" and "Searching…" or "Loading clipboard history…",
                unavailable = "Clipboard history unavailable",
                restoring = "Restoring to clipboard…",
                refused = "Restore refused · Esc to reopen",
                updating = "Updating history…",
                edit_refused = "Change not confirmed · reopen",
                draft_saved = "Saved as new · clipboard unchanged",
                draft_unchanged = "No changes to save",
                draft_unavailable = "This copy cannot be edited",

            })[status]
            if total == 0 and not header then
                header = query ~= "" and "No matching clips" or "Clipboard history is empty"
            end
            local refused = status == "edit_refused" or status == "refused"
            local heading = text.new {
                height = title_height, style = style.title, text = header or "Clipboard history  ·  / Search",
                fill = refused and palette.warning or nil, color = refused and palette.warning_text or nil,
                overflow = "ellipsis",
            }
            local search_field = searching and field.new {
                height = title_height, style = style.title, fill = palette.selected,
                placeholder = "Search copied text…", selection_fill = palette.hover,
            } or nil
            local interactive = status == "ready" or status == "refused" or status == "edit_refused"
                or status == "draft_saved" or status == "draft_unchanged" or status == "draft_unavailable"
            local rows = scroll_thumb(layout.rows {
                height = list_height, row_height = row_height, gap = space.rows,
                children = function(capacity)
                    local start, count = layout.row_range(total, capacity, first)
                    local visible = {}
                    for i = start, start + count - 1 do
                        local entry = entry_at(i)
                        if entry then visible[#visible + 1] = history_row(entry, i == selected, interactive) end
                    end
                    return visible
                end,
            }, list_width, list_height, #entries > 0 and total or 0, slots, first)
            local right_width = inner_w - list_width - space.pane_gap
            local entry = slots > 0 and entry_at(selected) or nil
            local actions = entry and interactive and inner_h >= 154 and right_width >= 150
            local right = { preview_pane(entry, actions and inner_h - 36 - space.gap or inner_h) }
            if actions then right[2] = history_actions(entry, right_width) end
            return layout.row {
                width = width, height = height, style = style.surface, gap = space.pane_gap, children = {
                    layout.column { width = list_width, gap = space.rows, children = search_field and { search_field, heading, rows } or { heading, rows } },
                    layout.column { grow = 1, gap = space.gap, children = right },
                },
            }
        end,
        on_key = function(key)
            if key.alt or key.logo then return end
            if key.control then
                if not key.pressed and (key.name == "f" or key.name == "F") then
                    searching = true
                    return true
                end
                return
            end
            if not searching and key.pressed and key.name == "slash" then
                searching = true
                return true
            end
            if searching and key.name == "Escape" and not key.pressed then
                searching, selected, first = false, 1, 1
                return field.clear()
            end
            if key.name == "Up" or key.name == "Down" then
                if not key.pressed or slots == 0 then return end
                local next_row = selected + (key.name == "Down" and 1 or -1)
                if next_row < 1 or next_row > total then return end
                selected = next_row
                fit_view()
                return true
            end
            if key.pressed then return end
            if key.name == "Escape" then return keyboard.leave() end
            local entry = entry_at(selected)
            if slots == 0 or not entry then return end
            if key.name == "Return" then
                return clipboard.restore(entry)
            elseif searching then
                return
            elseif key.name == "p" or key.name == "P" then
                return pin_action(entry)
            elseif key.name == "Delete" then
                return clipboard.remove(entry)
            elseif (key.name == "e" or key.name == "E") and entry.editable then
                return clipboard.edit(entry)
            end
        end,
    }
end
