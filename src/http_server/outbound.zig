//! One bounded HTTP call to an identity service.
const std = @import("std");

pub const Answer = struct { status: std.http.Status, body: []const u8 };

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

fn call(io: std.Io, arena: std.mem.Allocator, request: Request) anyerror!Answer {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    const buffer = try arena.alloc(u8, request.max_body);
    var body: std.Io.Writer = .fixed(buffer);
    const response = try client.fetch(.{
        .location = .{ .url = request.url },
        .method = request.method orelse if (request.payload == null) .GET else .POST,
        .payload = request.payload,
        .extra_headers = request.headers,
        .response_writer = &body,
        .redirect_behavior = .unhandled,
        .keep_alive = false,
    });
    return .{ .status = response.status, .body = body.buffered() };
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
