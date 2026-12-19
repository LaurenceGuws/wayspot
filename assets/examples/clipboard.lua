local clipboard = require("wayspot.clipboard")
local button = require("wattle.button")
local keyboard = require("wattle.keyboard")
local layer = require("wattle.layer")
local layout = require("wattle.layout")
local popup = require("wattle.popup")
local text = require("wattle.text")

local selected = 1
local visible = {}
local last_handle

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

return {
    notifications = false,
    tray = false,
    clipboard = { directory = "/absolute/path/to/private-history" },
    layer = layer.new {
        edge = "bottom", width = 120, height = 38, margin = 12, reserve = false,
        view = function()
            return button.new {
                text = "Clipboard", fill = popup.visible() and 0x314767 or 0x202c42,
                color = 0xdce7fa, hover = 0x3d5376, radius = 9, action = popup.toggle(),
            }
        end,
        popup = popup.new {
            width = 360, height = 356,
            view = function()
                local entries, status = clipboard.list()
                local width, height = layer.size()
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
                return layout.column {
                    width = width, height = height, gap = 4, fill = 0x121a29, children = rows,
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
        },
    },
}
