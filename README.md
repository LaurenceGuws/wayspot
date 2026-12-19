# Wayspot

Your wayland swiss army knife.

## Build

Use Zig 0.17.0 with the development headers and libraries for D-Bus, SQLite,
and libcanberra. The check also uses `zig-audit` on your PATH.

```sh
zig build check install
./zig-out/bin/wayspot --help
```

Lua is pinned through `lua-mod`. The default, `-Dlua-link=auto`, uses compatible
system Lua when available and the bundled source otherwise. Use
`-Dlua-link=bundled` to select the bundled source explicitly.

## Commands

The examples below assume `wayspot` is on your PATH. From the checkout, use
`./zig-out/bin/wayspot` instead.

```sh
wayspot apps terminal           # Search installed applications
wayspot org.gnome.Nautilus.desktop  # Launch an exact desktop ID, if installed
wayspot resident                # Start the configured services in the foreground
wayspot resident status         # Inspect the resident for this Wayland session
wayspot popup toggle            # Toggle the mounted Lua popup
wayspot notifications history   # Print retained notifications
wayspot wallpaper rotate        # Ask the running wallpaper service to rotate
wayspot help clipboard watch    # Show capture options
```

Use the resident or run `notifications`, `tray`, or `wallpaper DIRECTORY`
individually. Don't start a second owner for a service already running in the
same session.

## Resident configuration

Create `${XDG_CONFIG_HOME:-$HOME/.config}/wayspot/resident.lua`:

```lua
return {
    notifications = true,
    tray = true,
    wallpaper = nil,
    clipboard = nil,
}
```

In a Snowman session, `snowman.lua` in that directory takes precedence.
Existing `snowman.json` and `resident.json` still work when there is no Lua
file for the same profile. Use `wayspot resident /path/to/config.lua` to
override discovery. A broken config is an error, not a reason to try another
one.

The config runs once at startup and returns a table with known keys.
Lua has a restricted base library plus `string`, `table`, and `math`.
There is no general filesystem or process API. Set `wallpaper` to an absolute image directory
to enable it; omit it or use `nil` to leave it off. The old JSON-only
`picker` and `shell` keys do not enable a UI.

### Split a profile into components

Keep one entrypoint, `resident.lua` or `snowman.lua`. For example:

```text
~/.config/wayspot/
├── snowman.lua
└── myBeautifulComponents/
    └── clipboard.lua
```

From that profile, `require("myBeautifulComponents.clipboard")` loads the exact
relative `myBeautifulComponents/clipboard.lua` file and caches its return
value. There is no directory scan, `init.lua` convention, or search path.
Load modules at startup and keep their values in locals for your callbacks.
Built-in `wayspot.*`, `wattle.*`, and `snowman.*` cannot be shadowed. Local
modules must be ordinary files inside the profile directory, without
symlinks in the module path. The resident configures its services once.

### Wallpaper per output

Use the output names reported by the compositor. An exact match pins a PNG or
JPEG on that output. `cover` (the default) crops to fill without distortion;
`stretch` scales the whole image to the output. The optional directory still
rotates on outputs without a pinned image. Without it, unmatched outputs are
left alone and rotation is disabled.

```lua
return {
    wallpaper = {
        directory = "/home/me/Pictures/wallpapers",
        outputs = {
            ["DP-1"] = { image = "/home/me/Pictures/forest.jpg" },
            ["HDMI-A-1"] = { image = "/home/me/Pictures/tiles.png", fit = "stretch" },
        },
    },
}
```

## Example flavors

Each directory is an ordinary profile with one entrypoint, `resident.lua`.
Use one flavor at a time in a Wayland session. From the checkout:

```sh
./zig-out/bin/wayspot resident examples/windows/resident.lua
```

- [Windows-inspired](examples/windows/resident.lua): bottom taskbar and Apps popup.
- [GNOME-inspired](examples/gnome/resident.lua): top panel with workspaces and a focused-window title.
- [myBeautifulDesktop](examples/myBeautifulDesktop/resident.lua): small clipboard popup playground. Set `history_directory` to an existing, owner-only directory to enable capture and restore.

To make your own, copy a flavor directory and edit its entrypoint or its local
`views/` files. No new build target or directory discovery is involved.
Only the GNOME and Windows examples use the Snowman workspace/window feed.

The clipboard example lists up to eight retained entries. Click or press Enter
to restore the selected copy, then paste manually. Escape closes without
restoring. It does not show clipboard content, search, or previews.

## Taskbar capabilities

The bundled taskbar, used by the Windows example, is still available as
`require("wayspot.taskbar")`. Its source is separate from the playground.
It imports built-in modules by the capability they expose:

- `wattle.layer` declares the surface.
- `wattle.layout` supplies rows and columns.
- `wattle.text` and `wattle.button` construct the visible content.
- `snowman.workspaces` and `snowman.windows` expose `list()` for the
  current output. When the Snowman feed is unavailable, the result is
  `nil, "unavailable"`, not an empty list.
- `snowman.focus` makes workspace and window focus actions. Wayspot only
  sends the action after a matching click.

`require("wayspot")` is an index of the same built-ins, grouped under
`wattle` and `snowman`. The built-ins themselves do not load from disk. The layer's `view()`
receives no automatic desktop argument. Calling a Snowman source in that
view requests one shared watch. Imports alone don't connect to Snowman.
Lua decides what to draw while the data is unavailable.

A resident profile can reuse the same bundled taskbar without loading another
file:

```lua
local taskbar = require("wayspot.taskbar")
return { notifications = true, tray = true, layers = taskbar.layers }
```

Bind `wayspot popup toggle` as a compositor shortcut to open that popup
without starting another resident. The bundled Apps popup handles Meta+Space
itself once it has keyboard focus, closing on Space release. This preserves
Snowman's existing exclusive-layer behavior and does not bind lone Meta.

The `layers` factory creates one bar per startup output using
`wattle.outputs.list()`. Each output has a name and optional `logical` and
`pixels` geometry. The configured height uses logical geometry when available;
`width = "fill"` fits the bar between the side margins. The view uses the actual
configured `wattle.layer.size()` to decide what fits. Restart the resident to
enumerate newly attached outputs.

Right-click a bar to acquire keyboard focus. Left/Right select a workspace,
Enter focuses it, and Escape or another right-click leaves keyboard mode.
Selection is per bar, and ordinary left-click still works. Keyboard mode
expires after 15 seconds of inactivity.

The bar uses three resident modules:

- `wayspot.notifications.active()` returns the current notification, with its
  generation, receive time in Unix seconds, summary (up to 512 bytes), body
  (up to 1024 bytes), and a short single-line label. The chip dismisses the
  displayed generation through `dismiss(generation)`; a replacement is not
  dismissed by a stale click. `active_count()` remains a 0-or-1 presence read,
  not an unread or history count.
- `wayspot.tray.items()` returns live registrations with icon handles. Supplied
  pixmaps win; a named icon can resolve to a PNG in the XDG hicolor theme or
  fallback locations. Missing icons still get a dot. An ordinary icon click
  activates its exact app. The adjoining `…` (or a menu-only item's icon)
  opens its top-level menu in the same row. Lua draws `tray.menu()` and invokes
  entries with `invoke_menu(item, generation, row)`. Disabled entries and
  submenus are not actions in the canary. Right-click still controls keyboard
  focus; there is no separate menu popup.
- Click **Apps** to open the keyboard-first picker above its button. Type to
  rank installed applications using the same catalogue as the CLI. Arrows or
  Tab select, Enter or a click launches, and Escape or clicking Apps again
  closes the picker. The Lua config describes the bar and its popup together:
  `wattle.popup.new` takes a size, a view and its key handler, and a button
  returns `wattle.popup.toggle()` to anchor it at the painted button.
  The bar owns keyboard focus until dismissal; pointer clicks target the
  popup itself. There is no compositor grab or automatic outside-click close.
  `wayspot.apps.search(query)` returns up to 16 matches from the in-memory
  catalogue; `apps.list()` is the unfiltered preview. The launch action passes
  an exact desktop ID, never an executable or argv. Restart the resident to
  reread desktop entries.
- Launcher results and window chips ask `wayspot.apps.icon(row)` for installed
  PNGs. Window icons match the advertised app ID to its exact desktop entry,
  never its title. The background cache accepts that entry's theme name or
  absolute PNG path, and reduces large artwork to thumbnails. Lua draws a
  generic glyph when a PNG is absent. Set
  `icon_theme = "Nordzy-dark"` in the resident config to search that installed
  XDG theme before hicolor; SVG-only entries still use Lua's fallback.

Importing a module does not start its service. Reads use resident snapshots
and available-but-empty differs from unavailable. Views run on configure and
watched data changes, not per paint.

The Apps chip uses `radius = 14, corner_style = "continuous"`. Leave the
field out for circular corners at the same radius.

## Clipboard history

Capture is off by default. In a trusted Snowman session with clipboard data
control enabled, create a directory owned by you with mode `0700`. Set
`clipboard = { directory = "/absolute/path/to/history" }` in the Lua table, or run a standalone capture
instead:

```sh
mkdir -p -m 700 "$HOME/.local/state/wayspot/clipboard-trial"
wayspot clipboard watch "$HOME/.local/state/wayspot/clipboard-trial"
```

For resident capture, check that `clipboard_state` is `ready` before testing a
copy. SQLite retains history on disk. Copies marked sensitive are skipped, but
**unmarked secrets can be stored in plaintext**. Stopping capture does not
delete history.

## Shell completion

```sh
wayspot completion bash
```

This prints a registration script. The supported shells are Bash, Fish, Zsh,
Nushell, and PowerShell.
