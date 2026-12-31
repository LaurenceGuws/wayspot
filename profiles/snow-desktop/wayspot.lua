local taskbar = require("views.taskbar")
local apps = require("views.apps")
local clipboard = require("views.clipboard")
local notification = require("views.notification")
local screenshot = require("views.screenshot")
local screenshot_region = require("views.screenshot_region")
local screenshot_preview = require("views.screenshot_preview")
local capture = require("views.capture")
local workbench = require("views.workbench")
local settings = require("views.settings")

local preferences = require("preferences")
local screenshot_portal = preferences.screenshot_portal
local screenshot_regions = preferences.screenshot_regions
require("theme").monospace_font = preferences.monospace_font

return {
    notifications = true,
    recording = true,
    notification_banner = notification,
    tray = true,
    tray_item = "apps",
    portal = screenshot_portal and "screenshot" or nil,
    screenshot_region = screenshot_portal and screenshot_regions and "shot-region" or nil,
    screenshot_preview = screenshot_portal and "shot-preview" or nil,
    clipboard = preferences.clipboard,
    wallpaper = preferences.wallpaper,
    screencast = preferences.screencast,
    layers = taskbar.layers,
    surfaces = {
        apps = apps(),
        capture = capture(),
        clipboard = clipboard(),
        screenshot = screenshot(),
        ["shot-region"] = screenshot_portal and screenshot_regions and screenshot_region() or nil,
        ["shot-preview"] = screenshot_portal and screenshot_preview() or nil,
        workbench = workbench(),
        settings = settings(),
    },
}
