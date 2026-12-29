const std = @import("std");
const deadline = @import("socket_deadline.zig");

const DeadlineWriter = @This();

interface: std.Io.Writer,
io: std.Io,
socket: std.Io.net.Socket.Handle,
timeout_ms: i64,
expires_ms: ?i64 = null,
timed_out: bool = false,
/// Takes what the peer does not at once, for somebody else to send. Without it
/// this waits for the peer.
rest: ?*Rest = null,

pub const Rest = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
};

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

    if (self.rest) |rest| {
        // Behind what is left already, even if there is room again by now.
        const taken = if (rest.bytes.items.len == 0) try offer(self.socket, bytes) else 0;
        if (taken != 0) return writer.consume(taken);
        rest.bytes.appendSlice(rest.allocator, bytes) catch return error.WriteFailed;
        return writer.consume(bytes.len);
    }
    const expires = self.expires_ms orelse deadline.nowMs(self.io) + self.timeout_ms;
    self.expires_ms = expires;
    while (true) {
        _ = deadline.wait(self.io, self.socket, std.posix.POLL.OUT, expires - deadline.nowMs(self.io)) catch |err| {
            self.timed_out = err == error.Timeout;
            return error.WriteFailed;
        };
        const taken = try offer(self.socket, bytes[0..@min(bytes.len, 64 * 1024)]);
        if (taken != 0) return writer.consume(taken);
    }
}

/// How much of `bytes` the peer takes without being waited for.
pub fn offer(socket: std.Io.net.Socket.Handle, bytes: []const u8) error{WriteFailed}!usize {
    while (true) {
        const rc = std.c.send(socket, bytes.ptr, bytes.len, std.c.MSG.NOSIGNAL);
        if (rc >= 0) return @intCast(rc);
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return 0,
            else => return error.WriteFailed,
        }
    }
}
