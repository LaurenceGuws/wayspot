local clipboard_view = require("views.clipboard")

-- To try capture and restore, set an existing, owner-only directory here.
local history_directory = nil

return {
    notifications = false,
    tray = false,
    clipboard = history_directory and { directory = history_directory } or nil,
    layer = clipboard_view(),
}
