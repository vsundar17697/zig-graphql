//! One bounded HTTP call to another service.
const std = @import("std");
const Crew = @import("http_transport").Crew;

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
    const body = reader.allocRemaining(arena, .limited(request.max_body)) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr().?,
        else => |e| return e,
    };
    return .{ .status = status, .body = body, .retry_after = retry_after, .max_age = max_age };
}

fn report(io: std.Io, answered: *std.Io.Event, arena: std.mem.Allocator, request: Request) anyerror!Answer {
    defer answered.set(io);
    return call(io, arena, request);
}

/// The answer, borrowed from `arena`, or an error once the deadline passes.
/// Until then another request is answered in place of the one this is for.
pub fn fetch(io: std.Io, arena: std.mem.Allocator, request: Request) !Answer {
    Crew.holds(arena);
    Crew.leave();
    defer Crew.back();
    var answered: std.Io.Event = .unset;
    var calling = try io.concurrent(report, .{ io, &answered, arena, request });
    answered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(request.deadline_seconds), .clock = .awake } }) catch |err| {
        _ = calling.cancel(io) catch {};
        return if (err == error.Timeout) error.OutboundTimeout else err;
    };
    return calling.await(io);
}

/// Answers each caller with as many bytes as its path says, or not at all.
fn serveLengths(io: std.Io, server: *std.Io.net.Server) std.Io.Cancelable!void {
    while (true) {
        const stream = server.accept(io) catch |err| return if (err == error.Canceled) error.Canceled else {};
        defer stream.close(io);
        var in: [1024]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = http.receiveHead() catch continue;
        const length = std.fmt.parseInt(usize, request.head.target[1..], 10) catch {
            // For longer than any caller waits, or until the test ends.
            try io.sleep(.fromSeconds(60), .awake);
            continue;
        };
        var answer: [100_000]u8 = undefined;
        @memset(&answer, 'a');
        request.respond(answer[0..length], .{ .keep_alive = false }) catch {};
    }
}

test "an answer takes the memory it needs, up to what is allowed, and comes in time or not at all" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var serving = try io.concurrent(serveLengths, .{ io, &server });
    defer serving.cancel(io) catch {};
    const port = server.socket.address.getPort();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Ask = struct {
        fn url(allocator: std.mem.Allocator, at: u16, path: []const u8) ![]const u8 {
            return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/{s}", .{ at, path });
        }
    };

    const small = try fetch(io, a, .{ .url = try Ask.url(a, port, "10"), .max_body = 4 * 1024 * 1024 });
    try std.testing.expectEqualStrings("aaaaaaaaaa", small.body);
    try std.testing.expect(arena.queryCapacity() < 128 * 1024);

    const exact = try fetch(io, a, .{ .url = try Ask.url(a, port, "100000"), .max_body = 100_000 });
    try std.testing.expectEqual(100_000, exact.body.len);
    try std.testing.expectError(error.StreamTooLong, fetch(io, a, .{ .url = try Ask.url(a, port, "100000"), .max_body = 99_999 }));
    try std.testing.expectError(error.OutboundTimeout, fetch(io, a, .{ .url = try Ask.url(a, port, "never"), .deadline_seconds = 1 }));
}
