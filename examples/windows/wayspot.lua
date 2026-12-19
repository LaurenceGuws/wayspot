-- Bottom taskbar and an anchored Apps launcher. Enable the optional services
-- below if this resident should own them in your session.
local taskbar = require("wayspot.taskbar")

return {
    notifications = false,
    tray = false,
    layers = taskbar.layers,
}
