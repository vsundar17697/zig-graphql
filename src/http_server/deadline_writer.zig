const std = @import("std");
const deadline = @import("socket_deadline.zig");

const DeadlineWriter = @This();

interface: std.Io.Writer,
io: std.Io,
socket: std.Io.net.Socket.Handle,
timeout_ms: i64,
expires_ms: ?i64 = null,
timed_out: bool = false,

pub fn init(io: std.Io, socket: std.Io.net.Socket.Handle, buffer: []u8, timeout_ms: i64) DeadlineWriter {
    return .{
        .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
        .io = io,
        .socket = socket,
        .timeout_ms = timeout_ms,
    };
}

pub fn begin(self: *DeadlineWriter) void {
    self.expires_ms = null;
    self.timed_out = false;
}

fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const self: *DeadlineWriter = @alignCast(@fieldParentPtr("interface", writer));
    // A short drain may consume only the existing buffer or one data slice.
    const bytes = if (writer.end != 0)
        writer.buffered()
    else for (data, 0..) |slice, index| {
        if (slice.len != 0 and (index + 1 < data.len or splat != 0)) break slice;
    } else return 0;

    const expires = self.expires_ms orelse deadline.nowMs(self.io) + self.timeout_ms;
    self.expires_ms = expires;
    while (true) {
        deadline.wait(self.io, self.socket, std.posix.POLL.OUT, expires) catch |err| {
            self.timed_out = err == error.Timeout;
            return error.WriteFailed;
        };
        const length = @min(bytes.len, 64 * 1024);
        const rc = std.c.send(self.socket, bytes.ptr, length, std.c.MSG.NOSIGNAL);
        if (rc > 0) return writer.consume(@intCast(rc));
        switch (std.posix.errno(rc)) {
            .AGAIN, .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}
