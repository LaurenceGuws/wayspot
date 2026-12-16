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
