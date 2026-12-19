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
There is no general filesystem or process API; `require` only loads
built-in Wayspot modules. Set `wallpaper` to an absolute image directory
to enable it; omit it or use `nil` to leave it off. The old JSON-only
`picker` and `shell` keys do not enable a UI.

## Lua shell canary

The [taskbar](assets/examples/taskbar.lua) is an ordinary resident config.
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
`wattle` and `snowman`. Nothing is loaded from disk. The layer's `view()`
receives no automatic desktop argument. Calling a Snowman source in that
view requests one shared watch. Imports alone don't connect to Snowman.
Lua decides what to draw while the data is unavailable.

For one bar per output, see [the output-fit example](assets/examples/taskbar-outputs.lua).
The `layers = function() ... end` factory runs after Wattle discovers the
startup outputs. Iterate `require("wattle.outputs").list()` and return a
layer for each output name you want. Each record has `name`, optional
`logical = { x, y, width, height }`, and optional `pixels = { width, height }`.
When logical geometry isn't advertised, the example uses a fixed height. `width = "fill"` fits a top/bottom
bar between the side margins; `height = "fill"` does the same vertically
for a left/right bar. `layer.size()` inside the view returns its actual
logical width and height after compositor configure. It doesn't guess
from the monitor's physical display mode. A new layer configure reruns the view. Restart the resident to
enumerate newly attached outputs.

Views run on first configure, size changes and changes to watched data,
not per paint.

[The keyboard canary](assets/examples/taskbar-keyboard.lua) uses the same layer
and focus actions. Right-click the bar to enter keyboard mode, Left/Right to
select, Enter to focus the selected workspace, and Escape or another
right-click to leave. A layer only opts in by defining `on_key`, and receives
no keys until the compositor confirms focus. The handler receives the XKB
name in `key.name` on release. Return `true` to redraw, `keyboard.leave()`
to leave, or the same focus action a button uses. An activation leaves
keyboard mode before sending focus. An idle keyboard mode expires after
15 seconds.

The taskbar's alerts chip reads `require("wayspot.notifications").active_count()`
(or `require("wayspot").notifications.active_count()`). This reports the
resident's **currently active** notification, not unread or retained history.
The current service keeps only the newest presentation, so the count is
zero or one. If the service is disabled or has not claimed its D-Bus name,
the result is `nil, "unavailable"`. Only views that read the count are rebuilt
when it changes; importing the module does not activate the service.

The WAYSPOT chip uses `radius = 14, corner_style = "continuous"`.
Set `corner_style = "circular"` to compare the two shapes at the same radius.
Existing nodes default to circular.

[The tray canary](assets/examples/taskbar-tray.lua) uses `wayspot.tray.items()`
for live item IDs, titles, and optional icon handles. Lua places the icons
with `wattle.image`; pixels stay in Zig and Wattle draws them at the authored
size. Left-click routes `tray.activate(id)` to the current registered app.
The canary uses supplied pixmaps, with a fallback chip for named-only icons.
It does not open menus or popups. Importing the module does not start the tray
service.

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
