# Standalone locker

Wayspot owns the on-demand `wayspot lock` application. The same real
application can be built independently as `snowman-lock` for existing
deployments. The compositor
still owns session-lock admission, coverage, and recovery. The locker
accepts the existing dedicated inherited Wayland connection, fixed system
PAM service, real user authentication and account check. No resident,
shell IPC, or product compositor source is required. The deterministic default
view in `src/lock.lua` uses the shared Wayspot `../view` source package; only
coarse presentation feedback enters Lua. Native input and authentication
remain outside that view.

## Authored profile

Copy `src/lock.lua` to `$XDG_CONFIG_HOME/wayspot/lock.lua` (or
`$HOME/.config/wayspot/lock.lua` if XDG_CONFIG_HOME is unset). The real session
locker reads this optional bounded profile; the independent preview/window
fixtures always use the bundled default. It uses the same startup module
loader and Wattle layout API as the resident, but only the lock presentation
catalogue is exposed.

```lua
local lock = require("wayspot.lock")
local button = require("wattle.button")
local text = require("wattle.text")
return lock.new { view = function()
    local w, h = lock.size()
    local state = lock.state()
    if state.feedback == "checking" then
        return text.new { width=w, height=h, text="Checking" }
    end
    return button.new { width=w, height=h, text="Unlock", action=lock.submit() }
end }
```

`lock.state()` exposes coarse feedback and interaction, not input or
authentication data. `lock.submit()` requests the native presentation action;
only native code can authenticate or complete the lock protocol. Local file
imports are limited to the selected profile directory and startup cache.
Malformed profile admission and render errors log only the refusal kind and
retire the custom interpreter, then load the same bundled authored view. If
that view cannot paint, no staged hit is published and the existing compositor
cover remains fail-closed. No alternate rendering path or runtime
authentication selector is provided.

```sh
# In this package, stage only the real standalone application.
zig build --prefix "$PREFIX" install
# Check argument/terminal refusals and pure authored rendering; no real authentication.
zig build check
```

This independent package installs `snowman-lock`; the ordinary Wayspot
package installs the integrated `wayspot lock` command. Local PAM policy is not
installed or modified by this build. The attended `lock-pam-trial` and
`lock-pam-window` steps remain deliberate one-shot checks; neither starts a
session lock. The ordinary check and install do not invoke them.

The separate `fixtures` target accepts one explicit prebuilt synthetic PAM
policy from snowman-fixtures. Those three fixture binaries are never
dependencies of the product install step. The real locker contains no
runtime selector for synthetic authentication. See snowman-fixtures for
the exact owner-source and artifact staging contract.

Source relocated from Snowman revision
`e6df3dccb138ba20ec58dfa69c3a1c09588d17a1`; original MIT attribution
retained in this package. Its pinned Wattle and native Wayland dependency
versions are those of the established Snowman locker, with the shared view
package enabling the existing Wattle visual-layout modules.
