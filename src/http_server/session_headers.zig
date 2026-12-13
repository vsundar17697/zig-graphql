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
    // As v2, a session argument gets every `x-hasura-*` header. Only a caller
    // holding the admin secret chooses these.
    if (role.takes_session) {
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (!std.ascii.startsWithIgnoreCase(header.name, "x-hasura-")) continue;
            const name = try std.ascii.allocLowerString(arena, header.name);
            if (std.mem.eql(u8, name, "x-hasura-admin-secret") or std.mem.eql(u8, name, "x-hasura-role")) continue;
            const entry = try claims.getOrPut(arena, name);
            if (!entry.found_existing) {
                entry.value_ptr.* = try arena.dupe(u8, header.value);
            } else if (!role.claim_names.contains(name)) return error.DuplicateSessionClaim;
        }
    }
    return claims;
}
