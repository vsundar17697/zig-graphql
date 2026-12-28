//! The id of the request this thread is serving. Every diagnostic carries it,
//! so a failure can be correlated without logging any request or row data.
//! It also keeps where that request's time went.

const std = @import("std");

pub const Stage = enum { authenticate, plan, pool_wait, sql, respond };
/// The kind of a statement. Never its text.
pub const Verb = enum { none, select, write, transaction, other };
pub const Span = struct { stage: Stage, verb: Verb = .none, start_us: u64, duration_us: u64 };
pub const max_spans = 16;

/// The request's stages, in the order they ended. `dropped` counts those past
/// the limit, so a partial trace says it is one.
pub const Spans = struct {
    started_us: u64 = 0,
    started_unix_ns: u64 = 0,
    ended_us: u64 = 0,
    list: [max_spans]Span = undefined,
    len: u8 = 0,
    dropped: u32 = 0,

    pub fn items(self: *const Spans) []const Span {
        return self.list[0..self.len];
    }

    pub fn has(self: *const Spans, stage: Stage) bool {
        for (self.items()) |span| if (span.stage == stage) return true;
        return false;
    }
};

pub threadlocal var spans: Spans = .{};

fn clock(id_: std.c.clockid_t) u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(id_, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn nowUs() u64 {
    return clock(.MONOTONIC) / std.time.ns_per_us;
}

/// Records a stage that began at `start_us` and ends now.
pub fn add(stage: Stage, verb: Verb, start_us: u64) void {
    if (set_len == 0) return;
    const now = nowUs();
    spans.ended_us = now;
    if (spans.len == max_spans) {
        spans.dropped +|= 1;
        return;
    }
    spans.list[spans.len] = .{ .stage = stage, .verb = verb, .start_us = start_us -| spans.started_us, .duration_us = now -| start_us };
    spans.len += 1;
}

/// Records a stage covering the time since the last one ended.
pub fn since(stage: Stage) void {
    add(stage, .none, spans.ended_us);
}

pub fn verbOf(sql: []const u8) Verb {
    const text = std.mem.trimStart(u8, sql, " \t\r\n(");
    const Word = struct { []const u8, Verb };
    for ([_]Word{
        .{ "SELECT", .select },   .{ "WITH", .select },       .{ "INSERT", .write },       .{ "UPDATE", .write },
        .{ "DELETE", .write },    .{ "BEGIN", .transaction }, .{ "COMMIT", .transaction }, .{ "ROLLBACK", .transaction },
        .{ "SET", .transaction },
    }) |word| {
        if (std.ascii.startsWithIgnoreCase(text, word[0])) return word[1];
    }
    return .other;
}

threadlocal var buffer: [32]u8 = undefined;
threadlocal var set_len: usize = 0;
threadlocal var failed: ?Failure = null;

/// A database error as a caller may hear of it.
pub const Failure = struct {
    state: [5]u8,
    text: [max_words]u8 = undefined,
    length: usize = 0,

    const max_words = 400;

    /// PostgreSQL's message, or nothing where that may hold a value of a row. For the
    /// answer and never for a log: it may hold a value of the request.
    pub fn words(self: *const Failure) []const u8 {
        return self.text[0..self.length];
    }
};

/// Accepts exactly 32 lowercase hex digits (a W3C trace id).
pub fn set(value: *const [32]u8) void {
    buffer = value.*;
    set_len = buffer.len;
    failed = null;
    const now = nowUs();
    spans = .{ .started_us = now, .started_unix_ns = clock(.REALTIME), .ended_us = now };
}

pub fn clear() void {
    set_len = 0;
}

pub fn id() []const u8 {
    return if (set_len == 0) "-" else buffer[0..set_len];
}

/// Remembers this request's last database error.
pub fn databaseFailed(code: []const u8, words: []const u8) void {
    if (code.len != 5) return;
    failed = .{ .state = code[0..5].* };
    // The start of a long one, up to a whole character.
    var length = @min(words.len, Failure.max_words);
    while (length != 0 and length != words.len and words[length] & 0xc0 == 0x80) length -= 1;
    @memcpy(failed.?.text[0..length], words[0..length]);
    failed.?.length = length;
}

/// It was asked again in another way, and that is what counts.
pub fn recovered() void {
    failed = null;
}

pub fn failure() ?*const Failure {
    return if (failed) |*found| found else null;
}

pub fn sqlstate() ?[5]u8 {
    return if (failed) |found| found.state else null;
}
