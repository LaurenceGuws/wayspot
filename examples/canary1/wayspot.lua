local taskbar = require("views.taskbar")
local apps = require("views.apps")
local clipboard = require("views.clipboard")
local notification = require("views.notification")
local screenshot = require("views.screenshot")
local screenshot_region = require("views.screenshot_region")
local screenshot_preview = require("views.screenshot_preview")
local capture = require("views.capture")
local workbench = require("views.workbench")

-- Set an absolute path to an existing owner-only directory to opt in.
local history_directory = nil
-- Opt in only when this session routes Screenshot to Wayspot.
local screenshot_portal = false
-- Enable only with Snowman's output crop command installed.
local screenshot_regions = false

return {
    notifications = true,
    recording = true,
    notification_banner = notification,
    tray = true,
    tray_item = "apps",
    portal = screenshot_portal and "screenshot" or nil,
    screenshot_region = screenshot_portal and screenshot_regions and "shot-region" or nil,
    screenshot_preview = screenshot_portal and "shot-preview" or nil,
    clipboard = history_directory and { directory = history_directory } or nil,
    layers = taskbar.layers,
    surfaces = {
        apps = apps(),
        capture = capture(),
        clipboard = clipboard(),
        screenshot = screenshot(),
        ["shot-region"] = screenshot_portal and screenshot_regions and screenshot_region() or nil,
        ["shot-preview"] = screenshot_portal and screenshot_preview() or nil,
        workbench = workbench(),
    },
}
