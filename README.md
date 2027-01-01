# Wayspot

Wayspot is a Wayland desktop shell. Lua profiles describe what appears
on screen. Zig owns presentation and the lifetime of desktop services.

- **Desktop layout and defaults:** [Snow Desktop](profiles/snow-desktop/wayspot.lua)
  composes the views. Change [preferences](profiles/snow-desktop/preferences.lua)
  in a user-owned profile copy for local overrides.
- **Shared rendering:** [view](view/root.zig) loads profiles and computes
  layout. [Presentation](view/presentation.zig) paints the frame and records
  its hit regions in the same pass.
- **Runtime:** the [resident](src/resident.zig) coordinates events and service
  lifetimes. Keep service state out of the shared view code.

## Build

Use Zig 0.17.0 with the development headers and libraries for D-Bus, SQLite,
PipeWire, and libcanberra. The check also uses `zig-audit` on your PATH.

```sh
zig build check install
./zig-out/bin/wayspot --help
```

Run `zig build test` from the repository root for tests without installing.
For changes in `view/`, `zig build test-view` runs just the shared view tests
with the same Wattle and Lua modules as the full suite. Before review, run
`zig build check` for formatting, source audit and all regression tests.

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
wayspot portal wait-ready       # Wait for the actual Snowman portal backends
wayspot screenshot              # Choose a window or screen through the desktop portal
wayspot screenshot --preview    # Also show the completed PNG in the configured window
wayspot screenshot --region     # Select a rectangle on one monitor, where enabled
wayspot record "$HOME/clip.mp4"  # Choose a monitor and press Ctrl+C to save
wayspot surface toggle apps     # Toggle a named surface from the Lua profile
wayspot popup toggle            # Toggle an authored bar-anchored popup
wayspot notifications history   # Print retained notifications
wayspot wallpaper rotate        # Ask the running wallpaper service to rotate
wayspot help clipboard watch    # Show capture options
```

Use the resident or run `notifications`, `tray`, or `wallpaper DIRECTORY`
individually. Don't start a second owner for a service already running in the
same session.

Recording uses the desktop's ScreenCast portal for consent. It captures one
monitor without audio at 30 output frames per second, up to 4K and
10 minutes. The pointer is included by default; use `--hide-cursor` to omit it. It needs GStreamer's PipeWire and Y4M elements and FFmpeg with
libx264. Cancellation creates no file; an existing MP4 is never overwritten.

Snow Desktop opts in with `recording = true`. Choose Capture → Record, pick a
monitor, then stop from the bar. The resident saves a new `wayspot-*.mp4`
in your home directory and logs the exact path after finalization.

## Resident configuration

The startup log measures resident initialization through entry into its event
loop. It does not wait for a bar or any other optional surface to draw.

For a configured Snowman Screenshot/ScreenCast profile, the host portal frontend
may use `wayspot portal wait-ready` as an optional `ExecStartPre`. It verifies
both real D-Bus owners, their common process identity and actual property replies
within four seconds; it never grants capture or starts another resident. Other
desktops bypass the gate. Refusal is nonzero and logged, so an optional host
unit can still start the unrelated desktop portals without claiming readiness.

Create `${XDG_CONFIG_HOME:-$HOME/.config}/wayspot/resident.lua`:

```lua
return {
    notifications = true,
    tray = true,
    wallpaper = nil,
    clipboard = nil,
}
```

The shell UI selects the exact Wayland seat named by `WAYSPOT_UI_SEAT`
(default `seat0`). Set it to the compositor's advertised seat name when
launching a non-Snowman profile (for example, `Hyprland`). The opt-in
clipboard-history observer remains separately scoped to Snowman's `seat0`.

In a Snowman session, `snowman.lua` in that directory takes precedence.
Existing `snowman.json` and `resident.json` still work when there is no Lua
file for the same profile. Use `wayspot resident /path/to/config.lua` to
override discovery. A broken config is an error, not a reason to try another
one.

The config runs once at startup and returns a table with known keys.
Lua has a restricted base library plus `string`, `table`, and `math`.
There is no general filesystem or process API. Set `wallpaper` to an absolute image directory
or a direct child of the Lua profile directory such as `./wallpapers`. Omit it or use
`nil` to leave it off. The old JSON-only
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

## Snow Desktop

The Wayspot build installs this profile alongside its matching binary. Keep
the entire Lua tree together when upgrading or rolling back. For local
preferences, copy the installed directory and replace only `preferences.lua`.
A profile is executable Lua; use only a trusted copy. Start one resident
per session, not a second one alongside an existing desktop:

```sh
./zig-out/bin/wayspot resident ./zig-out/share/wayspot/snow-desktop/wayspot.lua
```

Snow Desktop ships [Day and Midnight](profiles/snow-desktop/CREDITS.md) beside the profile.
Run `wayspot wallpaper rotate` to switch between them. Copy the wallpapers and credits
with the profile when using a custom prefix.

Open **Settings** from the taskbar or run `wayspot surface toggle settings`.
This ordinary window shows logical output placement and advertised timings.
Choose a connector below the diagram, then a timing to preview. In Appearance,
choose an active output with the arrows, adjust its gap in logical pixels
(0–255), then click **Apply**. The live value comes from Snowman, not the
draft. This changes only the running session. Taskbar accent and density
remain local previews.

The [desktop profile](profiles/snow-desktop/wayspot.lua) composes the bottom bar and
independent Apps, Clipboard, and Screenshot views. The bar's buttons do not
own the overlays. Apps and Clipboard can be toggled without clicking a bar:

```sh
./zig-out/bin/wayspot surface toggle apps
./zig-out/bin/wayspot surface toggle clipboard
```

The bar follows each output’s Snowman gap, including zero. A reserved layer
can set `follow_output_gap = true` with a numeric `margin` as its fallback
(four logical pixels here). It cannot also reserve a gap above the bar:
Snowman owns spacing inside the work area.
When an output disconnects or returns, the resident reevaluates the output
factory without reloading the profile. Unchanged layer roles stay mapped.

The workspace island shows the current workspace on that output and occupied
workspaces, in numeric order. Click `…` (or right-click the bar) to reveal empty
workspaces that fit. Selecting a workspace or pressing Escape closes that view.
Snowman's workspace shortcuts are unchanged.
A workspace with up to three readable panes gets a passive floor plan.
Presented plans use the output's work area. Hidden plans are dimmer and fit
the last reported window rectangles to their own bounds, not to a monitor.
Incomplete, crowded or overlapping layouts fall back to the workspace label
and window count. The chip is one workspace switch; the preview never takes input.

To run without a bar, remove `layers = taskbar.layers` from that profile.
Keep its `surfaces` table. The Lua `wattle.surface.toggle("apps")` action and the command target the
same authored name. `surface.toggle("apps", { gap = 8, align = "start" })`
uses the painted button's bar as a launch hint, with an inward logical-pixel
gap. `"start"` and `"end"` align to the bar's outer edges; omitting `align`
aligns to the button. This does not give the surface a parent. The profile uses a separate four-pixel gutter for
Apps, Clipboard, and the root tray menu. The tray gap is transparent and
outside its input region, so the XDG popup itself can stay attached.
Nested tray menus keep their row anchor. Apps and Clipboard use the same
continuous outer corners as the taskbar.
Screenshot opens only for a portal request, including `wayspot screenshot`.
It shares the profile's floating surface theme and does not require the bar.

Shortcuts and the CLI keep normal centered placement. The profile assumes
its bar is the only panel on that output edge; where logical output geometry
is missing or the bar is inset, placement falls back to centering.
Only one overlay takes keyboard focus at a time. Escape closes it and
returns focus.

Set `clipboard.directory` in the profile’s `preferences.lua` to an existing owner-only directory
to opt in to clipboard capture. Open Clipboard, choose a copy, then paste
manually in the previous app. Each text row starts with a short excerpt of the copy;
the selected row gets a longer multiline preview. Click a row or use **Copy**
(Enter) to make it the live clipboard and move it to the top of its group
without adding a duplicate or renewing its retention age. Use **Pin / Unpin** (P)
or **Remove** (Delete) on the selected entry. These change only history, not
the live clipboard. Pinning sorts an entry first and favors it under capacity
limits; it does not bypass the age limit.

**Edit** (E) opens the exact retained UTF-8 text up to 4 KiB, not the
shortened preview. **Save as new** (Ctrl+S) adds a separate history entry;
it never replaces the original or copies the draft to the live clipboard.

Arrow keys or the wheel can browse the retained history beyond the first screen.
The browser keeps one bounded window of up to 16 labels and fetches another as
needed. Scrolling forgets offscreen display rows, not stored clipboard entries.

Press `/` or Ctrl+F to search retained text, including copies outside the
recent list. Search matches literal substrings in the first 4 KiB of each
text copy (ASCII letters ignore case); images are not searched. Arrow keys
choose a match and Enter copies it. Esc clears search, then closes the
surface on a second press. The clipboard and Apps views use the same
`wattle.field`: click to place the caret, use Left/Right or Home/End to
move it, Shift to extend selection, Ctrl+A to select all, and Ctrl+V to
paste from the focused clipboard. Up/Down still navigate the results.

The preview pane fits the selected PNG without stretching and shows its
original dimensions. Previews are limited to 8 MiB encoded and 12 million
pixels; an unavailable preview does not prevent copying the original image.
An unchanged draft adds nothing. A full history refuses the save instead
of evicting another entry. **Cancel** (Esc) discards only the draft. Use
arrows, Home/End, or Ctrl+Home/End to navigate; Tab and Enter edit the
text. Click a shaped row to place the caret. **Ctrl+A** highlights the whole
draft; Delete or Backspace clears the selection, and typing replaces it.
Existing tabs and line endings remain intact unless selected and replaced. Image, binary-control
and oversized entries aren’t editable. Search and PNG previews are available in the profile.

## Notification banners

Enable the notification service with `notifications = true` and supply an optional
`notification_banner` layer, as in `profiles/snow-desktop/views/notification.lua`.
The banner is independent of the taskbar. The profile owns layout, placement,
and styling; the resident shows the newest notification, expires it, and
validates dismiss clicks against the exact notification that was painted.
Notification audio follows the same newest-presentation policy. A private
same-binary child owns libcanberra playback; the resident never waits for
an audio-driver handshake or decoder, and retires superseded or expired
audio independently of banner and D-Bus processing.
A banner does not take keyboard focus or reserve desktop space. The example
uses a supplied theme icon (for example, `notify-send -i teams-for-linux …`) or
the installed icon for an exact `desktop-entry` hint. The worker loads PNGs and
Lua can use `notifications.icon()` as an image source. Caller-supplied paths and
inline images aren't loaded.

## Canaries exercise capabilities, not built-in views

Set `tray = true` in the profile to show StatusNotifierItem icons at the
right edge. Left-click activates the item (or opens its menu when the
item only exposes a menu). Right-click opens the menu above the icon.
Use the wheel or Up/Down to move, Right/Enter to open a submenu, and
Left or Back to return. Escape or clicking elsewhere on the bar dismisses
it. Wattle's current layer popup is non-grabbing, so clicks in other
clients are not intercepted.

Set `tray_item = "apps"` alongside `tray = true` to publish Wayspot’s own tray icon.
Left-clicking it toggles the named Lua surface. It uses the same D-Bus registration, icon,
and activation path as other apps. Omit the setting to leave the tray item off.

Right-click the Wayspot icon for **Reload config**, or run `wayspot resident reload`.
This rereads the startup Lua profile and its imports. The resident keeps its
clipboard history, notifications, wallpaper service, and tray watcher running.
An invalid profile or an invalid first bar view leaves the prior shell in place.
View-only edits reuse the mapped bars and leave the desktop's reserved space alone.
Changes to the bar's placement or buffer format still remap it.
Close any open shell surface before reloading. Changes to service settings or
the icon theme still require a resident restart.

### Windows-inspired profile

Run [this Lua profile](examples/windows/wayspot.lua) in place of Snow Desktop, not alongside it:

```sh
./zig-out/bin/wayspot resident examples/windows/wayspot.lua
```

It has a centered Start button and running-app strip, a separate Start search
surface, and right-side tray menus. Groups use an exact desktop ID when one is
known; a group button focuses its active window, or the oldest one if none is
active. Click the overflow ellipsis, then use Left/Right or the wheel to
reveal more apps. Enter focuses the indicated window; Escape returns to the
ordinary strip. The example does not install shell services or replace the
current session's config. A live clock and per-group window chooser are not
part of this first profile.

### Lua composition

Wayspot does not embed the bar, app picker, or clipboard layout.
The profile includes all three as ordinary Lua components.
It imports built-in modules by the capability they expose:

- `wattle.layer.new { ... }` declares a layer-shell surface, regardless of
  which config field hosts it. Choose its `edge` (`top`, `right`, `bottom`,
  `left`, or `center`), `level` (`background`, `bottom`, `top`, or `overlay`),
  and whether it reserves space. For example, the bar reserves space on the
  bottom edge; the Apps picker is a centered overlay; the notification view is
  a top-edge overlay aligned to the end. Only set `reserve = true` for a
  reserving edge layer. A centered layer takes a fixed size.
- `wattle.popup.new { ... }` declares a separate view for an anchored child.
  Attach it to an edge layer with `popup = ...`. Unlike a named layer, an
  anchored popup needs a live parent. Both constructors return handles, not
  option tables to mutate.
- `wattle.window.new { title, app_id, width, height, view }` declares an
  ordinary window. Put it in the named `surfaces` table and open it with
  `wayspot surface toggle NAME`. The compositor places and focuses it; it
  stays open when focus moves elsewhere. A view can return `window.close()`
  from a painted button, or attach `window.move()` and
  `window.resize("bottom_right")` to painted drag targets. Wattle supplies
  the actual pointer press to the compositor for those grabs. Use
  `wattle.surface.size()` for the current logical size, not the starting size.
  A window can give a button `window.action("tab:1")` and handle it with
  `on_action = function(token) ... end`. Return true to redraw. The token is
  local to that window, not a command. The handler receives a matching press
  and release on the same painted control. A model change cancels the press.
  Try `wayspot surface toggle workbench` with Snow Desktop.

  Snow Desktop also defines a Screenshot Preview toplevel when its Screenshot
  backend is enabled. `wayspot screenshot --preview` prints the same URI,
  then opens the preview for that exact resident export. Ordinary portal
  callers and plain `wayspot screenshot` don't open a preview. The
  `screenshot_preview` profile field names the window, and
  `wayspot.screenshot.image()` supplies a render-only image handle and its
  original dimensions. It does not give Lua a filesystem path.

  Region needs a Snowman CLI that supports pixel crops for output capture.
  Enable Snow Desktop's `screenshot_regions` only when that CLI is available. Select
  the monitor, drag a rectangle, and press Enter or click Capture. Esc cancels.
  Only whole pixels inside the selection are saved, after the overlay has
  retired. Region composes with `--preview`.
- Layers and popups accept `border = { width = 1, color = 0x394961 }`. The width is
  in logical pixels and the rim follows the surface's corner shape.
- `wattle.layout` supplies rows and columns.
  `layout.rows { height, row_height, gap, children = function(capacity) ... end }`
  places a bounded list of equal-height rows. The callback returns up to
  `capacity` authored children. Gaps are not clickable; wrap the list to add
  padding. `layout.row_range(total, slots, first)` returns the clamped one-based
  start, visible count, and last possible start. It does not choose selection
  or paging. The clipboard example uses row geometry for its history list.
  `layout.overlay { base, decoration, x, y }` places a passive decoration
  above its base without taking space or input.
  Use `wattle.box.new { ... }` for a plain colored box or a spacer.
  `layout.positioned { base, children = {{ x = 0, y = 0, node = ... }, ...} }` groups several
  passively positioned decorations over an optional base. Within each
  placement, use the named fields `x`, `y`, and `node`. Only the base can
  supply input targets.
  Use `layout.detail { compact, preferred }` when an optional visual can make
  an already-bounded frame busy. Both versions keep the same size and actions;
  the compiler reserves the compact version first and adds detail only while
  spare capacity remains. A mandatory view that exceeds the cap is still
  rejected; no controls are silently dropped.
- Use `wattle.viewport.new()` once per view instance for a scrollable row range.
  `fit(total, capacity)` clamps the current range. `range()` returns its
  one-based first row, visible count, and last possible start. `reveal(row)`
  moves only enough to show that row; `reveal(row, "end")` tries to put it last.
  Call `scroll(delta)` inside `on_scroll`; it accumulates fractional axis
  distance and returns the signed number of rows moved. Current input passes
  vertical axis distance, not wheel event type; this uses 15 axis units per
  row. `reset()` clears both the range and accumulated distance. None of these
  renders a row, chooses a selection, or requests data. Apps retains the
  selected item when scrolling; Tray retains the selected slot instead.
- `wattle.text` and `wattle.button` construct the visible content.
  Rows, columns, buttons and text accept `padding = 8` or named sides like
  `padding = { left = 12, right = 12 }` (omitted sides are zero). Padding is
  inside the box and does not shrink a button's hit rectangle. `gap` separates
  siblings; a layer's `margin` remains outside the surface. In a row or
  column, children with `grow = 1` share the remaining pixels equally
  after fixed siblings, padding and gaps. Give a child a larger weight for
  a larger share. Fixed siblings in a growing stack set their size on that
  stack's axis explicitly. Labels can opt into `overflow = "ellipsis"`:
  Wayspot uses Wattle's shaped width and Unicode grapheme boundaries to keep
  a fitting prefix. The default is to clip. Text defaults to
  `font = "ui"`; `font = "monospace"` selects JetBrains Mono NL without
  programming ligatures. The clipboard preview uses it for payload text and
  line numbers, not for its buttons or list captions.
  The example's `theme.lua` defines the palette, spacing and named styles.
  A node's explicit fields override its `style` table; only `font` and `color`
  inherit through child boxes. `fill_opacity` is 0–255 (default 255). Styles do not set dimensions, actions or content.
  Set `monospace_font` to an absolute font path on the surface (the clipboard
  forwards this from its theme) to select another face. If it cannot be loaded,
  Wayspot logs the failure and uses the bundled monospace face.
- `snowman.workspaces.list()` lists human-owned workspaces, marking the one
  on this output active. `snowman.windows.list()` lists its mapped windows.
  Both return `nil, "unavailable"` without a feed, or a second result of
  `"truncated"` if there are more than 32 matching entries.
- `snowman.displays.get()` reads the entire monitor layout, independent of
  the panel's output. It returns `{revision, monitors}` or `nil, "unavailable"`
  for missing or incomplete data. Each monitor has `id`, `name` and `enabled`.
  Enabled monitors also have `output_id`, full logical `bounds` (x, y, width,
  height), `scale` (numerator, denominator), `width_px`, `height_px` and
  `refresh_mhz` (zero if unknown). Disabled monitors have no active mode or
  logical rectangle. Each monitor also supplies optional `modes` (width,
  height, refresh_mhz, preferred) and `modes_truncated`. A missing mode list
  means unavailable; an empty list means no advertised alternatives. Views
  requesting the layout upgrade the resident's existing watch to include
  modes, and return to compact observation when no view requires them.
- `snowman.displays.set_gap(output_id, gap)` creates a window button action.
  Use the active monitor's `output_id` and its optional `gap` from
  `snowman.displays.get()`. An absent gap is unavailable, not zero.
  Only a matching click on the painted button submits the change.
- `snowman.focus` makes workspace and window focus actions. Wayspot only
  sends the action after a matching click.

`require("wayspot")` is an index of the same built-ins, grouped under
`wattle` and `snowman`. The built-ins themselves do not load from disk. The layer's `view()`
receives no automatic desktop argument. Calling a Snowman source in that
view requests one shared watch. Imports alone don't connect to Snowman.
Lua decides what to draw while the data is unavailable.

Bind `wayspot surface toggle apps` as a compositor shortcut to open Apps
even when the bar is not mounted. The example handles Meta+Space release
while it has keyboard focus. The legacy `wayspot popup toggle` addresses
a different role: an explicitly bar-anchored popup.

Try the [read-only display map](examples/displays.lua) instead of the usual
resident in a private Snowman session: `./zig-out/bin/wayspot resident examples/displays.lua`.
Tiles share a logical coordinate system, including negative origins. Scroll
the list below them for physical modes and scale. Click Browse modes
to acquire keyboard focus (or right-click the panel), use Up/Down or wheel
to choose a connector, then Enter to inspect its advertised timings.
Choose a timing with Up/Down or wheel and Enter to mark a local choice;
Escape returns to the layout. Choices reset when display observations change.
No display settings change.

The `layers` factory creates one bar per output using
`wattle.outputs.list()`. Each output has a name and optional `logical` and
`pixels` geometry. The configured height uses logical geometry when available;
`width = "fill"` fits the bar between the side margins. The view uses the actual
configured `wattle.layer.size()` to decide what fits. Wayspot reconciles the
layers when Wayland outputs are added or removed.

Right-click a bar to acquire keyboard focus. Left/Right select a workspace,
Enter focuses it, and Escape or another right-click leaves keyboard mode.
Selection is per bar, and ordinary left-click still works. Keyboard mode
expires after 15 seconds of inactivity.

Authored surfaces can opt into `key_repeat = "navigation"` for arrows and
Home/End, or `"text"` to also repeat printable input, Backspace and Delete
in a text field. Read navigation on `key.pressed`; repeated presses carry
`key.repeated` and may only request a redraw. Enter, Escape and modified
shortcuts do not repeat. Timing comes from Wayland's keyboard settings;
releasing the key or losing keyboard focus ends the repeat.

On a surface with an active `wattle.field`, the host gives the field the
first chance at input. The field consumes text entry and its editing keys
(such as cursor movement, Backspace, and paste); `on_key` receives keys the
field did not handle, including Up/Down and Enter for result navigation.
In Clipboard draft mode, the host editor owns its editing shortcuts too.
Use `wattle.surface.size()` in layers, popups, and windows; the older
`wattle.layer.size()` spelling still works.

The bar uses three resident modules:

- `wayspot.notifications.active()` returns the current notification, with its
  generation, receive time in Unix seconds, summary (up to 512 bytes), body
  (up to 1024 bytes), and safe single-line display labels. The independent Lua
  banner dismisses the painted notification through `dismiss(generation)`; a
  stale click cannot dismiss a replacement. The taskbar only shows
  `active_count()`, a 0-or-1 presence read, not an unread or history count.
- `wayspot.tray.items()` returns live registrations with icon handles. Supplied
  pixmaps win; a named icon can resolve to a PNG in the XDG hicolor theme or
  fallback locations. Missing icons still get a dot. Click an icon to activate
  its app, or right-click for its menu. A menu-only icon opens its menu on
  either click. The profile uses a neutral heading when the app has no title.
  Menus grow to 12 visible rows where they fit. A faint thumb overlays the
  right edge only when they overflow. The wheel scrolls the list beneath a
  fixed highlight slot; arrow keys move the highlight instead. Submenus open
  beside their painted row, flipping inward at the display edge. Left or Escape closes
  one submenu, while selecting a leaf closes the whole tray menu.
  Lua supplies the menu view and optional `height_for_rows(count)`, bounded by
  the popup's configured height.
  A menu view supplies each actionable row as `row.action` and its optional
  parent action as `menu.back`. Use them on buttons or return them from key
  handlers. `tray.same_menu` and `tray.corresponding_row` let Lua preserve its
  selection without handling D-Bus IDs or generations.
- Click **Apps** to open the keyboard-first picker above its button. Type to
  rank installed applications using the same catalogue as the CLI. The
  launcher projects at most 16 labels at a time, not just the first 16 apps. Arrows or
  Tab select and reveal one row at a time. The wheel scrolls the viewport,
  keeping the selected app until it leaves view. Enter or a click launches,
  and Escape or clicking Apps again
  closes the picker. It is a named `wattle.layer`, not a child of the bar.
  `wattle.surface.toggle("apps", { gap = ... })` lets its button suggest a
  position, but the picker can also open without a bar.
  `wayspot.apps.search(query, first, slots)` reads a bounded window of the full
  ranked catalogue; `apps.list()` is the unfiltered preview. Apps search and
  `wayspot.clipboard.list(query, first, slots)` both return one page table with
  `rows`, `first`, `total`, and `status`, not separate return values. Use
  `page.rows[i - page.first + 1]` to find a visible result. A page outside
  the loaded range has no `rows`. `pending` denotes a fetch in flight;
  Clipboard can retain same-range rows for display with actions disabled.
  Clipboard can also report operation states and a one-time `preferred`
  absolute row after its owner changes the selection. The selection and
  actions still belong to each view. The launch action passes an exact
  desktop ID, never an executable or argv. Reopening an application view
  rereads installed desktop entries; repeated search and scrolling reuse its
  catalogue without filesystem work. On Snowman, the exact resolved argv
  and working directory are submitted once to its existing session child
  owner; the mounted Wayland peer must match. A refusal or uncertain receipt
  never falls back to another launch. Other desktops retain the detached
  launch route.
- Launcher results and window chips ask `wayspot.apps.icon(row)` for installed
  PNGs. Window icons match the advertised app ID to its exact desktop entry,
  never its title. The background cache accepts that entry's theme name or
  absolute PNG path. Before building a thumbnail it trims fully transparent
  outer pixels, keeps the artwork's aspect ratio, and leaves the Lua layout
  slot unchanged. Tray icons keep their supplied canvas. Lua draws a
  generic glyph when no visible PNG is available. Set
  `icon_theme = "Nordzy-dark"` in the resident config to search that installed
  XDG theme before hicolor; SVG-only entries still use Lua's fallback.

Importing a module does not start its service. Reads use resident snapshots
and available-but-empty differs from unavailable. Views run on configure and
watched data changes, not per paint.

The profile's compact Apps and Clipboard buttons use
`require("wattle.icon").new { name = "lucide_layout_grid", width = 18, height = 18 }`
or `lucide_clipboard`. A `lucide_bell` sits beside the active alert count,
after the tray and Clipboard. These shipped Wattle Lucide masks
inherit the surrounding text color unless given a color explicitly.
They are separate from installed application and tray icons.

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

## Experimental screenshot portal

Set the local `screenshot_portal` switch to `true` in
`profiles/snow-desktop/preferences.lua` to opt in. To offer Area too, enable the
local `screenshot_regions` switch and use a Snowman CLI that accepts
`capture output --region X,Y,W,H --extent W,H`.
Its screenshot view uses `require("wayspot.portal")` to display a pending request and author
the approve and cancel buttons. Only input on the dedicated consent
surface can approve a capture. The native service owns the request,
timeout, source selection check, and export; Lua never gets a file path
or a D-Bus address.

The profile opts in with `portal = "screenshot"`, naming one entry in
`surfaces`. The backend offers **Window** and **Screen**. With no requested target, the
picker shows both. An application asking for one receives only that choice.
Click a source, or use Up/Down to select a row and Left/Right or Tab to move
between categories. Enter confirms the highlighted choice after it is
painted; an unselected or replaced request never inherits an approval.
Escape cancels.
Window selects a mapped window on the consent surface's workspace. Screen
selects a currently enabled logical output and waits for the compositor
to acknowledge that the picker was removed before starting a new frame
capture. Both use the existing Snowman capture command and return a PNG
from the user's runtime directory. `wayspot screenshot` drives the same
public portal and prints the returned file URI.
Exports are session-scoped, with at most 32 successful exports per
resident run. The backend does not capture audio, record, or provide
ScreenCast, PickColor or remote desktop.

Before an attended Region test, run `screenshot --help` on the exact
Wayspot executable the tester will use. Confirm `--region` and, if needed,
`--preview`. Check that the resident runs the intended binary and that its
Snowman executable (`WAYSPOT_SNOWMAN` or `/usr/local/bin/snowman`) lists
`--region` and `--extent` in `capture output --help`. The public Screenshot
portal's read-only `AvailableTargets` must include bit 4. These checks do
not take a screenshot or prove the selector renders.

The `profiles/snow-desktop/wayspot.portal` descriptor is not installed or selected
by default. In a private portal session, route only
`org.freedesktop.impl.portal.Screenshot=wayspot` and keep the existing
Access, permissions and documents services. Do not replace the public
`xdg-desktop-portal` service or change the ScreenCast route.

## Monitor sharing

The native ScreenCast owner is compiled in the ordinary build. A session
can enable the service with `screencast = true` alongside
`portal = "screenshot"` and route ScreenCast to the selected portal descriptor.
The shared picker asks for separate consent for each share. This path offers
one monitor, without audio, and does not restore old approvals.
Absent cursor mode means hidden; embedded mode paints the cursor into the
video. Metadata mode is offered only when the selected Wayland pointer and
its capture protocol are available. It sends a clean raster and the actual
physical cursor position, hotspot and premultiplied bitmap in negotiated
PipeWire cursor metadata, including a full bitmap in each visible buffer.
A consumer that cannot negotiate sufficient metadata is refused rather than
receiving a silently embedded cursor.

Snow Desktop's **Sharing · Stop** control appears for a published portal stream,
independently of the recorder tile. `require("wayspot.screencast")` lets a
layer view read `active()` and author a `stop()` action for the exact live
share. The portal retires the stream if the client stops it, the selected
output is withdrawn, or the session locks. None of these enable sharing on
another monitor.

## Private Clipboard accessibility witness

The profile can give an icon-only `button.new` a semantic `name` without
printing a caption. Wattle supplies the name and role vocabulary; Wayspot
records it on the same painted hit as the button's existing action. A settled
hover over a named panel button displays that same label after 550 ms; the
passive popup does not take focus or intercept input.

`-Daccessibility-proof=true` builds a private AT-SPI witness. It is disabled
by default and refuses to opt in outside its isolated compositor and session
bus fixture. It publishes the single named Clipboard launcher on each
painted panel, not the history, previews, or editor. Surviving launchers keep
their object paths when a different output disappears or returns. The standard AT-SPI button action uses the
normal Clipboard toggle and painted anchor. A retired object path cannot
activate a new button. This does not enable production, remote, speech, or
complete screen reader support.

## Session locker

Configure `wayspot lock` as Snowman's lock provider using the absolute
Wayspot executable path and `lock` as its argument. Request a lock through
`snowman desktop lock`. The provider runs directly in its own on-demand
Wayspot process with the compositor's dedicated Wayland connection. It
shares the resident's authored presentation components and has no resident
dependency or synthetic authentication mode.

The ordinary Wayspot install stages only `wayspot`, including its lock
command. It does not install PAM policy or restart the desktop. The
[locker package](locker/README.md) retains its independent build for test
fixtures and attended witnesses. `zig build locker-check` compiles the
integrated application and runs offline refusal and presentation checks.
