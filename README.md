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

Run the combined canary from the checkout, with any other resident stopped:

```sh
./zig-out/bin/wayspot resident assets/examples/taskbar.lua
```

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

The Alerts chip reads `wayspot.notifications.active_count()`, which is 0 or 1:
the active notification, not unread or retained history. `wayspot.tray.items()`
provides live item IDs and icon handles. Lua places them with `wattle.image`,
and `tray.activate(id)` targets the current registration on left-click.
Named-only icons currently get a dot. Importing a module does not start its
service; unavailable services have explicit fallbacks. Views run on configure
and watched data changes, not per paint.

The WAYSPOT chip uses `radius = 14, corner_style = "continuous"`. Leave the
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
