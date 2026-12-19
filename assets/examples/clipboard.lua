return Shell {
    -- Logical size, left column width, and palette. Clipboard content and
    -- restore actions stay in the native resident, never in this Lua file.
    clipboard = Clipboard {
        width = 840, height = 440, list_width = 300,
        background = 0x121218, pane = 0x1d212b, selected = 0x315070,
    },
}
