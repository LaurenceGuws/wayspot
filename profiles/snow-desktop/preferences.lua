-- Replace this file in a user-owned copy of the profile, not in the checkout.
-- Only enable portal services after routing them to Wayspot.
return {
    screenshot_portal = false,
    screenshot_regions = false,
    screencast = false,
    wallpaper = "./wallpapers", -- Profile directory, absolute override, or nil to disable.
    monospace_font = nil, -- Absolute path to a font file.
    clipboard = nil, -- { directory = "/absolute/owner-only/directory" }
}
