# Wayspot design

This document records the durable product constraints behind the current source
shape. It is intentionally shorter and more stable than an implementation plan.

`README.md` explains the product. `DOMAIN.yml` lists the current accepted
surface. Source comments and tests own implementation-specific invariants.
Historical rewrite records under `rewrite/` explain how particular decisions
were reached, but they are not current product or workflow authority.

## 1. The picker latency is sacred

Wayspot exists because launcher latency was perceptible. The zero-argument app
picker is therefore the primary product path.

Changes touching startup should preserve these properties:

- the direct standalone path and resident summon both discover fresh applications;
- unrelated modes do not add work before the app picker;
- application discovery has no dependency on notification or wallpaper state;
- input is enabled before the picker waits for user interaction;
- the first useful frame is presented before nonessential icon work;
- optional window finding starts no compositor CLI and parses no window state
  until the person explicitly switches to it after the first frame;
- queued user input takes priority over decorative background work;
- startup latency is measured when the critical path changes.

The accepted shared resident avoids a second long-lived launcher owner. Its
summon endpoint does not justify a startup cache or pre-indexer. Measure both
summons with no UI connection and summons while a sibling surface retains it.

## 2. Rediscover external facts instead of persisting shadows

The default rule is:

> Own state that Wayspot creates. Rediscover state that somebody else owns.

Examples of external facts:

- installed applications and their desktop entries;
- icon files and themes;
- monitor, workspace, window, and focus facts exposed by the supported native compositor CLI;
- wallpaper files in a configured directory.

These should normally be read from their real authorities when needed. Wayspot
may build bounded process-local representations for the lifetime of an
invocation or resident process, but it should not persist a second derived index
merely to make cheap discovery cheaper.

This rule is valuable for more than simplicity. A fresh Wayspot process should
be correct against the machine as it exists now. Installing an application,
removing one, changing an icon, or changing monitor topology should not require
cache invalidation, schema migration, or repair of historical Wayspot state.

Persistent state is appropriate when persistence is itself part of the product.
Notification history is retained because Wayspot promises notification history.
If another feature eventually owns durable user choices, those choices may also
be persisted deliberately.

Migrations are therefore a strong signal to ask whether the persisted state is
actually Wayspot-owned product data or merely a cached copy of external facts.

## 3. Resident processes must be cheap

Notifications, wallpaper and the tray watcher are resident because their jobs require continuous
ownership. Residency is not a general optimization strategy.

For resident modes:

- idle CPU should approach zero;
- memory and mapped-resource cost should be measured, not guessed;
- waits, queues, buffers, retries, and retained data stay bounded;
- the process owns its own lifecycle and cleanup;
- external desktop churn must not silently kill the resident;
- replacement of an existing desktop utility should provide a meaningful
  resource or ownership win.

A low-level implementation can still have expensive platform mappings. For
example, SDL/Wayland/GPU presentation may make RSS look much larger than the
private working set. Use appropriate measurements such as PSS and private dirty
memory when evaluating a resident rather than optimizing a misleading number.

## 4. Scope does not define mission

The clipboard retention trial uses one watcher loop for the foreground
command and opt-in resident capture. A directory lock admits one owner.
The resident starts a single joinable thread with its own Wayland
connection, SQLite handle, restore endpoint and transfer state. The main
loop observes only atomic capture status and remains responsive to input
and commands during slow transfers and synchronous commits. Only the main
thread consumes process signals. Closing its private stop pipe wakes the
watcher before join. The configuration outlives both the picker and watcher.
No clipboard connection is opened when capture is disabled. Capture is opt-in and read-only with
respect to the Wayland selection. Each transaction becomes history only
after EOF and successful retention checks. The initial regular selection
is a snapshot. Ignore it on every bind. Repeated copies change recency,
preserving the pin and original expiry. A clear cancels any in-flight transfer.
Only an explicit user action may ever restore a saved entry.

The watcher owns the regular selection after restoration.
The picker sends a displayed row key and monotonic click time over a
separate same-UID socket scoped to the display and private directory.
A stale click, changed row, busy capture or disconnected requester cancels
preparation. Stage into an anonymous file, checking chunk continuity,
length and any stored fingerprint. Service Wayland between chunks and
release SQLite before waiting for a compositor round trip. Recheck identity
and expiry before issuing one set_selection. Count success only after the
exact per-publication marker returns on the regular selection and the
following sync completes. Never capture that echo. The protocol cannot
make the final handoff conditional on the previous selection still being
current. Do not replay a lost receipt or clear a replacement selection.

Each source owns bounded independent nonblocking paste readers. Cancellation
releases the readers and file. A published selection has its own lifetime
independent of the saved row, its pin, and the picker.

The clipboard picker opens an existing private history on demand. Pins
precede ordinary copies and both groups obey expiry, count and byte limits.
An edit checks the displayed identity, generation, pin state and age in
one SQLite statement. A stale or busy operation cannot target another row.
The UI owns one bounded snapshot and a page of thumbnails. Workers own
their connection, input and wake descriptor, and hold no picker pointers.
Dismissal releases the UI interest immediately. An accepted edit may finish
after dismissal. No read transaction crosses input, image decode or drawing.

Wayspot has four established product modes:

1. `apps` - the default application picker and direct CLI app access;
2. `notifications` - freedesktop notification ownership and retained history;
3. `wallpaper` - per-monitor background surfaces and rotation;
4. `tray` - a small windowless StatusNotifierWatcher capability. Icons, menus
   and user actions live in the on-demand picker, not a persistent panel.

The local clock is part of the picker header; optional shell panels use one shared native minute timer, not a separate resident. Tray
discovery follows the first useful frame and never blocks its presentation.

The application picker may switch on demand into a global window finder that
strengthens its original job without becoming a taskbar. On Hyprland, the
finder reads one bounded `hyprctl -j clients` snapshot only after explicit
activation, keeps no resident watcher or persistent window shadow, and
uses exact native window addresses with Hyprland's `hl.dsp.focus` Lua dispatcher and
subsequent `hyprctl -j activewindow` verification. The native UI retires
its exclusive role and fences destruction before dispatch, as on Snowman.
Workspace/monitor remain
location metadata rather than nested navigation. Focus recency is read only
when the backend supplies it; workspace-local geometry may be rendered as
a deterministic position such as `2/5` without changing focus order.
No viewport-direction semantics are fabricated when unavailable.

Snowman discovery uses one bounded joined desktop observation on entry to
window mode: mapped windows and the human's MRU history at one revision.
Scene participation is not a claim of unobscured pixels. The picker retains
exact session-local IDs and their compositor incarnation, including hidden
and unpresented windows. Selecting a
Snowman row ends the picker lifetime; a bounded server sync on its original
native connection proves that the role and surface destruction were processed
before issuing the compositor's greedy focus command. Validate the exact ID
and both native focus flags. Failure produces a notification without waiting
for our own notification service, retrying, or guessing a different target.
The focus command carries the retained incarnation and refuses replacement
of the compositor even if the numeric ID was reused. Snowman still owns
presentation, pointer placement and the authority to reject a stale ID.
A missing joined observation fails closed; no legacy discovery fallback.
This remains part of the picker rather than becoming a resident taskbar.

That makes Wayspot useful as a small Hyprland desktop toolbox, but the toolbox
shape came after the original launcher problem. Adding another desktop tool does
not redefine the primary latency requirement or justify a generic framework.

The picker and notifications use native Wayland layer-shell rather than
XDG toplevel decorations or compositor-specific floating exceptions. The
picker is a centered keyboard-exclusive overlay, summoned on the target
output rather than dragged as a normal window. Notification banners use
noninteractive top-right surfaces and reserve no tile space. Wallpaper uses
the same protocol family for its per-output background surfaces.
Snowman is the intended sole product target once mature; Hyprland remains
supported during that transition. Prefer specialization at real compositor
boundaries such as window discovery and focus. Shared protocol behavior has
no reason to specialize.

Both standalone and resident invocation use native SHM. Wallpaper uses
Wattle's native renderer and shared bounded decoder; the notification
banner and picker use the native renderer and text painter. The picker
prepares its bounded PNG and SNI ARGB icons with the shared native image
and RGBA resize contracts. The product and its native integration
fixtures link no SDL code. No backend
fallback, EGL vendor override or compositor plugin is introduced. One
on-demand visible-session connection
owns at most one picker and one notification plus one panel per admitted output,
with at most three buffers per
surface across all extents. A frame callback permits presentation pacing;
only wl_buffer.release permits writing into an already-submitted buffer.
Invalidations coalesce while either fence is outstanding. Paint receives a
scoped writable borrow; failed paint cancels it before attachment. Surface
retirement abandons mappings without waiting for release and clears callback
contexts; an asynchronous display sync fence can establish dismissal before
native focus. The resident drains each role's own input without discarding
its sibling's events, and releases the connection only after both transient roles and the optional panel registry retire.

The native surface keeps layer configure dimensions in logical coordinates.
Fractional-scale v1 and viewporter are used together: round physical extents
in protocol 120ths, keep the wl_surface buffer scale at one, and commit the
logical viewport destination with the buffer. Until a fractional preference
arrives, use the core surface preferred integer scale, then the greatest
committed integer scale of entered outputs, then 1x. Output scale changes
become visible to this owner at wl_output.done; output removal releases its
object and membership. Each surface has its own effective scale. An initial
frame need not wait for a fractional preference that may follow mapping.
Invalidations and scale changes coalesce behind frame/release fences; no
more than three buffers of at most 16 MiB each are retained per surface,
including stale sizes. Reject invalid or oversized physical extents before
allocating. The supported scale numerators are positive and at most 960;
wl_output versions before 3 are not bound. Paint receives both logical and
physical extents and the exact scale, so text can be rasterized at native
pixel density without changing the widget or input coordinate space.
The mixed-density live gate changes a mapped picker through 1.5x, 1.75x, 2x,
1x and 1.5x while keeping an independent 1x banner alive. No role is remapped.
The native input owner selects the exact local seat for the session: `seat0`
on Snowman, `Hyprland` on Hyprland (verified on 0.57.2). Private/agent seats
are not merged; no arbitrary seat fallback. Seat capabilities create
and retire the corresponding keyboard and pointer objects. Keymap FDs are
owned, read with an exact 1 MiB maximum and closed even on error. XKB state
uses compositor modifier/group masks and the Wayland keycode offset; inherited
held keys do not produce presses. Key events carry symbols, modifiers and
bounded direct UTF-8. One optional monotonic repeat deadline belongs to the
visible event loop. Process real readiness and queued transitions first;
late wakes emit at most one repeat and schedule from now. Use the current
modifier state, cap the compositor rate at 100 Hz, never repeat Tab, Escape
or Enter, and cancel on release, focus loss, keymap/rate change or retirement.
The locale's XKB compose table is loaded on first editable keyboard focus,
not for a banner-only connection. Compose consumes its sequence and emits
one UTF-8 result; focus loss resets it. The pointer uses surface-local logical coordinates;
matched releases cannot cross focus or role lifetimes. Adjacent motion can
coalesce, but never across key, button, focus or scroll transitions. Scroll
frames prefer value120, then discrete detents, then continuous distance (ten
logical pixels per detent); each detent moves three rows, at most eighteen
per frame. The 128-event queue reports overflow rather than dropping a
transition. Retiring a surface discards its queued input and cancels its
focus without altering a sibling. The private real-input gate delivers
native key and pointer events to a 1.75x picker through Snowman's existing
virtual-input fixture, through the native Wayland input owner. The cursor uses the
latest pointer enter serial with cursor-shape v1 when available; otherwise
one immutable 48x48 ARGB SHM buffer represents a 24x24 logical arrow at 2x.
It is not repainted or animated, and retirement never waits for its release.
The real input fixture witnesses cursor-inclusive and cursor-free pixels.

Text-input-v3 binds only the selected seat, enables the editable role on
text-input focus, and exposes bounded 256-byte preedit/commit strings,
deletion lengths and validated UTF-8 cursor offsets as a single done batch.
An unmatched done serial still carries edits but forbids a surrounding-state
update until a matching serial. Leave and retirement discard pending edits.
Ordinary compositor-forwarded keys remain authoritative: do not suppress
all keyboard text just because a text-input manager exists, and do not
synthesize a key from an IME commit. IME edits cancel repeat and local
compose. The picker consumes the edit batch atomically in its append-only query,
keeps preedit outside application matching, draws its cursor/underline, and
publishes surrounding text and logical cursor geometry after matching serials.
Snowman currently lacks the text-input manager, so this path has wire/editor
proof, not end-to-end IME acceptance.

The picker owns one tight XRGB staging canvas at the current physical
extent. Its native renderer, density-specific text painter and retained
glyph/icon textures remain stable across redraws. After ending the frame,
copy validated disjoint rows into the admitted SHM buffer. Density changes
retire the old textures, painter, renderer and canvas before rebuilding.
The 192 glyph slots and at most 14 application plus 12 tray icon slots share
a bounded renderer, with a 16 MiB individual texture limit and aggregate
16 MiB plus 26 times 176x176 RGBA bytes. Icon sizes round 22 logical pixels
by density, capped at 176 physical pixels. PNG admission keeps the existing
encoded and decoded dimension limits, with 32 MiB decoder live allocation
and 4096 chunk limits. Decode and resize scratch retire after upload.
The first useful frame precedes deferred application icon loading and tray
fetch. Missing or rejected images do not acquire a retained texture. The infrequently redrawn banner instead draws directly into the
admitted buffer and retires its native renderer and text resources before
submission. It owns one synchronous Wattle frame, a density-specific
painter and at most 192 cached glyph entries during each paint, with a
16 MiB aggregate texture payload cap. No font or texture owner persists
between paints. Failed paints abort the frame and return the error; the
presenter cancels that acquired buffer instead of submitting it.
DPI changes use native font density without changing logical
geometry; wrapped banner line heights are logical too. No buffer is written
while the compositor owns it. Both roles share the on-demand native display;
each role retires its CPU resources before its lease, with no process-global
renderer cleanup. Newest notification content invalidates the existing role;
expiry is independent of configure, frame and release fences. A click-down
may dismiss the currently submitted generation, not an undisplayed newer
one. Banner failure does not terminate D-Bus service or extend the deadline.
The native connection and repeat wake join the resident's existing sequential
poll loop; frame/release backpressure, tray completion and deadlines drive
drawing. No extra renderer worker or periodic polling timer. Wayland does
not expose global layer coordinates; native SNI activation uses local
coordinates when no global position is available. Product fixture pixels,
application launch, window focus and independent role lifetimes qualify on
private Snowman; physical and Hyprland acceptance remain separate.

The pinned native Wayland snapshot carries a six-site raw Linux errno fix
for libc-linked executables, with its retirement criterion in UPSTREAM.md.

### Snowman cooperation control surface (accepted, outstanding)

The concrete cooperation GUI is a required part of the full Wattle
migration, not a currently shipped fifth mode. Captain clarified this
on 2026-12-11 in Snowman's D89. The old compositor bitmap card is not
the architecture to copy. Snowman owns canonical agents, requests,
accepted scopes, leases, authority, decisions and input/consent fences;
Wayspot owns the concrete user-facing form through its existing Wattle
UI and native Wayland surface/input owners. Wattle supplies reusable
UI/rendering primitives, not policy. No new persistent state shadow,
generic form framework, process manager or speculative Hyprland analogue.

The first useful form must let the operator inspect actual pending
requests and armed scopes, manually open/dismiss, and perform exact
accept/reject/return operations with visible refusal and stale-item
handling. Snowman must admit the real control/consent route; presentation
alone grants no authority. Preserve CLI control, essential compositor
fences and clean UI retirement. Resolve the old optional auto-prompt
semantics deliberately. Exact activation, presentation and action
contracts remain implementation design work. The owner-local Snowman
D89 decision is the source of control policy, not a second policy here.
Keep the default picker fast and resident cost measured; allocate only
what the concrete surface needs. Workspace previews, relationship
editing, grant-state attention/repair and reuse for sharing are later
growth directions, not prerequisites for this initial form.

This scope is accepted but not implemented or qualified. Current
DOMAIN.yml continues to describe the shipped modes. Full Wattle
migration acceptance must include the cooperation GUI; Snowman's
single product renderer does not close that obligation. Sequencing
belongs in the Snowman Workstream; no implementation or installation
is implied by recording the commitment.

## 5. Direct code is a means, not the product

The current implementation favors direct data and control flow, explicit
resource ownership, bounded storage, and narrow native boundaries. Those are
good fits for a small desktop utility, but they are not ends in themselves.

Use abstractions when they make the real product easier to understand or make a
real invariant executable. Do not create them merely to satisfy a preferred
architecture vocabulary.

Likewise, defensive tests are valuable when they protect behavior that matters.
The most elaborate failure transcript is not more important than preserving an
instant picker, correct fresh discovery, or a cheap idle resident.

## 6. External events are facts, not invented user intent

Resident features should distinguish a change in external reality from an
unrelated desktop event.

The wallpaper resident is the clearest current example. Monitor add/remove and
configuration changes can require a new set of Wayland surfaces. Focusing a
monitor, changing workspace, or focusing a window does not mean "choose another
wallpaper". The current wallpaper round remains unchanged until its own rotation
policy or an explicit rotate request changes it.

Keep such subsystem invariants close to their source and tests. They belong in
this document only when they illustrate a durable product boundary.

## 7. Known tradeoffs are allowed to remain small

The picker retains a fixed `720x520` logical layout, with density-specific
CPU rasterization at the admitted physical extent. The staging canvas adds
one bounded copy so ordinary redraws retain glyph and icon textures. The
banner instead paints directly into the borrowed buffer. Native Wayland
input remains logical even at fractional scale.

The banner now composes Wattle `Canvas` views by value. A child retains its
requested parent-local origin and intersects its clip with every ancestor;
it neither allocates nor owns another pixel buffer, renderer, surface or
command list. A draw borrows the live native renderer frame and text
painter, with the clip carried by the canvas value. The presenter still
owns the admitted SHM frame; Wattle maps the fixed 420x120 logical layout
into that physical extent. The native banner pixels are checked against
independent absolute-region drawing at fractional densities, including
odd stride and letterbox padding. Legacy SDL glyph placement and blend
rounding are not a byte-exact visual oracle for native drawing. This is spatial composition, not a retained widget
hierarchy or a commitment to any particular redraw/cache strategy. Introduce
more primitives only when the picker or banner actually needs them.
The picker toolbar now uses that same spatial contract for its clock and tray
slots. Filled regions and borrowed textures preserve requested geometry even
when an ancestor clips them. Tray painting and pointer admission share the
same toolbar-local half-open slot rectangles; icons, menus, clock facts and
activation still belong to the picker. Six-density byte comparisons cover an
empty and fully populated tray, including transparent textures and missing-icon
fallbacks. No retained widget tree or generic input dispatcher is introduced.
The menu and result list share Wattle `RowLayout`: a logical rectangle,
row pitch and trailing paint gap. Pointer hit testing uses the same slots
as row composition. The result list preserves its two-pixel clickable gap;
menus have no gap. This primitive owns no data, selection or scroll state.
The concrete Wattle `Menu` widget adds its own hover/keyboard position.
The picker owns fetched rows, enabled-action checks, the originating tray
item and all D-Bus effects in one optional `OpenMenu`. Replacement and
retirement discard navigation with the corresponding protocol snapshot.
Disabled menu rows remain navigable but cannot invoke an action. Result
selection, search, scrolling and matched button release remain picker policy.
The result painter borrows a Canvas child for each visible row and its
icon/text columns; even a long application name cannot escape its row and
paint over the scrollbar. Six-density absolute-reference pixel tests cover
every result form, selected and unselected, including label containment.
The concrete Wattle `TextField` value owns field and committed-caret
geometry. It borrows display text, committed text and preedit for drawing;
the picker still owns the editor, matching, focus and IME protocol state.
The same field geometry anchors the IME cursor rectangle before conversion
to configured logical surface coordinates. Canvas preserves fractional
text positions, preedit markers and scrollbar thumbs inside inherited
integer child clips; malformed fractional coordinates are rejected before
rasterization. Independent absolute-coordinate pixel tests cover these
paths at six densities. Only the presenter clears the destination, owns
native rendering resources and commits the admitted SHM frame. `tray-live` exercises
actual UI/Wayland/D-Bus behavior. No retained label copies, general event
dispatcher or separate widget surfaces.

The drawing primitives, text painter and concrete menu/search field now
live in the independent Wattle source module. Wayspot pins its exact Git
revision and package hash, uses native render, UI and image modules for
all product painting, and runs the selected native dependency test graph.
Wattle's preserved reference build remains independent. Wayspot's own C
wallpaper protocol shim links generated layer-shell, viewporter and
xdg-shell definitions from the existing pinned protocol inputs. No renderer
provides protocol symbols. Wallpaper decode borrows the original Wattle-owned normalized
XRGB allocation, never another full decoded copy; cover buffers keep
their product-owned immutable publication lifetime. Presentation, native
input, tray protocol, wallpaper selection/rotation, discovery and
application actions stay here.

Retention is an independent presenter policy, not a requirement of the
spatial composition API. A measured experiment against the actual picker
painter (fixed app, icon, clock and menu facts; three densities; 25,920
frames) compared immediate drawing, retained shaped glyph runs, partial
repaint of the existing staging surface, and both combined. Partial repaint
cut hover draw-plus-copy CPU cost by 73–82% and clock updates by 79–86%;
query, scroll and menu changes conservatively repainted the whole surface.
The bounded 165,408-byte shaped-run cache had smaller, inconsistent gains.
These are isolated CPU rendering measurements, not real presentation latency
or a full retained command-tree comparison. The experiment did not establish
a production invalidation contract and neither prototype ships. Prefer
optional dirty-region painting in the existing presenter over per-widget
pixel buffers or a required retained command tree. Preserve full SHM buffer
copies until per-buffer contents and release lifetimes justify another
change. Keep the present immediate path as the correctness reference.

## 8. Shared resident ownership

The picker, notifications, wallpaper, tray watcher and optional clipboard watcher share one
individually configurable Zig resident. This supersedes the fresh-process-only
requirement; the standalone entrypoints remain for compatibility. Preserve fresh application discovery and
independent capability lifecycles. Prefer one sequential state owner, native
readiness and real deadlines; introduce bounded concurrency only for proven
blocking external work. Picker surfaces and transient resources may be
retired independently of the resident. Do not restore the discarded Rust UI
or create a general capability framework.

The shared main-thread UI owner acquires one native connection on its first
surface lease and releases it on the last. CPU drawing resources retire
before the corresponding lease is released. Every external application and CLI receives the
original entrypoint environment. Picker input advances in bounded batches
with a draw/finish action. Notification D-Bus intake, newest-only presentation,
history and expiry share one sequential service owner; hidden notifications
need no UI lease or periodic bus polling.
The same newest-only generation owns advisory audio. Retain only its
bounded selected sound name/file, honor suppression first, and release
the native libcanberra context and regular-file descriptor on retirement.
No sound survives into history or replays on rendering. Report only
implemented notification capabilities. Driver connection/decode admission
remain library operations on the existing service turn; do not claim
stall immunity without evidence. Standalone entrypoints drive the
same service turns; the combined loop routes actual readiness and deadlines,
not generic broadcasts to every capability. The `video_users` field in the
resident/v1 status stays zero for existing consumers; `native_ui_users`
reports the actual graphical leases.

Wallpaper now owns one persistent background surface per output on one Wayland
connection. Replace buffers only for rotation or meaningful geometry changes;
add/remove outputs locally, ignore unrelated window/input state, acknowledge
unchanged configure without republication, and distinguish protocol events
from redraw requests. Immutable SHM backing is never reused, so a retired
buffer proxy does not require a release wait. Bound work and retained
resources, not the lifetime count of valid events. The real Wayland gate
checks zero publications on unrelated toplevel and layer-shell churn,
continued surface identity and correct pixels after rotation/fullscreen exit.
The resident uses an authenticated seqpacket command listener, explicit
configuration and one primary thread. A legacy wallpaper identity reservation
prevents a competing standalone publisher. The existing tray fetch worker
returns completion through an eventfd; its lifetime is bounded by the picker.
Native key repeat supplies a single monotonic deadline while a repeatable
key is held; text-input-v3 and XKB compose do not require a polling fallback.
There is no hidden-picker polling. Application selection retires the surface
before an exact-argv short-lived helper launches the app and exits; the
resident waits only for the helper and does not retain application children.
The helper unblocks inherited termination signals before launch.

Private combined acceptance is available through `zig build resident-live`.
The promoted SHM backend passed physical standalone acceptance on Snowman
and Hyprland; live IME and physical tray placement remain separate gates. Some external
effects (image decode/scale, native compositor calls, menu calls and launch)
remain synchronous. Measure responsiveness under those effects before adding
concurrency. No source/runtime cutover implies physical endurance acceptance.

## Review questions for future work

Before substantial work, ask:

1. What visible problem does this solve?
2. Does it add work to the default picker startup path?
3. Does it persist a derived copy of state owned elsewhere?
4. If it stays resident, what does it cost while idle?
5. Is a new abstraction simpler than the direct product path it replaces?
6. Which invariant belongs in code/comments/tests after the work is complete?

If those answers are crisp, the implementation process can stay lightweight.


## Opt-in programmable shell

Only an explicitly selected resident configuration admits Lua. Default native
picker invocation remains independent of shell configuration and discovers
external facts fresh. A single generation owns bounded output templates and
immutable role plans, while the resident owns native capability effects and
surface lifetimes. Native component geometry is shared by hit testing and
painting. The optional interpreter exists only for panel callbacks; Lua never
owns Wayland, a filesystem/process handle, notification intake, app discovery,
launch, or clipboard. The native event loop routes input only to the matching
surface. No duplicate loopback control call, watcher thread, per-panel clock
or persistent app/icon index is introduced. Malformed configuration fails
before capability admission; panel-local failures retire that owner, not the
resident, until explicit restart. The shared display is retired on wire
failure rather than replaying operations.

Named shell properties admit a dense bounded signed integer plan with native
generation-wide current values. Bindings resolve to immutable numeric slots
at admission; text is formatted only when the value changes. A native
adjustment saturates in widened arithmetic and is exclusive with a Lua
callback or desktop action. Output occurrences copy presentation geometry,
not the property's state. A changed value invalidates only panels that
subscribe, and equal values create no damage. Native picker visibility is
observed from the resident lifecycle, not a loopback command or new timer.

Repeat expands reusable component factories once inside protected admission.
Every potential node uses its stable key and bounded native slot; the full
maximum tree validates layout before live admission. A dense integer predicate
selects visible membership, propagating hidden ancestors. Reflow uses the same
native geometry path as admission, omits hidden siblings and gaps, and cancels
pending presses on structural changes. Only visible label bindings subscribe
(including clock ownership); structural dependencies remain watched while
hidden. No runtime component allocation or factory invocation is introduced.

### Native window records

Shell Windows uses Snowman's authored command watch (one bounded nonblocking
seqpacket under the existing display session; same UID and peer PID as the
Wayland socket). Only enabled plans allocate the watch. The existing navigator
decoder and verified focus action own window semantics; the shell does not
invent a second parser or a compositor fallback. Native record identity is the
observed incarnation plus exact numeric ID; slot positions are bounded layout
only. Validate each entire snapshot before any replacement; compare visible
identity and caption before damage, cancel stale presses, retain no hidden
record beyond the admitted maximum prefix. Initial timeout is finite; after
admission sleep on fd readiness only. The optional provider fails closed and
retains other capabilities, without retry. No external helper or Lua runtime.

### Joined workspace records

Workspaces and Windows share the same optional authenticated Snowman desktop
watch, with one typed decode when workspace fields are requested; ordinary
picker discovery retains its prior narrow decode type. Human-owned ordinary and
managed workspace records use numeric ID ordering; agent-owned records are
excluded. A panel resolves active style against the joined enabled monitor
name/logical output and presented workspace ID, not pointer focus; mapped
occupancy supplies the secondary style. Compare visible record identity and
effective color per panel before invalidation. Same immutable incarnation
guards both focus operations. Workspace selection verifies the exact
workspace/output receipt and does not require an application to receive input.
No generalized provider machinery or independent workspace polling.

### Bounded fit and fill layout

A non-root panel container can fit its visible children structurally, and
any non-root panel component can fill either axis. Fixed integer extents
remain exact, including the role root and native picker/banner plans. Measure
subtree minimums in reverse preorder with visible children only; reserve
padding and gaps, use sum on main axis and max on cross axis. Fixed extents
that cannot contain the maximum admitted tree refuse admission. Fill starts
from the native minimum and adds equal shares of remaining main-axis pixels
with stable first-sibling remainder; on the cross axis it consumes inner
extent. Fit takes its subtree's minimum, including fill descendants'
minimums, avoiding sizing cycles. An empty fit retains the component minimum
and padding. The bounded top-down pass writes one rectangle array for paint
and input. Reflow uses fixed stack arrays, only on changed membership;
no retained interpreter, additional subscription or text-metrics cache.
Flexible outer role dimensions are deferred.

### Bounded intrinsic text width

Non-root panel text leaves may fit width with a required numeric max_width.
Admission measures the maximum tree using caps, not current captions; the
actual measured pass can only reduce those extents. Wattle's existing
frame painter measures the same UTF-8 string and density used for drawing;
ceil the shaped logical advance and add horizontal insets, clamp to the
24-pixel minimum and admitted cap. Oversized text is canvas-clipped, never
allowed to exceed the maximum tree. No second font, new cache, provider,
timer, helper or runtime Lua. Only visible fitted leaves are measured when
a damaged frame is actually painted; fixed/fill text does not acquire
measurement work. Stage the measured rectangles for that paint, commit them
to input only on Surface.draw's presented result, and cancel old presses
if geometry differs. Height remains fixed/fill, with no wrapping,
ellipsis or dynamic role dimensions introduced.

### Native tray collection

The resident's sole StatusNotifierWatcher authenticates registrations and
matching item metadata signals. Its monotonic membership and metadata
revisions drive a bounded shared Feed only when a panel admits TrayItems.
The transient worker copies authenticated registrations and fetches the
existing SNI properties from the unique owner; cancellation and a completion
eventfd fence asynchronous delivery. Stale results are discarded. Membership
loss immediately clears old targets; metadata changes disarm input while a
fresh snapshot is pending. No periodic scan and no competing watcher. Empty
and passive records do not allocate visible slots; unchanged metadata does
not repaint. The existing picker icon preparation is shared, with bounded
per-output texture ownership and scale/retirement handling. Actual native
panel rects plus the presented revision fence left/middle/right activation.
Existing picker presentation and menu protocol remain unchanged. No X11 or
generic provider framework.

### Complete bounded tray menus

The shared D-BusMenu owner separates the 128 admitted row / 256 raw child
resource ceilings from the content-sized shared menu viewport. The picker is bounded by its canvas and the panel popup by the output and SHM budget; only overflow scrolls. Separators are compact graphical lines. Excess layouts fail
explicitly, never silently expose just a prefix; scrolling and keyboard
navigation reach the tail. Separators remain non-actions. AboutToShow
prepares root and submenu before GetLayout (legacy exporters may omit it).
One private connection subscribes to exact unique-owner/path menu signals
only while open; the resident and standalone poll sets borrow its fd.
LayoutUpdated and ItemsPropertiesUpdated refetch the current level, with a
presentation fence before changed choices are actionable. Each activation
revalidates the current level and stable ID against the displayed layout;
owner loss retires the subscription. No periodic menu scan or hidden worker.
Panel and picker share the bounded viewport model. The panel has one
transient XDG popup (layer-shell get_popup) parented to the exact existing
panel surface and anchored to its presented tray rectangle. Placement and
constraint adjustment belong to the compositor; the panel registry lease
also owns this child without raising the two independent picker/banner
lease limit. Popup graphics and authenticated menu subscription exist only
while open. Signal-driven resizing uses XDG reposition, with changed geometry
and stale mouse press fenced until the new configure is painted. The initial
non-grabbing popup is pointer-only and does not register keyboard or IME
eligibility. Pointer departure, parent retirement, tray revision and picker
summon close it; no compositor grab/outside-click interception yet.
