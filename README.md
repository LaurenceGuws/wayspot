# Wayspot

Small desktop services for Wayland, written in Zig. Wayspot discovers and
launches applications from XDG desktop entries, serves notifications and
tray registration over D-Bus, renders wallpapers, and can keep clipboard
history.

There is no graphical picker, notification banner, clipboard browser, or
Lua window command in this version. Running `wayspot` by itself shows help.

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

The default file is `${XDG_CONFIG_HOME:-$HOME/.config}/wayspot/resident.json`.
In a Snowman session, `wayspot/snowman.json` in the same config root takes
precedence if present. Use `wayspot resident /path/to/config.json` to override
either. The resident reads the file at startup and rejects unknown keys.

```json
{
  "notifications": true,
  "tray": true,
  "wallpaper": null,
  "clipboard": null
}
```

Set `wallpaper` to an absolute image directory to enable it. Old profiles
may still contain `picker` or `shell`; neither enables a UI.

## Clipboard history

Capture is off by default. In a trusted Snowman session with clipboard data
control enabled, create a directory owned by you with mode `0700`. Set
`clipboard` in the resident JSON to
`{"directory": "/absolute/path/to/history"}`, or run a standalone capture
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
