# Wayspot


> **Current baseline: service-only.** Build with `zig build check install`
> and run `./zig-out/bin/wayspot --help`. A bare `wayspot` shows help.
> The resident, app discovery and exact launch, clipboard capture,
> notification history and sound, tray registration, and wallpaper service
> remain. The old picker, notification banners, clipboard overlay, and Lua
> panel runtime have been removed. Lua remains a build dependency; there is
> no public Lua window command yet. The older UI sections below describe the
> previous release, not the current CLI.

Wayspot is a fast application picker and a small set of desktop tools
written in Zig. Snowman is its intended long-term desktop; Hyprland remains
supported during the transition.

It started for one reason: the launcher I was using took roughly four tenths of
a second to appear after its shortcut. That was slow enough to feel wrong. The
primary Wayspot requirement is still deliberately simple:

> Press the shortcut. The picker should already be there.

Wayspot later grew notifications and wallpaper ownership because a bare
Hyprland session still needs a few jobs normally supplied by a traditional
desktop environment. Those extra jobs are useful, but they are not permission
to turn the launcher into a desktop framework. The default picker remains the
most important path in the project.

## Why Wayspot feels different

Three constraints shape the project.

### Fast interaction

The default `wayspot` invocation remains a direct fresh-process compatibility
path. In a session using the unified resident, `wayspot picker` summons the
picker through a bounded command socket. Both paths discover applications fresh
and initialize graphical resources on demand.

The first useful frame is more important than decoration. Application icons are
resolved and decoded just in time for visible rows after presentation rather
than before the window can appear.

A startup-latency regression is a product regression even when every test still
passes.

### Disposable derived state

Wayspot does not keep a persistent application database or icon index.
Applications are discovered from the current XDG desktop files when they are
needed, and icon paths are resolved from the current filesystem.

This is intentional. The filesystem, desktop entries, Hyprland, Wayland, and
D-Bus already own their facts. Wayspot should not maintain a second historical
model merely to avoid inexpensive rediscovery.

Process-local memory is fine. Product-owned durable state is also fine when the
persistence is the feature itself. Notification history is the obvious example:
Wayspot promises to retain it, so Wayspot owns it.

### Cheap residency

Some desktop jobs genuinely need a resident process. Wayspot's notification and
wallpaper modes are examples. Resident features should earn that residency with
low idle CPU, bounded state, explicit ownership, and measured resource cost.

Replacing a heavyweight desktop utility with a tiny Zig process is a feature,
not just an implementation detail.

## Current tools

### Clipboard history trial

For the two-pane overlay, set the resident's `shell` to the absolute path of
[`assets/examples/clipboard.lua`](assets/examples/clipboard.lua), or add
its `clipboard = Clipboard { ... }` field to an existing shell config.
Enable the resident's clipboard history in the same config, then open the
overlay with `wayspot clipboard show` or bind that command to a shortcut.

Type to search history excerpts. Up/Down or a click changes the preview
without changing the clipboard. Enter restores the selected clip and closes
after acknowledgment; paste manually. F2 pins or unpins, F5 refreshes,
and Escape closes. Preview size is bounded independently of restore.


Enable capture only in a trusted Snowman session with
`features.clipboard_data_control` enabled. Use synthetic data for trials.
The watcher ignores the initial seat0 selection and records only subsequent
regular copies. This prevents a restart from re-importing expired or cleared
history. A recognized marker anywhere in an offer skips the entire copy
before requesting any data, including the hint itself. The watcher recognizes
`x-kde-passwordManagerHint`, `application/x-kde-passwordManagerHint`,
`application/x-keepassxc` and `application/x-clipboard-sensitive`. Matching
ignores case and MIME parameters. This does not remove earlier copies.
**Unmarked secrets can persist in plaintext**, including copies whose marker
was lost in transit.

Keep the trial off the live desktop. On Snowman's restricted headless
lock fixture with clipboard control enabled, locking clears both current
selections, closes the picker and leaves saved history intact. Unlock
leaves the clipboard empty until an explicit Restore or new copy. The
compositor refuses restoration during lock and after locker abandonment.
Cancellation stops the watcher's paste writers. Bytes already delivered
or buffered in a pipe cannot be recalled.

The ordinary Wattle desktop has no production session lock. Wayspot has
no independent lock signal. The private test covers Wayland selections
and picker presentation. It does not protect history from other processes
running as your user.

#### Resident capture

Capture is off by default. To enable it, create an owner-only directory
(mode 0700) and add a `clipboard` object to the resident configuration.
Use a literal absolute path. For example, a picker with background capture
and the other services disabled can use this configuration.

```json
{
  "picker": true,
  "notifications": false,
  "tray": false,
  "clipboard": {
    "directory": "/absolute/path/to/private-history",
    "limits": {"entries": 2000, "days": 30}
  }
}
```

The resident starts one watcher on its own thread and uses the same directory
for the picker. Capture continues while the picker is closed or disabled.
Omit `clipboard` or set it to `null` to disable capture. The environment alone
never enables it. The watcher needs a separate Wayland connection, so an
inherited `WAYLAND_SOCKET` cannot be used with resident capture.

`wayspot resident status` reports the configured `clipboard` flag and
`clipboard_state`. Wait for `ready` before testing a copy.

| State | Meaning |
| --- | --- |
| `disabled` | No resident capture was requested. |
| `starting` | Waiting for the initial seat selection, which is ignored. |
| `ready` | Listening for regular copies. |
| `degraded` | A storage operation failed this run. The watcher keeps listening and the warning stays visible until restart. |
| `failed` | The watcher stopped. Check the resident log for the cause. The other services remain available. |

Status omits history content and paths. Invalid configuration fails at
startup. A directory already in use, unavailable data control or a lost
watcher connection leaves capture stopped until the resident is restarted.

#### Standalone capture

For a standalone trial, run one watcher in the foreground.

```bash
export WAYSPOT_CLIPBOARD_DIR="$HOME/wayspot-clipboard-trial"
mkdir -m 700 "$WAYSPOT_CLIPBOARD_DIR"
wayspot clipboard watch "$WAYSPOT_CLIPBOARD_DIR"
```

The existing directory must be absolute, private and owned by the caller.
Only one watcher may own that directory at a time. Stop with Ctrl+C.
The optional final argument and the resident's optional `limits` field
accept the same JSON object. Omitted fields use these defaults.

```json
{"total_bytes":2147483648,"copy_bytes":134217728,"entries":2000,"days":30}
```

Each completed copy stores one representation in `clipboard.sqlite3`,
preferring PNG to plain text. Data streams in bounded chunks. The limits
count retained payload bytes. Allow extra disk space for SQLite pages,
the current transaction, free pages and a rollback journal. Expiry runs
at startup, on admission and on a timer while running. Stopping the
watcher leaves the database in place. Entries expire after 30 days by
default. A new copy with the same MIME type and identical bytes moves
the entry to the front of its group while keeping its pin and original
expiry. Pinned copies appear first. Byte and count limits evict the oldest
unpinned copies first, then the oldest pins if necessary. If pins fill the
budget, a new unpinned copy can fall straight out of history.
The watcher upgrades older trial databases on startup. A hash mismatch
can rule out a duplicate. Matching or missing hashes require an exact
chunk comparison. Existing duplicates consolidate on the next matching copy.
Large evictions can block other database readers while SQLite commits.

Empty, replaced, cleared, timed out (30 seconds) and oversized transfers
leave no history entry. A sender closing its pipe signals completion.
Wayland supplies no expected length to detect a sender that closes early.
Overflows are silent. A failed write or commit drops that transfer and
rolls back before the next copy. The watcher reports the first storage
failure once per run. Startup errors or failure to roll back stop the
watcher. After a crash SQLite recovers incomplete transactions on open.

#### Browse the trial history

The resident picker uses its configured clipboard directory when present.
Otherwise, a standalone picker or resident can use `WAYSPOT_CLIPBOARD_DIR`
from its own startup environment to browse existing history. Use the
same absolute directory spelling as the watcher. Start the updated watcher
once to upgrade older trial databases. Browsing never starts capture.

- Click **Clipboard** in the toolbar or type `/clipboard`. Use
  `/clipboard term` to filter the snapshot. Search matches the first
  512 bytes of each text copy, normalized to one line, or the PNG label
  and dimensions. Matching ignores ASCII case. Searching for `pinned`
  also includes every pin.
- **Refresh** or F5 reloads the snapshot. Opening or changing history
  also loads a fresh snapshot. The view covers at most 4,096 entries
  (a + after the count indicates more). Only visible PNGs are decoded.
  Images above 16 MiB encoded, 8,192 pixels per side or 12,582,912 pixels
  total keep a metadata preview. Invalid images also fall back to metadata.
- Click **Pin** or **Unpin**, or press F2 on the selected row.
  Click **Delete** or press Delete, then click **Confirm** or press Enter.
  Escape cancels confirmation. A stale action fails without retargeting.
  Refresh after a conflict or storage error to see the current state.
- Click **Apps** to go back. Escape dismisses the picker.

#### Restore a copy

With the watcher running in the same Wayland session and using the same
absolute directory spelling, click **Restore** or press Enter on a selected
copy. While a delete confirmation is visible, Enter confirms deletion.
Clicking preview text only selects the row. The picker closes after the
watcher observes its own regular selection. Paste normally in the target
application. Wayspot never types into the focused window.

The watcher serves the saved bytes after the picker exits. Repeated pastes
do not change history order, pins or expiry. A new selection, clear or
watcher shutdown ends ownership. A history deletion or expiry leaves an
already restored selection available, just like a current copy. Startup,
source exit and clear never trigger restoration. Primary
selection remains outside the trial.

Restoration uses a private anonymous file on the history filesystem
(Linux O_TMPFILE). Allow space for one copy, plus the current selection
while switching. Only a bounded chunk is read at a time. Up to eight
simultaneous readers have independent positions and 30 seconds each.
The source offers its original MIME type, equivalent text labels for
explicit UTF-8, and a one-use marker to recognize its own offer.

If the watcher is missing, busy, or cannot verify the row, refresh history
before trying again. Closing the picker drops an unfinished request.
A request already sent to the compositor cannot be recalled. If the
receipt was lost, check the active clipboard before choosing Restore again.
There is no automatic retry.

### Unified resident

Start one foreground process, directly or as a compositor-owned session child.
`wayspot resident` reads `$XDG_CONFIG_HOME/wayspot/resident.json` (normally
`~/.config/wayspot/resident.json`). In a Snowman session, an existing
`wayspot/snowman.json` takes precedence. An explicit JSON path overrides both.
Missing config is an error; clipboard capture is never enabled by an implicit config.

```json
{
  "picker": true,
  "notifications": true,
  "tray": true,
  "wallpaper": "/absolute/path/to/wallpapers",
  "clipboard": null
}
```

```bash
wayspot resident
# Or choose a different config explicitly:
wayspot resident /absolute/path/to/wayspot.json
wayspot resident status
wayspot picker
wayspot picker dismiss
wayspot wallpaper rotate
```

The first three capabilities default to enabled; set any to `false` to disable
it. Wallpaper defaults to `null` (disabled) and otherwise requires an absolute
image-directory path. Clipboard capture defaults to `null`. See the
clipboard trial above for its opt-in settings. Configuration is read at
startup and unknown fields are rejected. Disabling tray also disables picker tray discovery. A hidden picker
retains no application catalogue, surface, renderer or tray textures. The
Wayland connection opens on the first graphical lease and retires on the last.
An explicitly configured shell panel registry retains its own lease. Wallpaper
and D-Bus owners advance on their own readiness or deadlines.
Tray fetches and clipboard history jobs run on demand off the UI thread.

Status reports the resident PID, enabled capabilities and currently owned
surfaces. Summon and dismiss are idempotent; disabled operations refuse with an
error. Rotation returns after publication requests are flushed, not after a
physical frame is observed. The session-scoped, same-UID command endpoint
refuses a second resident. Do not run standalone owners of enabled capabilities
alongside it; their existing D-Bus names and wallpaper identity prevent
competing ownership. Standalone commands remain available for migration.

### Programmable Wayland shell (opt-in)

Add `"shell": "/absolute/path/to/shell.lua"` to the resident JSON to admit one
local Lua configuration at startup. Omit the field or use `null` to keep the
built-in defaults and no persistent panels. An example is
[`assets/examples/shell.lua`](assets/examples/shell.lua). A configuration returns
`Shell { panels = { ... }, picker = ..., notification = ... }`. Each role is
optional; omitted picker and notification definitions use their built-in defaults.
An explicitly declared picker or notification requires its capability to be
enabled in the JSON. A panel's `action = "picker"` is a built-in request and is
refused when the picker is disabled.

Panels are top-centered per-output layers, selected by exact Wayland output
name or a single wildcard. Each panel reserves its configured height along the top edge. Fixed roots and bounded flexible Row/Column trees, Labels, Clock, Buttons and picker/notification
slots are supported; this is not unrestricted widget sizing or a plugin API.
The picker remains on-demand; the direct standalone command keeps its built-in
defaults and never parses Lua. Static roles compile into Zig presentation
plans, and the interpreter is retained only for explicit panel callbacks.
Callbacks return a bounded text/color update; Zig still executes desktop actions.

A shell can also declare up to 16 named, bounded signed integer properties.
Panel labels subscribe by name and buttons make adjustments:

```lua
return Shell {
    properties = {
        { name = "count", initial = 0, min = 0, max = 10 },
    },
    panels = {
        Panel {
            id = 1, width = 320, height = 48, padding = 8, gap = 8, color = 0x121218,
            children = {
                Button { id = 2, width = 80, height = 32, color = 0x315070,
                         text = "-", adjust = { property = "count", delta = -1 } },
                Label { id = 3, width = 80, height = 32, color = 0x1d212b, bind = "count" },
                Button { id = 4, width = 80, height = 32, color = 0x315070,
                         text = "+", adjust = { property = "count", delta = 1 } },
            },
        },
    },
}
```

Property names are unique ASCII identifiers, 1–31 bytes, and cannot shadow
bindings. Adjustments saturate at the declared bounds; unchanged values
cause no presentation. State is shared by all output occurrences and survives
output removal/reappearance, but resets on resident restart. An adjustment is
exclusive with capability actions and Lua callbacks. The read-only
`picker_visible` label observes actual visibility (`Visible` or `Hidden`)
even when a picker is summoned outside the panel. As with clock and receipt
bindings, changes invalidate only subscribed panels; the whole affected
panel is repainted, not individual widgets. Zig adjustments and bindings
require no retained interpreter, polling, or per-frame Lua.

For non-root panel components, an integer extent is still exact.
A Row or Column may use `width = "fit"` or `height = "fit"` to wrap its
visible children's geometry plus padding and gaps. Any non-root panel
component may use `"fill"` per axis:

```lua
Panel {
    id = 1, width = 640, height = 48, padding = 8, gap = 4, color = 0x121218,
    children = {
        Row {
            id = 2, width = "fit", height = "fill", padding = 0, gap = 2, color = 0,
            children = Workspaces { limit = 4, item = function(i)
                return WorkspaceItem { id = 10+i, width = 48, height = "fill",
                                       color = 0x303040, active_color = 0x217a50 }
            end },
        },
        Row {
            id = 3, width = "fill", height = "fill", padding = 0, gap = 2, color = 0,
            children = Windows { limit = 4, item = function(i)
                return WindowItem { id = 20+i, width = "fill", height = "fill", color = 0x406070 }
            end },
        },
    },
}
```

Each flexible dimension first reserves its existing minimum (24 logical
pixels wide, 20 high) and every container reserves its descendants' minimum
requirements. The remaining main-axis space is divided equally among fill
children, earlier siblings receiving one extra pixel when needed. Cross-axis
fill uses the available inner extent. A fill child inside a fitting axis
contributes its minimum, not an unbounded demand. A fitting empty container
retains its minimum and padding, not its absent children. The maximum tree must
fit before admission; visibility reflow runs in Zig and fences in-flight presses.
Root panel geometry, picker and banner geometry are unchanged; wrapping,
weights and dynamic root dimensions are not part of this layout contract.

For text-bearing panel leaves (Label, Clock, Button, WindowItem and
WorkspaceItem), use width = "fit" with an explicit max_width in logical
pixels. For example:

    Label { id = 9, width = "fit", max_width = 160, height = "fill",
            color = 0x303040, bind = "picker_visible" }

The full maximum width is reserved at admission, including currently hidden
items; the actual displayed width is the shaped Wattle advance rounded up
plus both horizontal insets, between the existing 24-pixel minimum and the
admitted cap. Longer captions are clipped by their child canvas,
not allowed to enlarge the admitted tree. Geometry is measured using the
existing painter at the output's actual density, only on a damaged frame.
No separate font owner or persistent text-measurement cache. The new
rectangles are used for that paint and adopted for hit testing only after
presentation; a geometry-changing frame cancels pending presses. Text height
remains fixed or fill. The same rule applies to static, declared bound and
record text, and explicit callback captions.

For a bounded collection, a row or column may use
`Repeat{property="count", limit=4, item=function(i) ... end}` as its entire
children declaration. The factory is called exactly once per index at
admission, and each result needs a unique component ID. At runtime the
first `count` item roots are visible; their descendants follow normal tree
ownership. The count property must have nonnegative bounds within the limit,
and the entire maximum tree must fit both the existing node budget and its
admitted fixed root and container extents. A reusable Lua function may produce any admitted
panel component or nested tree.

A non-root panel component can also declare a condition:

    Label {
        id = 10, width = 80, height = 32, color = 0x1d212b,
        text = "Expanded",
        when = { property = "mode", equals = 2 },
    }

Use exactly one of `equals` or `at_least` against a named integer property.
The repeat item root already owns its count predicate; independent
conditions are allowed on its descendants. Hidden subtrees reserve neither
sibling space nor a gap, receive no pointer input, and subscribe to no
label source. The panel root and explicit container extents stay fixed,
including when a collection is empty, unless a child container explicitly uses flexible sizing. Stable node slots preserve local
callback state through hide/show within an output occurrence. Reflow
cancels pending presses against the old geometry. Neither membership
changes nor condition evaluation require Lua at runtime. This is a
bounded count-backed collection, not an arbitrary dynamic data provider or general expression engine.

### Window collection

A panel row or column can also use a Snowman-backed collection:

```lua
Row {
    id = 2, width = 400, height = 32, padding = 0, gap = 4, color = 0x202830,
    children = Windows {
        limit = 2,
        item = function(i)
            return WindowItem { id = 100 + i, width = 196, height = 32, color = 0x315070 }
        end,
    },
}
```

The factory supplies uniquely keyed fixed-size item styles once, at admission.
Each visible slot displays the title (application ID fallback) of a live
mapped window from the focus-ordered snapshot. A click focuses the
exact observed window ID and compositor incarnation through the existing
verified focus operation. Position and even identical titles are never identity.
Membership, reorder and title edits invalidate only affected visible panels;
old presses are cancelled on a changed projection. Changes outside the
bounded visible prefix and unrelated geometry changes do not damage panels.
One optional nonblocking same-process Snowman command watch supplies all
outputs; no polling, helper, persistent index or Lua runtime is needed.
Unsupported, timed-out, malformed or lost providers empty the list and stay
failed until restart; other panel controls and resident capabilities remain.
The first snapshot has a two-second deadline. A collection owns its entire
container children declaration and currently supports only WindowItem buttons,
not arbitrary record expressions or actions.

### Workspace collection

A row or column may use Workspaces instead of Windows. For example:

```lua
Row {
    id = 5, width = 240, height = 32, padding = 0, gap = 4, color = 0x202830,
    children = Workspaces {
        limit = 4,
        item = function(i)
            return WorkspaceItem {
                id = 200 + i, width = 56, height = 32, color = 0x303040,
                occupied_color = 0x704030, active_color = 0x217a50,
            }
        end,
    },
}
```

The fixed slots display exact numeric human-owned ordinary or managed workspace
IDs in numeric order. Agent-owned workspaces are excluded. Optional
active_color wins when the workspace is presented on this panel's output;
otherwise occupied_color applies if at least one window is mapped, else the
base color. Both optional colors default to color. A click selects the exact
observed workspace and incarnation with Snowman's verified workspace-focus
receipt, including an empty workspace; it does not nominate a window.
Windows and Workspaces share one joined watch and one atomic revision.
Identity or effective visible style changes invalidate only affected panels;
slot replacement cancels a pending press. Hidden records are bounded out.
No additional periodic timer, helper or interpreter is retained. The same
bounded initial deadline and fail-closed provider policy apply to both
collections.

A tray collection is opt-in and requires the resident's existing
tray capability. It may be a row or column's direct children:

```lua
Row {
    id = 300, width = "fit", height = 32, padding = 0, gap = 4,
    color = 0x202830,
    children = TrayItems {
        limit = 8,
        item = function(i)
            return TrayItem { id = 300 + i, width = 32, height = 32,
                              color = 0x303040 }
        end,
    },
}
```

TrayItems admits at most 12 fixed styles. Active registrations appear in
watcher order; passive items are excluded, and empty slots do not occupy
space. SNI-provided pixmaps or the same bounded named PNG lookup used by the
picker supply icons; missing icons show the item title. The icon is centered
within its fixed/fill cell; text-fit widths are not supported for tray items.
Left and middle clicks send Activate and SecondaryActivate to the registered
unique bus owner. Right clicks and menu-only items prefer an advertised
D-BusMenu in a compositor-positioned XDG popup parented to the exact panel;
when unavailable, ContextMenu remains the fallback. The panel shares the
picker's bounded scrollable menu model and authenticates the current action
before dispatch. The initial panel popup is pointer-only: moving away,
summoning the picker, or retiring the origin dismisses it. Keyboard grab
and outside-click interception are separate work. Coordinates for direct
SNI activation follow the existing surface-local convention. No Lua
callback or persistent index is involved.

A single optional completion descriptor and at most one bounded transient
fetch serve all declared panel trays. Authenticated registration and item
metadata signals refresh the projection, not a periodic poll. Membership
changes retire old targets; input is disarmed until current metadata is
available. Status reports shell_tray_state and shell_tray_count separately
from the watcher registration count. A failed fetch waits for a subsequent
authoritative change rather than retrying in a loop.

The sample is installed under share/wayspot/examples. Only load configurations you trust. File size, heap, Lua instructions and
structure are bounded; IO, OS, package loading, dynamic code loading and
metatable creation are not exposed. Invalid configurations refuse startup
before capability resources are acquired. A panel runtime failure retires its
registry/surfaces and leaves other capabilities running; a shared display loss
retires its graphical roles. Status exposes `shell_panel_state` (disabled,
active, failed), `shell_panels`, `panel_registry`, `shell_presentations` (the current host lifetime) and `shell_lua_bytes`. Restart the resident to
recover failed panels or select a new configuration; no automatic reload or
watcher is provided. An inherited `WAYLAND_SOCKET` cannot be used with shell
configuration. No X11 backend is added.

Build with `-Dlua-link=auto` (default) to use a compatible system
Lua 5.5.1 through 5.5.x development package when present, otherwise build the
pinned Lua 5.5.1 source statically. `-Dlua-link=system` requires the compatible
package; `-Dlua-link=bundled` selects the exact pinned source, suitable for
portable Fleet releases. Callback-free composition retains no Lua interpreter,
but the product is still linked to Lua.

Picker input remains append-only. Ordinary Backspace removes a complete
Unicode grapheme, while an IME delete/commit retains its validated scalar
byte transaction. Preedit is composed for presentation only and never
participates in matching or surrounding committed text. The picker uses
Wattle's retained visual-line geometry for both the displayed caret and
the Wayland candidate rectangle. The empty initial field does not allocate
a visual layout workspace; the workspace is acquired on input and retired
with the picker or its density-specific painter. Unsupported font
coverage is displayed as one question mark per missing grapheme, without
altering the query. Unsupported formatting or layout shows an explicit
diagnostic instead of silently substituting geometry. Window discovery
failure retains its diagnostic when composition is inactive. Snowman's
structured CLI or command refusal preserves its bounded error code and
message in the finder and quoted log; unrecognized or malformed diagnostics
retain the generic failure. A successful empty mapped-window observation
is distinct from discovery failure and has no selectable window.

Build Snowman's isolated test binaries with `zig build -Dxwayland=true desktop-sim-build`
in its checkout. Use the resulting `snowman-scene-reference` as
`SNOWMAN_COMPOSITOR`, with the sibling `snowman` CLI and `snowman-sim-client`.
Use a matching current source revision for all three, including its private
library. The live tests preflight the joined desktop observation or desktop
status before exercising its private headless features.

The opt-in `zig build resident-live` gate uses explicit source-built
`SNOWMAN_COMPOSITOR` and `SNOWMAN_CLI` paths, `WAYSPOT_TEST_SCRATCH` and
`WAYSPOT_PROOF_DIR` directories, and optionally `WAYSPOT_BASELINE`. It owns a
private D-Bus session and two headless outputs; the fixture requires Python
with dbus-python and PyGObject, gdbus, grim, and a matching Snowman build.
Provide the matching source-built `SNOWMAN_SIM_CLIENT` to also exercise the
window finder using real private Wayland keyboard and pointer events.
When `wl-copy` and `wl-paste` are available, this gate also checks opt-in
capture, ownership, limits, contention, idle cost and restart on the private
seat. With `wl-copy --sensitive`, the gate checks the producer trace for
zero requests across idle and restart, then checks that ordinary capture
resumes. The receipt records skips for missing wl-clipboard or missing
sensitive-copy support. `zig build clipboard-live` uses the same private
fixture but runs only the clipboard cases. It requires sensitive-copy
support and checks exact restore without recapturing the restored item.

Wattle Window owns surface, buffer, scaling, keyboard, pointer and IME
mechanisms. Its socket and compositor tests cover those boundaries.
Wayspot's `resident-live` and `shell-live` cover actual product pixels,
input, multiple displays and shared display lifetime; `tray-live` exercises
the product's status-notifier and menu path. Actual IME provider interaction
remains a separate acceptance case.

The opt-in `zig build tray-live` gate uses the same explicit private fixture
paths and the matching source-built `SNOWMAN_SIM_CLIENT`. The Zig
`wayspot-tray-canary` uses a Wattle toplevel and owns a fixed SNI pixmap and a small
DBusMenu with enabled, disabled and nested rows. The compositor's disposable
input actor drives actual pointer and keyboard events; every accepted action
has an exact JSON receipt and a color change witnessed in the real toplevel.
The fixture covers left/middle/right activation, menu dismissal, keyboard and
nested selection, context-only fallback, and removal/re-registration. This
is a 1x two-output private Snowman test, not physical tray qualification.
`zig build tray-canary` builds the standalone test artifact in `zig-out/bin`;
it requires the private fixture's explicit runtime and bus and exits when its
control pipe closes. Ordinary `zig build check` compiles it and audits its
source without connecting to any desktop. Neither artifact nor test input
commands are installed by the product build.

### Application picker

Build the Wayland SHM graphical UI with `zig build`. Both standalone and
resident picker/notification roles use this backend. The picker uses
Wattle drawing, text, and small retained PNG/ARGB icon textures on a staging
canvas. Wallpaper uses Wattle drawing and image decoding; notifications
use Wattle drawing and text directly in the admitted SHM buffer.
The product selects the CPU-only Wattle graph, with no SDL link,
EGL specialization or runtime fallback. The resident-live fixture checks actual role pixels,
independent retirement, original application launch environment and window
focus. An explicit baseline executable permits matched picker-only and
full-resident comparisons.

Run the default graphical picker:

```bash
wayspot
```

The picker has a slim status bar above search, followed by the familiar
fourteen result rows. The bar displays the local date and 24-hour time, and
currently registered StatusNotifier application icons when a watcher is
available. The clock updates at the next minute while the window is open.
It uses the existing picker renderer and does not start a separate desktop bar.
On layer-shell-capable Wayland compositors (including Snowman), the picker is a
centered **overlay surface** with exclusive keyboard focus while visible: no
XDG toplevel, window decoration, or tile slot. It is summoned and dismissed,
not dragged as a normal window. Wayland owns input and output scaling;
Wattle rasterizes the admitted CPU pixels. The first useful frame remains the
latency target.

Applications are discovered directly from the current XDG application
directories. Ordinary typing filters the current list; selecting a row launches
the application and exits the picker.

The same picker can find current windows without becoming a resident taskbar.
On Hyprland, press `Tab` after the first frame to read one bounded
`hyprctl -j clients` snapshot. `Tab` returns to applications. Window rows span
current workspaces and monitors; they use Hyprland focus-history order when
available and show workspace as location metadata. `Up` and `Down` select,
typing filters, and `Enter` focuses the exact selected address using
the Hyprland 0.56+ Lua dispatcher `hl.dsp.focus({ window = "address:<id>" })`. Wayspot then checks that
`hyprctl -j activewindow` reports that same address. The UI first retires its
exclusive layer and receives a bounded display sync.
On Snowman, `Tab` reads one `snowman desktop get --mapped` observation,
including mapped hidden and unpresented windows and the human's focus history.
Selecting a window retains its exact numeric ID and desktop incarnation,
retires the picker surface and receives a bounded Wayland sync before
`snowman window focus ID --expect-incarnation INCARNATION`. The guarded
command refuses a replaced compositor; it never focuses a reused ID.
This finder requires a Snowman generation supporting joined desktop
observations. Roll out or roll back the two products together; no legacy
discovery fallback is performed.
Greedy is the compositor default; no membership changes or alternative-target
fallbacks are performed by Wayspot. A successful receipt must name that ID
and confirm both keyboard and pointer focus. A refusal is reported with a
notification (using the existing detached launcher, so the notification
service may be owned by this same resident). Row clicks select on matching
button release, not button-down. `Escape` closes either mode.

Window rows reuse the icon of one unambiguous matching desktop application,
then show the current title and workspace. Where a workspace has multiple
windows, a deterministic geometry ordinal such as `2/5` is also displayed.
Hyprland's client snapshot does not supply viewport-direction classification,
so Wayspot does not invent offscreen/clip markers. Windows with no safe application
identity match retain their text labels.

The window finder selects its backend by an exact `XDG_SESSION_DESKTOP`
match (`Hyprland` or `Snowman`), not a desktop compatibility list or compositor
signature. The finder is lazy: opening the application picker does not start a
compositor CLI, cache windows, or run a persistent watcher. When Hyprland CLI
observation or focus fails, the window finder reports the failure without
focusing another target. Discovery failure remains visible in window mode; focus refusal after
dismissal does not reopen the picker or retry. The two on-demand observations are not a joint atomic snapshot. The
finder is bounded to 128 windows; oversized or malformed replies refuse
rather than silently dropping windows. No backend substitutions occur.

The same application data is available from the CLI:

```bash
wayspot apps
wayspot apps terminal
wayspot "Firefox"
```

The last form launches one exact application name or desktop id.

### System tray

The StatusNotifier watcher must remain available while the picker is closed,
because applications register their items over the session D-Bus. Start the
small, windowless resident alongside your Hyprland session:

```bash
wayspot tray
```

The picker reads tray items **after presenting its first frame**, loads their
bounded pixmaps or named icons, and refreshes the tray while it is open.
Left and middle click send standard activation methods. Right click, or an
item that primarily represents a menu, opens its D-BusMenu inside the picker
when available; otherwise Wayspot asks the application to show its context
menu. The shared menu owner requests AboutToShow before fetching each opened
parent, sizes each menu to its contents and scrolls only when its available height is exceeded, over up to 128 admitted
rows (256 raw children), and reports overflow instead of retaining a silent
prefix. Separators and disabled items are non-actions; hidden rows are not
presented. Open menus subscribe to the exact unique owner's layout and
property signals and retire on owner loss. Revalidation before dispatch
refuses changed menu choices; only the advertised item ID is sent.
No tray icon database is stored,
and an unavailable watcher never prevents the application picker from opening.

### Notifications

Own the freedesktop desktop-notification interface:

```bash
wayspot notifications
```

Wayspot presents the newest notification as a noninteractive **top-right
layer-shell surface**, never a tiled window, and retains notification history for
30 days. History is available from the picker at `/notifications` and from the
CLI:

```bash
wayspot notifications history
```

Notification history is durable product state. It is not a cache of an
external authority.

The notification service advertises `body` and `sound`. By default the
newest admitted notification in an intake turn plays the desktop theme's
`message-new-instant` event through libcanberra. A valid `sound-name` hint
selects another theme event; `sound-file` selects a local absolute regular
file (up to 16 MiB). Boolean `suppress-sound` takes precedence over both,
so applications that play their own alerts can avoid double playback.
Invalid explicit audio is silent, not an unexpected default chime.
Malformed or duplicate supported audio hints are refused. Unknown
optional hints remain ignorable.

Sound belongs to the notification generation, not to a redraw or history
record. The next notification, close, expiry or service retirement releases
the old context and any borrowed sound-file descriptor. There is no new
resident, external sound command or sound queue. Playback is asynchronous;
initial audio-driver connection and decode admission are library
calls, not a proven bound against a stalled audio server. Audio failure is
logged without refusing the accepted visual notification. No claim of
action buttons, body markup or other unimplemented optional capabilities.


### Wallpaper

Run one wallpaper resident over a directory of PNG/JPEG images:

```bash
wayspot wallpaper ~/Pictures/wallpapers
```

Request an immediate rotation:

```bash
wayspot wallpaper rotate
```

Wallpaper accepts PNG and JPEG only. The shared Wattle decoder validates
complete admitted files before returning its owned RGBA8 allocation.
Wayspot composites it over black in place and borrows the resulting
XRGB8888 pixels for centered linear cover scaling. The decoder limits
include the existing 64 MiB encoded size, 16384-pixel side and 67108864
pixel extent, plus 512 MiB simultaneous decoder allocations (including
metadata and output) and 32768 structural chunks/markers. Unsupported
or malformed images, including files outside these stricter codec
subsets, are refused without replacing the published wallpaper.
Zig scaling uses pixel-centre sampling and round-half-up channels;
PNG matte and interpolation rounding can differ from SDL by a channel
level. No additional wallpaper extensions are enabled.

Wallpaper discovery is fresh at process start. Wattle owns one connection
and presents one persistent background layer per current output. Wayspot
reads Wattle’s committed output size and the layer’s configured destination. Output coordinates, workspace state,
window focus and input events are irrelevant. Unchanged configure events are
acknowledged without republishing. Rotation replaces immutable buffers, not
surfaces or connections; adding/removing an output affects only its layer.
An explicitly closed layer on a still-advertised output is retired and retried
after five seconds, or sooner on explicit rotation or changed output geometry.
A lost transport reconnects to the selected endpoint; protocol faults are not
treated as ordinary disconnects.
The selected encoded image is retained for output changes, even if the file
is removed. Failed image preparation preserves the current content.

The hourly deadline sleeps when no outputs are available. On return, a due
rotation runs once rather than catching up. A manual rotation without an
available output is refused. The authenticated per-display rotation socket
uses `XDG_RUNTIME_DIR` and `WAYLAND_DISPLAY`; no Hyprland IPC is required.

The opt-in real Wayland gate uses isolated Snowman, Foot and grim. It checks
actual background role/attachment identity, pixel colors across rotation and
fullscreen exit, fractional scale, output removal/re-add, zero-output idle
cost and cleanup. Long physical-session endurance is a separate acceptance
obligation. Wallpaper portability does not imply that the picker/window-finder
and tray workflows are compositor neutral.

### Command grammar and shell completion

The public CLI is declared once in `src/cmd.zig` using the pinned
[cli-mod](https://github.com/LaurenceGuws/cli-mod) package. That declaration
drives admission, contextual help, machine-readable discovery and completion.

```bash
wayspot --help
wayspot help clipboard watch
wayspot __cli_describe_v1
source <(wayspot completion bash)
```

The completion generator also accepts `fish`, `zsh`, `nu` and `pwsh`.
See the pinned cli-mod documentation for registration in each shell. Wayspot
does not edit shell profiles. Zsh uses its completion system;
Nushell uses Bash for bounded provider capture.

The zero-argument picker remains direct, and unreserved root arguments still
select an exact application name or desktop-file ID. The root now reserves
`help`, `-h` and `--help` for help; use the desktop-file ID if an application
has a reserved name. Contextual help is available through `wayspot help PATH`.
Invalid public command syntax returns exit status 2 with a diagnostic on
stderr and a contextual help hint where applicable. Successful help, scripts
and data remain on stdout. The private discovery/completion wire failure
contract remains separate.
Literal positional commands retain their input exactly: for example
`wayspot apps --help` searches for the text `--help`.

Completion discovers the current catalogue on demand. It replaces only the
active token, preserves already-entered terms, suggests IDs for ambiguous or
reserved application names and never admits fuzzy direct launches. Explicit
`apps` searches may also offer ranked fuzzy suggestions when no prefix match
exists; shells can further filter them. Wallpaper and clipboard watch use
bounded directory completion, and resident also completes config file paths.
Clipboard directory suggestions require an absolute prefix. Runtime privacy
and ownership checks still apply. Oversized directory results fail without
partial output. No completion request starts a desktop capability.

The shared adapters have documented literal-token and cursor
boundaries. In particular Nushell cannot see a hidden mid-token suffix; use
end-of-token completion there. The private launch helper is not advertised.

## Installing on Arch Linux

An AUR-style VCS package is maintained in [`packaging/arch/PKGBUILD`](packaging/arch/PKGBUILD).
It installs the binary, desktop entry, icon, Bash completion, and dependency licenses.
Wayspot requires the official Zig `0.17.0` compiler. The VCS package downloads
that exact Linux x86_64 compiler as a checksum-verified build source, rather
than depending on an outdated distribution compiler or Zig's moving `master`.

For a manual package build, from the packaging directory:

```bash
makepkg -si
```

The package is named `wayspot-git` and provides/conflicts with `wayspot`, leaving
a clean path for a versioned `wayspot` package once the compiler baseline and a
release tag are stable.

## Building

Wayspot is developed and tested with official Zig `0.17.0` on Arch Linux, also
recorded in `.zigversion` and the Zig package manifest. The pinned
[Wattle](https://github.com/LaurenceGuws/wattle) Zig dependency owns
CPU drawing, bounded raster decoding and the exact Howl Text and font
snapshots. Wallpaper also uses Wattle Window for output discovery,
background layers and static buffer publication.
Notifications and picker use its render and UI modules; the picker
also uses the shared bounded image decoder and transparent resize. The
Wattle dependency is explicitly CPU-only; its legacy comparison graph
is not a Wayspot build or test dependency.
The pinned cli-mod dependency owns command admission, discovery, help and
shell registrations. Wayspot owns capability execution and application ranking.
System FreeType and HarfBuzz provide text support. Wattle Window owns
production UI presentation and seat input; Wayspot owns behavior and uses
D-Bus for desktop services.
The clipboard trial also links system SQLite 3. Notifications link system libcanberra
and use the freedesktop sound theme.
`zig build test` runs product and Wattle tests. No sibling checkout is
required. The build uses LLVM for the Wayspot executable,
source tests and tray canary.

An opt-in [Zig 0.17.0 failed-spawn ownership patch](patches/zig-0.17.0/README.md)
addresses a confirmed child/pipe leak in the pinned standard library.
The patch has dedicated regression tests and an isolated-library build recipe;
the normal build and package do not automatically select the patched library.

Normal desktop build (`ReleaseSafe`):

```bash
zig build
```

All product painting uses the CPU renderer. Wayland owns surfaces,
scaling, input and presentation. All
external commands and application launches inherit the original session
environment unchanged.

Wayspot deliberately defaults to an optimized build with runtime safety checks.
Use an explicit mode when debugging or measuring the fastest release shape:

```bash
zig build -Doptimize=Debug
zig build -Doptimize=ReleaseFast
```

Run the complete test suite with:

```bash
zig build test --summary all
```

Run the normal repository health gate with:

```bash
zig build check
```

It checks Zig formatting and runs the full tests (including the standalone
wallpaper-catalog tool and isolated CLI contract). `zig build audit` is a separate
ruleset-3 gate enforced by `check`. The Git-backed scope in `.zig-audit.json`
includes all tracked and unignored untracked Zig source. New owned Zig
files are checked automatically.
Intentional sharp constructs require exact source-local acknowledgements;
vendored dependencies retain their own qualification boundaries.

`zig build native-completion-test` exercises actual completion insertion and
execution receipts in Bash, Fish, Zsh, Nushell and PowerShell using disposable
XDG facts. An optional `WAYSPOT_BASELINE` binary enables compatibility comparisons
in the CLI contract test. `zig build cli-picker-live` compares matched real
first-frame latency and resident picker lifetimes against that baseline on an
explicit private Snowman reference, with the same environment contract as
`resident-live`. Neither gate modifies an installed desktop.

## Scope

Wayspot's window finder supports Snowman and Hyprland. The picker,
notifications and wallpaper use
Wayland layer-shell and do not require Hyprland. Wayspot is not a compositor
abstraction, plugin platform, general search framework, or full desktop
environment.

New tools are welcome when they solve a real desktop problem without damaging
the properties that make the existing tool pleasant to use: immediate
interaction, disposable derived state, and cheap residency.

See [`DESIGN.md`](DESIGN.md) for the durable engineering constraints behind
those properties. [`DOMAIN.yml`](DOMAIN.yml) records the current accepted
product surface.

## A short history

Wayspot began as a Spotlight-style launcher while I was learning Zig. The first
attempt tried to defeat launcher startup latency with the familiar toolkit:
resident GTK state, asynchronous refresh, caches, and an IPC summon path. SDL
made most of that unnecessary because a fresh window could simply start
fast enough.

The project then grew arms and legs. Once a resident process existed, owning the
freedesktop notification bus was useful. Wallpaper and other desktop experiments
followed. Eventually the project approached the same complexity that had made
larger learning projects exhausting, including substantial derived state and
migration concerns.

The current implementation came from deliberately cutting that shape back. The
lesson was not that Wayspot must remain tiny at any cost. It was that complexity
has to buy something visible to the person using the desktop. If rediscovering
current reality is already fast enough, persistent indexes are a liability. If
SDL starts fast enough, an extra launcher daemon is a liability. Sharing the
already-required desktop utility resident is different: its ownership must
remain simpler and its cost measured.

## License

Wayspot is released under the [MIT License](LICENSE), a small gift to the Linux
ecosystem from Captain and crew.
