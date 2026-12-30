//! Exact Linux identity of the accepted connected local Wayland peer.
const std = @import("std");
const linux = std.os.linux;
const Peer = extern struct { pid: i32, uid: u32, gid: u32 };

/// Return the kernel peer identity or refuse an invalid connected descriptor.
pub fn identity(fd: linux.fd_t) !Peer {
    var peer: Peer = undefined;
    var size: linux.socklen_t = @sizeOf(Peer);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&peer), &size)) != .SUCCESS or size != @sizeOf(Peer))
        return error.SocketPeerUnavailable;
    if (peer.pid <= 0) return error.SocketPeerUnavailable;
    return peer;
}
