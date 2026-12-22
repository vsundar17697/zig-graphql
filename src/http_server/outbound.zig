//! One bounded HTTP call to an identity service.
const std = @import("std");

pub const Answer = struct {
    status: std.http.Status,
    body: []const u8,
    /// `Retry-After` in seconds; its date form is not read.
    retry_after: ?u32 = null,
    /// Seconds `Cache-Control` lets the answer be used again.
    max_age: ?u32 = null,
};

pub const Request = struct {
    url: []const u8,
    headers: []const std.http.Header = &.{},
    /// Sent with POST; without one the call is a GET.
    payload: ?[]const u8 = null,
    /// Otherwise; a method with a body needs a payload, any other none.
    method: ?std.http.Method = null,
    max_body: usize = 64 * 1024,
    deadline_seconds: i64 = 5,
};

/// Only the service itself may answer: keys and identities sent in the clear
/// could be replaced on the way.
pub fn secure(url: []const u8) bool {
    for ([_][]const u8{ "https://", "http://127.0.0.1:", "http://localhost:", "http://[::1]:" }) |prefix| {
        if (std.mem.startsWith(u8, url, prefix)) return true;
    }
    return false;
}

/// The `max-age` of a `Cache-Control` value that does not forbid reuse.
fn reusable(value: []const u8) ?u32 {
    var found: ?u32 = null;
    var directives = std.mem.splitScalar(u8, value, ',');
    while (directives.next()) |raw| {
        const directive = std.mem.trim(u8, raw, " \t");
        if (std.ascii.eqlIgnoreCase(directive, "no-store") or std.ascii.eqlIgnoreCase(directive, "no-cache")) return null;
        if (std.ascii.startsWithIgnoreCase(directive, "max-age="))
            found = std.fmt.parseInt(u32, directive["max-age=".len..], 10) catch return null;
    }
    return found;
}

test "only a max-age nothing forbids lets an answer be reused" {
    try std.testing.expectEqual(30, reusable("private, max-age=30"));
    for ([_][]const u8{ "", "public", "max-age=30, no-store", "No-Cache, max-age=30", "max-age=soon" }) |value|
        try std.testing.expectEqual(null, reusable(value));
}

fn call(io: std.Io, arena: std.mem.Allocator, request: Request) anyerror!Answer {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    const method = request.method orelse if (request.payload == null) std.http.Method.GET else .POST;
    var sent = try client.request(method, try std.Uri.parse(request.url), .{
        .extra_headers = request.headers,
        .redirect_behavior = .unhandled,
        .keep_alive = false,
    });
    defer sent.deinit();
    if (request.payload) |payload| {
        sent.transfer_encoding = .{ .content_length = payload.len };
        var writer = try sent.sendBodyUnflushed(&.{});
        try writer.writer.writeAll(payload);
        try writer.end();
        try sent.connection.?.flush();
    } else try sent.sendBodiless();
    var response = try sent.receiveHead(&.{});
    var retry_after: ?u32 = null;
    var max_age: ?u32 = null;
    // Read before the body, which reuses the head's memory.
    var headers = response.head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "retry-after"))
            retry_after = std.fmt.parseInt(u32, std.mem.trim(u8, header.value, " \t"), 10) catch null;
        if (std.ascii.eqlIgnoreCase(header.name, "cache-control")) max_age = reusable(header.value);
    }
    const status = response.head.status;
    const window: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try arena.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try arena.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    var transfer: [64]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer, &decompress, window);
    var body: std.Io.Writer = .fixed(try arena.alloc(u8, request.max_body));
    _ = reader.streamRemaining(&body) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr().?,
        else => |e| return e,
    };
    return .{ .status = status, .body = body.buffered(), .retry_after = retry_after, .max_age = max_age };
}

/// The answer, borrowed from `arena`, or an error once the deadline passes.
pub fn fetch(io: std.Io, arena: std.mem.Allocator, request: Request) !Answer {
    const Outcome = union(enum) { answered: anyerror!Answer, expired: std.Io.Cancelable!void };
    var buffer: [2]Outcome = undefined;
    var select: std.Io.Select(Outcome) = .init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.answered, call, .{ io, arena, request });
    try select.concurrent(.expired, std.Io.sleep, .{ io, .fromSeconds(request.deadline_seconds), .awake });
    switch (try select.await()) {
        .answered => |answer| return answer,
        .expired => return error.OutboundTimeout,
    }
}
