const std = @import("std");
const deadline = @import("socket_deadline.zig");

const DeadlineReader = @This();

interface: std.Io.Reader,
io: std.Io,
stream: std.Io.net.Stream,
expires_ms: i64,
timed_out: bool = false,

const vtable: std.Io.Reader.VTable = .{
    .stream = streamToWriter,
    .readVec = readVec,
};

pub fn init(io: std.Io, stream: std.Io.net.Stream, buffer: []u8) DeadlineReader {
    return .{
        .interface = .{ .vtable = &vtable, .buffer = buffer, .seek = 0, .end = 0 },
        .io = io,
        .stream = stream,
        .expires_ms = 0,
    };
}

pub fn begin(self: *DeadlineReader, timeout_ms: i64) void {
    self.expires_ms = deadline.nowMs(self.io) + timeout_ms;
    self.timed_out = false;
}

pub fn timedOut(reader: *const std.Io.Reader) bool {
    if (reader.vtable != &vtable) return false;
    const self: *const DeadlineReader = @alignCast(@fieldParentPtr("interface", reader));
    return self.timed_out;
}

fn streamToWriter(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
    var dest = [_][]u8{limit.slice(try writer.writableSliceGreedy(1))};
    const n = try readVec(reader, &dest);
    writer.advance(n);
    return n;
}

fn readVec(reader: *std.Io.Reader, dest: [][]u8) std.Io.Reader.Error!usize {
    const self: *DeadlineReader = @alignCast(@fieldParentPtr("interface", reader));
    var buffers: [8][]u8 = undefined;
    const count, const dest_size = try reader.writableVector(&buffers, dest);
    var vectors: [8]std.posix.iovec = undefined;
    for (buffers[0..count], vectors[0..count]) |buffer, *vector| {
        vector.* = .{ .base = buffer.ptr, .len = buffer.len };
    }

    while (true) {
        const rc = std.posix.system.readv(self.stream.socket.handle, &vectors, @intCast(count));
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.EndOfStream;
                const n: usize = @intCast(rc);
                if (n > dest_size) reader.end += n - dest_size;
                return @min(n, dest_size);
            },
            .INTR => continue,
            .AGAIN => self.expires_ms += deadline.wait(self.io, self.stream.socket.handle, std.posix.POLL.IN, self.expires_ms - deadline.nowMs(self.io)) catch |err| {
                self.timed_out = err == error.Timeout;
                return error.ReadFailed;
            },
            else => return error.ReadFailed,
        }
    }
}
