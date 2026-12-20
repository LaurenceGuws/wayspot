-- This is ordinary profile Lua: shared values, not selectors or hidden defaults.
local layout = require("wattle.layout")
local text = require("wattle.text")
local palette = {
    surface = 0x121a29, pane = 0x111822, pane_heading = 0x1c2433,
    title = 0x25334c, row = 0x1c273b, selected = 0x344d72,
    hover = 0x415d85, button = 0x223248, warning = 0x402b39, warning_hover = 0x573748,
    heading = 0xdce7fa, text = 0xe0eaf6, subheading = 0xcbdaec,
    muted = 0xa6b8ce, hint = 0xa1b0c3, gutter = 0x6b7e96, warning_text = 0xf2c4ce,
    shell_surface = 0x121623, shell_text = 0xd3deff, shell_tile = 0x252d40,
    shell_accent = 0x81e5c4, shell_active = 0x31537a, shell_action = 0x273151,
    shell_hover = 0x4c607e, shell_active_hover = 0x53769d, shell_accent_hover = 0xa6f0d8,
    bar_edge_light = 0x35415d, bar_edge_shadow = 0x0e121d,
    list_edge_light = 0x465671, list_edge_side = 0x303b51, list_edge_shadow = 0x222c3f,
    launcher_hover = 0x536788,
    search_face = 0x222f48, search_lip = 0x182236,
    shell_window_active = 0xadc7fa, shell_window_active_hover = 0xc9dcff,
    workspace = {
        empty = { fill = 0x1e2639, hover = 0x41516d },
        occupied = { fill = 0x333d57, hover = 0x516788, live = 0x788fb8, retained = 0x5b7095 },
        active = { fill = 0xf0bd8b, hover = 0xffd7a6, tile = 0xffebc5, text = 0x251a16 },
        selected = { fill = 0x81e5c4, hover = 0xa6f0d8, tile = 0xc1f8e7, text = 0x251a16 },
    },
}
local space = {
    inset = 12, pane_gap = 12, gap = 8, rows = 4, compact_inset = 8,
    -- One logical pixel per 360 logical rows, bounded to keep the bar tucked in.
    bar_gap = function(height)
        return math.max(2, math.min(5, ((height or 1080) + 180) // 360))
    end,
    horizontal = { left = 10, right = 10 }, compact_horizontal = { left = 8, right = 8 },
}

-- Radii belong to each control; this profile only supplies the corner shape.
local rounded = { corner_style = "continuous" }
local function with_corners(style)
    style.corner_style = style.corner_style or rounded.corner_style
    return style
end

-- Paint a passive hairline around a list without moving its layout or hit
-- targets. The surface's continuous mask clips the lines at the corners.
local function list_frame(body, width, height)
    if width < 3 or height < 3 then return body end
    return layout.overlay {
        width = width, height = height, base = body,
        decoration = layout.column { children = {
            text.new { height = 1, fill = palette.list_edge_light },
            layout.row { height = height - 2, children = {
                text.new { width = 1, fill = palette.list_edge_side },
                layout.row { width = width - 2, children = {} },
                text.new { width = 1, fill = palette.list_edge_side },
            } },
            text.new { height = 1, fill = palette.list_edge_shadow },
        } },
    }
end

return {
    palette = palette,
    space = space,
    list_frame = list_frame,
    -- Optional absolute path to the profile's monospace face (for example Iosevka).
    -- With no override, the packaged no-ligature face keeps this example portable.
    monospace_font = nil,
    styles = {
        rounded = rounded,
        shell_chip = with_corners({ radius = 8 }),
        shell_pill = with_corners({ radius = 14, color = palette.shell_text }),
        menu_caption = { text_align = "left", overflow = "ellipsis", padding = space.compact_horizontal },
        surface = { fill = palette.surface, padding = space.inset },
        title = with_corners({ padding = space.horizontal, text_align = "left", radius = 7, fill = palette.title, color = palette.heading }),
        pane = with_corners({ fill = palette.pane, radius = 9 }),
        pane_heading = { padding = space.horizontal, fill = palette.pane_heading, color = palette.subheading, text_align = "left" },
        row = with_corners({ padding = { left = space.horizontal.left, right = space.horizontal.right, top = 1, bottom = 1 }, fill = palette.row, hover = palette.hover, radius = 6 }),
        label = { padding = 0, text_align = "left", color = palette.text },
        metadata = { padding = 0, text_align = "left", color = palette.muted },
        code = { font = "monospace", color = palette.text, padding = space.inset },
        gutter = { padding = 0, color = palette.gutter, text_align = "right" },
        code_line = { padding = 0, text_align = "left" },
        hint = { padding = 0, font = "ui", text_align = "left", color = palette.hint },
        copy = with_corners({ padding = 0, radius = 6, fill = palette.selected, hover = palette.hover, color = palette.text }),
        button = with_corners({ padding = 0, radius = 6, fill = palette.button, hover = palette.selected, color = palette.text }),
        warning_button = with_corners({ padding = 0, radius = 6, fill = palette.warning, hover = palette.warning_hover, color = palette.warning_text }),
    },
}
