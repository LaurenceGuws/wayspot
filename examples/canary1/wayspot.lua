local taskbar = require("views.taskbar")
local apps = require("views.apps")
local clipboard = require("views.clipboard")
local notification = require("views.notification")

-- Set an absolute path to an existing owner-only directory to opt in.
local history_directory = nil

return {
    notifications = true,
    notification_banner = notification,
    tray = true,
    tray_item = "apps",
    clipboard = history_directory and { directory = history_directory } or nil,
    layers = taskbar.layers,
    surfaces = {
        apps = apps(),
        clipboard = clipboard(),
    },
}
