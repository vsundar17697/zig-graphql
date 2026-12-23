const std = @import("std");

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

pub fn wait(io: std.Io, socket: std.Io.net.Socket.Handle, events: i16, expires_ms: i64) error{ Timeout, PollFailed }!void {
    var fds = [_]std.posix.pollfd{.{ .fd = socket, .events = events, .revents = 0 }};
    while (true) {
        const remaining = expires_ms - nowMs(io);
        if (remaining <= 0) return error.Timeout;
        const rc = std.c.poll(&fds, fds.len, @intCast(remaining));
        if (rc > 0) return;
        if (rc == 0) return error.Timeout;
        if (std.posix.errno(rc) != .INTR) return error.PollFailed;
    }
}
