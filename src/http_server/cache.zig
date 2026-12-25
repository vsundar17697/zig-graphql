//! What names a `@cached` answer: everything that could make it differ.
const std = @import("std");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;
const ast = pg_gql.graphql_parser.ast;

const Shared = @import("shared_cache.zig").Shared;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Where one answer goes: this server's memory, and what it shares with others.
pub const Keep = struct {
    io: std.Io,
    results: *engine.cache.Cache,
    key: engine.cache.Key,
    ttl_ms: i64,
    shared: ?*Shared = null,
    scope: *const [32]u8 = undefined,

    pub fn put(self: *const Keep, arena: std.mem.Allocator, answer: []const u8) void {
        self.results.put(self.io, self.key, answer, pg_gql.pg_wire.monotonicMs() + self.ttl_ms);
        if (self.shared) |shared| shared.put(self.io, arena, self.scope, &self.key, answer, self.ttl_ms);
    }

    /// An answer kept by this server, or by another.
    pub fn get(self: *const Keep, arena: std.mem.Allocator) !?[]const u8 {
        if (try self.results.get(self.io, arena, self.key, pg_gql.pg_wire.monotonicMs())) |answer| return answer;
        const found = (self.shared orelse return null).get(self.io, arena, self.scope, &self.key) orelse return null;
        // For what is left of its time, not for all of it again.
        self.results.put(self.io, self.key, found.answer, pg_gql.pg_wire.monotonicMs() + found.remaining_ms);
        return found.answer;
    }
};

pub const Options = struct { ttl_ms: i64 = 60 * std.time.ms_per_s, refresh: bool = false };

/// v2's arguments, written out: a variable would let a caller choose.
pub fn options(arguments: []const ast.Argument) ?Options {
    var found: Options = .{};
    for (arguments) |argument| {
        if (std.mem.eql(u8, argument.name, "ttl")) {
            if (argument.value != .int) return null;
            const seconds = std.math.cast(u16, argument.value.int) orelse return null;
            if (seconds < 1 or seconds > 300) return null;
            found.ttl_ms = @as(i64, seconds) * std.time.ms_per_s;
        } else if (std.mem.eql(u8, argument.name, "refresh")) {
            if (argument.value != .boolean) return null;
            found.refresh = argument.value.boolean;
        } else return null;
    }
    return found;
}

/// The role as compiled, every session variable, the tenant, the document and
/// its variables. The revision is not named: the cache is its own, and a shared
/// one names it beside this. Nothing here may differ between two servers.
pub fn key(a: std.mem.Allocator, document: *const ast.Document, operation_name: ?[]const u8, variables: ?std.json.Value, session: ?engine.Session, read_from: []const u8) !engine.cache.Key {
    var claims: std.json.ObjectMap = .empty;
    if (session) |bound| {
        claims = (try bound.claims.document(a, bound.role.name)).object;
        const Order = struct {
            names: []const []const u8,
            pub fn lessThan(self: @This(), x: usize, y: usize) bool {
                return std.mem.lessThan(u8, self.names[x], self.names[y]);
            }
        };
        claims.sort(Order{ .names = claims.keys() });
    }
    const text = try std.json.Stringify.valueAlloc(a, .{
        // A role's backend variant has its own permissions.
        .role = if (session) |bound| bound.role.name else null,
        .backend = if (session) |bound| bound.role.is_backend else false,
        .claims = std.json.Value{ .object = claims },
        .tenant = if (session) |bound| if (bound.tenant) |pinned| pinned.id else "" else "",
        .operation = operation_name,
        // A header can send the same query elsewhere.
        .read_from = read_from,
        .variables = variables,
        .document = document.*,
    }, .{});
    var digest: engine.cache.Key = undefined;
    Sha256.hash(text, &digest, .{});
    return digest;
}
