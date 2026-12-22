//! Authentication by the operator's webhook, as v2's: the request's headers go
//! to the hook, and it names the caller's role and session variables.
const std = @import("std");
const outbound = @import("outbound.zig");
const Cache = @import("pg_gql").engine.cache.Cache;

/// However long the hook says, an answer is asked for again within this.
const max_age_seconds = 3600;

pub const Config = struct { url: []const u8, post: bool = false };

pub const Session = struct {
    role: []const u8,
    claims: std.json.ObjectMap,
    /// The hook was not asked this time.
    kept: bool = false,
};

pub const Error = std.mem.Allocator.Error || error{ Unauthorized, Unavailable };

/// Headers that describe this connection or body, not the caller.
pub fn forwarded(name: []const u8) bool {
    for ([_][]const u8{ "host", "connection", "keep-alive", "upgrade", "te", "trailer", "transfer-encoding", "expect", "accept", "accept-encoding", "user-agent" }) |skipped| {
        if (std.ascii.eqlIgnoreCase(name, skipped)) return false;
    }
    return !std.ascii.startsWithIgnoreCase(name, "content-") and !std.ascii.startsWithIgnoreCase(name, "proxy-");
}

/// Every header the hook would see, but the ones that only trace a request: an
/// answer is another request's only if the hook could not tell them apart.
fn keyed(arena: std.mem.Allocator, headers: []const std.http.Header) Error![32]u8 {
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    for (headers) |header| {
        const name = try std.ascii.allocLowerString(arena, header.name);
        for ([_][]const u8{ "traceparent", "tracestate", "x-request-id" }) |skipped| {
            if (std.mem.eql(u8, name, skipped)) break;
        } else try lines.append(arena, try std.fmt.allocPrint(arena, "{d}:{s}{d}:{s}", .{ name.len, name, header.value.len, header.value }));
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (lines.items) |line| hash.update(line);
    return hash.finalResult();
}

pub fn authenticate(io: std.Io, arena: std.mem.Allocator, config: Config, headers: []const std.http.Header, cache: ?*Cache, now_ms: i64) Error!Session {
    var kept: std.ArrayListUnmanaged(std.http.Header) = .empty;
    var map: std.json.ObjectMap = .empty;
    for (headers) |header| {
        if (!forwarded(header.name)) continue;
        try kept.append(arena, header);
        try map.put(arena, try std.ascii.allocLowerString(arena, header.name), .{ .string = header.value });
    }
    const key = try keyed(arena, kept.items);
    if (cache) |answers| if (try answers.get(io, arena, key, now_ms)) |body| {
        var found = try session(arena, body);
        found.kept = true;
        return found;
    };
    var request: outbound.Request = .{ .url = config.url };
    if (config.post) {
        var body: std.json.ObjectMap = .empty;
        try body.put(arena, "headers", .{ .object = map });
        request.payload = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = body }, .{});
        request.headers = &.{.{ .name = "content-type", .value = "application/json" }};
    } else request.headers = kept.items;

    const answer = outbound.fetch(io, arena, request) catch |err| {
        std.log.warn("authentication hook failed: {t}", .{err});
        return error.Unavailable;
    };
    if (answer.status == .unauthorized) return error.Unauthorized;
    if (answer.status != .ok) {
        std.log.warn("authentication hook answered {d}", .{@backingInt(answer.status)});
        return error.Unavailable;
    }
    const found = try session(arena, answer.body);
    // Kept only as long as the hook says; a refusal is asked about again.
    if (cache) |answers| if (answer.max_age) |seconds| if (seconds != 0)
        answers.put(io, key, answer.body, now_ms + @as(i64, @min(seconds, max_age_seconds)) * std.time.ms_per_s);
    return found;
}

/// The hook's answer: an object of `X-Hasura-*` strings. It cannot make an
/// administrator; only the admin secret does.
fn session(arena: std.mem.Allocator, body: []const u8) Error!Session {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unavailable,
    };
    if (value != .object) return error.Unavailable;
    var claims: std.json.ObjectMap = .empty;
    for (value.object.keys(), value.object.values()) |key, item| {
        if (!std.ascii.startsWithIgnoreCase(key, "x-hasura-")) continue;
        const entry = try claims.getOrPut(arena, try std.ascii.allocLowerString(arena, key));
        if (entry.found_existing or item != .string) return error.Unavailable;
        entry.value_ptr.* = item;
    }
    const role = claims.get("x-hasura-role") orelse return error.Unauthorized;
    if (role.string.len == 0 or std.mem.eql(u8, role.string, "admin")) return error.Unauthorized;
    return .{ .role = role.string, .claims = claims };
}

test "a hook's answer names a role that is not admin, once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try session(a, "{\"X-Hasura-Role\":\"user\",\"X-Hasura-User-Id\":\"7\",\"other\":1}");
    try std.testing.expectEqualStrings("user", found.role);
    try std.testing.expectEqualStrings("7", found.claims.get("x-hasura-user-id").?.string);
    try std.testing.expectEqual(@as(usize, 2), found.claims.count());
    for ([_][]const u8{ "{}", "{\"x-hasura-role\":\"admin\"}", "{\"x-hasura-role\":\"\"}" }) |body|
        try std.testing.expectError(error.Unauthorized, session(a, body));
    for ([_][]const u8{ "[]", "no", "{\"x-hasura-role\":1}", "{\"x-hasura-role\":\"a\",\"X-Hasura-Role\":\"b\"}" }) |body|
        try std.testing.expectError(error.Unavailable, session(a, body));
    try std.testing.expect(forwarded("Authorization") and forwarded("cookie") and !forwarded("Content-Length"));
}
