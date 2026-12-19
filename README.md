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
- `snowman.focus` makes workspace and window focus actions. Wayspot only
  sends the action after a matching click.

The resident supplies these Lua modules; none are loaded from disk.

The layer's `view(state)` gets the current output's `workspaces` and
`windows` arrays. The example uses ordinary Lua loops to choose which
buttons to render and ordinary expressions to style the active item.
Zig owns neither the taskbar layout nor its item templates. This canary
supports one layer and runs the view when the desktop changes, not per
paint. Edit the config and restart the resident to change the view.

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
