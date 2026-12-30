const std = @import("std");
const Crew = @import("crew.zig");

pub fn setNonblocking(socket: std.Io.net.Socket.Handle) error{SocketConfigurationFailed}!void {
    const flags = std.c.fcntl(socket, std.posix.F.GETFL);
    if (flags < 0) return error.SocketConfigurationFailed;
    const nonblock: c_int = 1 << @bitOffsetOf(std.posix.O, "NONBLOCK");
    if (std.c.fcntl(socket, std.posix.F.SETFL, flags | nonblock) < 0)
        return error.SocketConfigurationFailed;
}

pub fn nowMs(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

/// Waits for a peer, while another thread of the crew works in this one's place.
/// Returns how long it then took to have a place again, which is no fault of
/// the peer's.
pub fn wait(io: std.Io, socket: std.Io.net.Socket.Handle, events: i16, within_ms: i64) error{ Timeout, PollFailed }!i64 {
    const expires_ms = nowMs(io) + within_ms;
    var fds = [_]std.posix.pollfd{.{ .fd = socket, .events = events, .revents = 0 }};
    Crew.leave();
    const result = while (true) {
        const remaining = expires_ms - nowMs(io);
        if (remaining <= 0) break error.Timeout;
        const rc = std.c.poll(&fds, fds.len, @intCast(remaining));
        if (rc > 0) break nowMs(io);
        if (rc == 0) break error.Timeout;
        if (std.posix.errno(rc) != .INTR) break error.PollFailed;
    };
    Crew.back();
    return nowMs(io) - try result;
}
