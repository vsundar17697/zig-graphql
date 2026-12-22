//! `status`, `export`, `apply` and `revert` against a server's management
//! listener. The admin secret comes from PG_GQL_ADMIN_SECRET, never argv.

const std = @import("std");

pub const Remote = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    secret: []const u8,

    pub const Response = struct { status: std.http.Status, body: []const u8 };

    pub fn init(arena: std.mem.Allocator, io: std.Io, url: []const u8, secret: []const u8) !Remote {
        const uri = try std.Uri.parse(url);
        if (!std.mem.eql(u8, uri.scheme, "https")) {
            var buffer: [256]u8 = undefined;
            const host = (uri.host orelse return error.InvalidUrl).toRaw(&buffer) catch return error.InvalidUrl;
            // Plain HTTP would put the secret on the network.
            const loopback = std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "localhost") or
                std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "[::1]");
            if (!std.mem.eql(u8, uri.scheme, "http") or !loopback) return error.PlainHttpToRemoteHost;
        }
        return .{ .arena = arena, .io = io, .url = std.mem.trimEnd(u8, url, "/"), .secret = secret };
    }

    pub fn send(self: Remote, path: []const u8, payload: ?[]const u8) !Response {
        return self.sendWith(path, payload, &.{});
    }

    /// `send` with the caller's own headers besides the secret.
    pub fn sendWith(self: Remote, path: []const u8, payload: ?[]const u8, extra: []const std.http.Header) !Response {
        const headers = try std.mem.concat(self.arena, std.http.Header, &.{ &.{
            .{ .name = "x-hasura-admin-secret", .value = self.secret },
            .{ .name = "content-type", .value = "application/json" },
        }, extra });
        var client: std.http.Client = .{ .allocator = self.arena, .io = self.io };
        defer client.deinit();
        var body: std.Io.Writer.Allocating = .init(self.arena);
        const result = try client.fetch(.{
            .location = .{ .url = try std.mem.concat(self.arena, u8, &.{ self.url, path }) },
            .method = if (payload == null) .GET else .POST,
            .payload = payload,
            .response_writer = &body.writer,
            .keep_alive = false,
            // A redirect could carry the secret elsewhere.
            .redirect_behavior = .unhandled,
            .extra_headers = headers,
        });
        return .{ .status = result.status, .body = body.written() };
    }

    pub fn current(self: Remote) ![]const u8 {
        const response = try self.send("/revision", null);
        if (response.status != .ok) return error.StatusRefused;
        const Status = struct { revision: []const u8 };
        return (try std.json.parseFromSliceLeaky(Status, self.arena, response.body, .{ .ignore_unknown_fields = true })).revision;
    }

    pub fn publish(self: Remote, expected: []const u8, metadata: []const u8, allow_breaking: bool) !Response {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, metadata, .{});
        const payload = try std.json.Stringify.valueAlloc(self.arena, .{ .expected = expected, .metadata = value, .allow_breaking = allow_breaking }, .{});
        return self.send("/revision", payload);
    }
};
