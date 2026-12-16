return Picker {
    id = 1, width = 720, height = 520,
    padding = 4, padding_y = 0, gap = 8, color = 0x243040,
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
