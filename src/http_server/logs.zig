//! Log lines kept for a collector. `logFn` writes each to standard error as
//! usual and, once a queue is kept, copies it for export. Logging never waits
//! for the collector: a full queue drops the copy and counts it.
const std = @import("std");

/// A longer line is cut in the copy.
pub const max_line = 2048;

pub const Line = struct {
    at_unix_ns: u64,
    level: std.log.Level,
    len: u16,
    text: [max_line]u8,
};

pub const Queue = struct {
    lines: []Line,
    lock: std.atomic.Mutex = .unlocked,
    start: usize = 0,
    len: usize = 0,
    dropped: u64 = 0,

    pub fn push(self: *Queue, level: std.log.Level, at_unix_ns: u64, text: []const u8) void {
        self.acquire();
        defer self.lock.unlock();
        if (self.len == self.lines.len) {
            self.dropped += 1;
            return;
        }
        const line = &self.lines[(self.start + self.len) % self.lines.len];
        line.at_unix_ns = at_unix_ns;
        line.level = level;
        line.len = @intCast(@min(text.len, max_line));
        @memcpy(line.text[0..line.len], text[0..line.len]);
        self.len += 1;
    }

    /// Moves the oldest lines into `out`; `dropped` is what was lost since the last call.
    pub fn take(self: *Queue, out: []Line) struct { count: usize, dropped: u64 } {
        self.acquire();
        defer self.lock.unlock();
        const count = @min(self.len, out.len);
        for (out[0..count], 0..) |*line, index| line.* = self.lines[(self.start + index) % self.lines.len];
        self.start = (self.start + count) % self.lines.len;
        self.len -= count;
        defer self.dropped = 0;
        return .{ .count = count, .dropped = self.dropped };
    }

    fn acquire(self: *Queue) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }
};

var kept: std.atomic.Value(?*Queue) = .init(null);

/// Set by the server that exports, and cleared before the queue goes.
pub fn keep(queue: ?*Queue) void {
    kept.store(queue, .release);
}

/// An application exports its logs by naming this in its `std_options`.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    std.log.defaultLog(level, scope, format, args);
    const queue = kept.load(.acquire) orelse return;
    var buffer: [max_line]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    // What fits is what is sent.
    writer.print(format, args) catch {};
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &now);
    queue.push(level, @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec)), writer.buffered());
}

test "a full queue drops and counts, and gives lines in order" {
    var lines: [2]Line = undefined;
    var queue: Queue = .{ .lines = &lines };
    for ([_][]const u8{ "one", "two", "three" }, 0..) |text, at| queue.push(.info, at, text);
    var out: [1]Line = undefined;
    var taken = queue.take(&out);
    try std.testing.expectEqual(@as(u64, 1), taken.dropped);
    try std.testing.expectEqualStrings("one", out[0].text[0..out[0].len]);
    queue.push(.err, 3, "four");
    for ([_][]const u8{ "two", "four" }) |expected| {
        taken = queue.take(&out);
        try std.testing.expectEqualStrings(expected, out[0].text[0..out[0].len]);
    }
    try std.testing.expectEqual(@as(usize, 0), queue.take(&out).count);
}
