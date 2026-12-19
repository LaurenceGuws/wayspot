-- A normal resident config. The item order is the left-to-right layout.
return {
    notifications = false,
    tray = false,
    panel = {
        edge = "bottom",
        width = 924,
        height = 52,
        margin = 8,
        reserve = true,
        padding = 9,
        gap = 7,
        radius = 12,
        background = 0x121623,
        border = 0x35415d,
        items = {
            { label = "WAYSPOT", width = 108, fill = 0x273151, text = 0xd3deff },
            { bind = "workspaces", width = 36, limit = 6, fill = 0x1e2639,
              occupied = 0x333d57, active = 0xf0bd8b, active_text = 0x251a16 },
            { bind = "windows", align = "center", width = 164, limit = 3, fill = 0x202a3e,
              active = 0xadc7fa, active_text = 0x18233b },
            { label = "SNOWMAN", align = "end", width = 108, fill = 0x232d3f, text = 0x9db7cc },
        },
    },
}
