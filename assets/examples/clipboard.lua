local clipboard_view = require("views.clipboard")

return {
    notifications = false,
    tray = false,
    clipboard = { directory = "/absolute/path/to/private-history" },
    layer = clipboard_view(),
}
