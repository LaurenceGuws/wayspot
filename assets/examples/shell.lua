-- Trusted local Wayspot startup configuration. No host I/O is exposed to Lua.
local picker = (function()
return Picker {
    id = 1, width = 720, height = 520,
    padding = 8, padding_y = 8, gap = 8, color = 0x121218,
    children = {
        Toolbar { id = 2, width = 704, height = 30, color = 0x1d212b },
        Query { id = 3, width = 704, height = 36, color = 0 },
        Row {
            id = 4, width = 704, height = 420, padding = 0, gap = 4, color = 0,
            children = {
                Results { id = 5, width = 696, height = 420, color = 0 },
                Scrollbar { id = 6, width = 4, height = 420, color = 0x262c34, foreground = 0x687688 },
            },
        },
    },
}
end)()
local notification = (function()
return Banner {
    id = 1, width = 420, height = 120,
    padding = 16, padding_y = 12, gap = 6, color = 0x121218,
    children = {
        Label {
            id = 2, width = 388, height = 24, color = 0x121218,
            foreground = 0xebebf0, inset_x = 0, inset_y = 2,
            bind = "notification_summary",
        },
        Label {
            id = 3, width = 388, height = 60, color = 0x121218,
            foreground = 0xbec0ca, inset_x = 0, inset_y = 2, wrap = 1,
            bind = "notification_body",
        },
    },
}
end)()

return Shell {
    panels = {
        Panel {
            id = 1, output = "*", width = 440, height = 48,
            color = 0x121218, padding = 8, gap = 8,
            children = {
                Clock { id = 2, width = 230, height = 32, color = 0x1d212b },
                Button {
                    id = 3, width = 160, height = 32,
                    color = 0x315070, text = "Applications", action = "picker",
                },
            },
        },
    },
    picker = picker,
    notification = notification,
}
