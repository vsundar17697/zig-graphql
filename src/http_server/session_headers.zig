//! Reads the session claims a role declares from request headers.

const std = @import("std");
const Role = @import("pg_gql").engine.Role;

pub fn collectHeaders(arena: std.mem.Allocator, request: *const std.http.Server.Request, role: *const Role) !std.StringHashMapUnmanaged([]const u8) {
    var claims: std.StringHashMapUnmanaged([]const u8) = .{};
    var names = role.claim_names.keyIterator();
    while (names.next()) |name| {
        var headers = request.iterateHeaders();
        var value: ?[]const u8 = null;
        while (headers.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, name.*)) continue;
            if (value != null) return error.DuplicateSessionClaim;
            value = header.value;
        }
        if (value) |raw| try claims.put(arena, name.*, try arena.dupe(u8, raw));
    }
    return claims;
}
