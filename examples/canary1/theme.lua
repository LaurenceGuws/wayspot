-- This is ordinary profile Lua: shared values, not selectors or hidden defaults.
local layout = require("wattle.layout")
local box = require("wattle.box")
local text = require("wattle.text")
local field = require("wattle.field")

local palette = {
    surface = 0x121a29, pane = 0x111822, pane_heading = 0x1c2433,
    top_strip = 0x1a2537, seam = 0x303e56,
    title = 0x25334c, row = 0x1c273b, selected = 0x344d72,
    hover = 0x415d85, button = 0x223248, warning = 0x402b39, warning_hover = 0x573748,
    heading = 0xdce7fa, text = 0xe0eaf6, subheading = 0xcbdaec,
    muted = 0xa6b8ce, hint = 0xa1b0c3, gutter = 0x6b7e96, warning_text = 0xf2c4ce,
    shell_surface = 0x121623, shell_text = 0xd3deff, shell_tile = 0x252d40,
    shell_accent = 0x81e5c4, shell_active = 0x31537a, shell_action = 0x273151,
    shell_hover = 0x4c607e, shell_active_hover = 0x53769d, shell_accent_hover = 0xa6f0d8,
    bar_edge_light = 0x35415d, bar_edge_shadow = 0x0e121d,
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

local floating = {
    radius = 14, corner_style = rounded.corner_style,
    border = { width = 1, color = 0x394961 },
}

-- Apply the profile rim without hiding which Wayland role the caller chose.
local function floating_options(spec)
    if spec.radius == nil then spec.radius = floating.radius end
    if spec.corner_style == nil then spec.corner_style = floating.corner_style end
    if spec.border == nil then
        spec.border = { width = floating.border.width, color = floating.border.color }
    end
    return spec
end

local strip_padding, seam_height = 6, 1

local function chrome_body_top(header_height, body_gap)
    return 2 * strip_padding + header_height + seam_height + body_gap
end

-- A single surface, not three windows. The rim still belongs to its role.
local function chrome(spec)
    local gap = spec.body_gap or 3
    local top = chrome_body_top(spec.header.height, gap)
    return layout.column {
        width = spec.width, height = spec.height, fill = palette.surface,
        children = {
            layout.column {
                height = top - seam_height - gap, fill = palette.top_strip,
                padding = { top = strip_padding, bottom = strip_padding, left = space.inset, right = space.inset },
                children = { spec.header },
            },
            layout.row {
                height = seam_height, padding = { left = space.inset, right = space.inset },
                children = { box.new { grow = 1, height = seam_height, fill = palette.seam } },
            },
            box.new { height = gap },
            layout.column {
                grow = 1, padding = { left = space.inset, right = space.inset, bottom = space.inset },
                children = { spec.body },
            },
        },
    }
end

-- A soft wash on the top padding only. It cannot reach controls or hit targets.
local function satin(body, top_padding)
    if top_padding <= 1 then return body end
    local wash, room = {}, top_padding - 1
    for i, shade in ipairs({ 0x171f2e, 0x161e2d, 0x151d2c, 0x141c2b, 0x131b2a, palette.surface }) do
        if room == 0 then break end
        local height = math.min(room, i <= 3 and 1 or 2)
        wash[i] = text.new { height = height, fill = shade }
        room = room - height
    end
    return layout.overlay { base = body, y = 1, decoration = layout.column { children = wash } }
end

local function search_box(width, height, placeholder)
    local search = field.new {
        width = width, height = height, style = rounded, radius = 10, fill = palette.search_face,
        placeholder = placeholder, padding = space.horizontal, color = 0xf4eeff, selection_fill = 0x567bb1,
    }
    if width <= 20 then return search end
    return layout.overlay {
        width = width, height = height, x = 10, y = 1, base = search,
        decoration = text.new { width = width - 20, height = 1, fill = palette.search_lip },
    }
end

return {
    palette = palette,
    space = space,
    floating = floating,
    floating_options = floating_options,
    satin = satin,
    chrome = chrome,
    chrome_body_top = chrome_body_top,
    search_box = search_box,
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
