# Standalone locker

Wayspot owns the independent `snowman-lock` application. The compositor
still owns session-lock admission, coverage, and recovery. The locker
accepts the existing dedicated inherited Wayland connection, fixed system
PAM service, real user authentication and account check. No resident,
shell IPC, or product compositor source is required. The deterministic default
view in `src/lock.lua` uses the shared Wayspot `../view` source package; only
coarse presentation feedback enters Lua. Native input and authentication
remain outside that view.

```sh
# In this package, stage only the real standalone application.
zig build --prefix "$PREFIX" install
# Check argument/terminal refusals and pure authored rendering; no real authentication.
zig build check
```

The installed executable remains `snowman-lock`. Local PAM policy is not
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
