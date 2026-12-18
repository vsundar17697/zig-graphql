//! Who may use the management listener besides the holder of the admin secret:
//! people by the operator's identity provider and services by their own token,
//! each with what it may do. And the record of what was changed. See
//! docs/decisions/0027.
const std = @import("std");
const pg_gql = @import("pg_gql");
const jwt = @import("jwt.zig");
const admin_auth = @import("admin_auth.zig");

/// `metrics` scrapes, `read` looks, `operate` handles events, `deploy`
/// activates revisions. None includes another.
pub const Scope = enum { metrics, read, operate, deploy };

pub const Actor = struct { name: []const u8, scopes: std.EnumSet(Scope) };

/// Scopes in a token are named after this.
const prefix = "pggql:";
const max_file = 64 * 1024;

pub const Config = struct {
    /// Service users, read for every request: removing one is at once.
    path: []const u8 = "",
    jwt: ?jwt.Config = null,
    /// The claim that names a person in the audit: `sub`, or `email` where the
    /// provider's subject is not one a person can read.
    name_claim: []const u8 = "sub",
    /// For a provider that cannot sign scopes: where it lists a person's
    /// groups, and what each group grants as `group=scope,group=scope`.
    groups_claim: []const u8 = "groups",
    group_scopes: []const u8 = "",
};

const File = struct {
    operators: []const struct {
        name: []const u8,
        /// Hex SHA-256 of the token.
        token_sha256: []const u8,
        scopes: []const Scope,
        /// Seconds since 1970.
        expires_at: i64,
    },
};

/// The actor a bearer token names, or null where it names none now.
pub fn identify(io: std.Io, arena: std.mem.Allocator, config: Config, authorization: []const u8, now: i64) !?Actor {
    if (!std.ascii.startsWithIgnoreCase(authorization, "bearer ")) return null;
    const token = authorization["bearer ".len..];
    if (config.path.len != 0) if (try service(io, arena, config.path, token, now)) |actor| return actor;
    const signed = config.jwt orelse return null;
    const claims = jwt.claims(arena, signed, token, now) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const subject = claims.get(config.name_claim) orelse return null;
    if (subject != .string or subject.string.len == 0) return null;
    // A token with no scopes named is no one's, unless groups can grant them.
    const granted = claims.get("scope");
    if (granted == null and config.group_scopes.len == 0) return null;
    if (granted != null and granted.? != .string) return null;
    var actor: Actor = .{ .name = try std.fmt.allocPrint(arena, "user:{s}", .{subject.string}), .scopes = .empty };
    if (granted) |text| {
        var names = std.mem.tokenizeScalar(u8, text.string, ' ');
        while (names.next()) |name| {
            if (!std.mem.startsWith(u8, name, prefix)) continue;
            if (std.meta.stringToEnum(Scope, name[prefix.len..])) |scope| actor.scopes.insert(scope);
        }
    }
    if (claims.get(config.groups_claim)) |groups| switch (groups) {
        .array => |items| for (items.items) |item| if (item == .string) grant(&actor, item.string, config.group_scopes),
        .string => |one| grant(&actor, one, config.group_scopes),
        else => {},
    };
    return actor;
}

/// What `group` grants under `group=scope,group=scope`.
fn grant(actor: *Actor, group: []const u8, mapping: []const u8) void {
    var entries = std.mem.tokenizeScalar(u8, mapping, ',');
    while (entries.next()) |entry| {
        const split = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, entry[0..split], " "), group)) continue;
        if (std.meta.stringToEnum(Scope, std.mem.trim(u8, entry[split + 1 ..], " "))) |scope| actor.scopes.insert(scope);
    }
}

/// Whether every entry names a group and a scope that exists.
pub fn validMapping(mapping: []const u8) bool {
    var entries = std.mem.tokenizeScalar(u8, mapping, ',');
    while (entries.next()) |entry| {
        const split = std.mem.indexOfScalar(u8, entry, '=') orelse return false;
        if (std.mem.trim(u8, entry[0..split], " ").len == 0) return false;
        if (std.meta.stringToEnum(Scope, std.mem.trim(u8, entry[split + 1 ..], " ")) == null) return false;
    }
    return true;
}

test "groups grant the scopes they are mapped to" {
    const map = "readers=read, ops = operate,ops=deploy";
    var actor: Actor = .{ .name = "x", .scopes = .empty };
    grant(&actor, "readers", map);
    grant(&actor, "ops", map);
    grant(&actor, "other", map);
    try std.testing.expect(actor.scopes.contains(.read) and actor.scopes.contains(.operate) and actor.scopes.contains(.deploy));
    try std.testing.expect(!actor.scopes.contains(.metrics));
    try std.testing.expect(validMapping(map) and validMapping(""));
    try std.testing.expect(!validMapping("readers") and !validMapping("readers=admin") and !validMapping("=read"));
}

fn service(io: std.Io, arena: std.mem.Allocator, path: []const u8, token: []const u8, now: i64) !?Actor {
    const file = load(io, arena, path) catch |err| {
        std.log.warn("operators file not read: {t}", .{err});
        return null;
    };
    const digest = std.fmt.bytesToHex(admin_auth.digest(token), .lower);
    var found: ?Actor = null;
    // Every one is compared, so timing does not say which matched.
    for (file.operators) |entry| {
        if (entry.token_sha256.len != digest.len or
            !std.crypto.timing_safe.eql([digest.len]u8, entry.token_sha256[0..digest.len].*, digest)) continue;
        if (entry.expires_at <= now) continue;
        var actor: Actor = .{ .name = try std.fmt.allocPrint(arena, "service:{s}", .{entry.name}), .scopes = .empty };
        for (entry.scopes) |scope| actor.scopes.insert(scope);
        found = actor;
    }
    return found;
}

pub fn load(io: std.Io, arena: std.mem.Allocator, path: []const u8) !File {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file));
    return std.json.parseFromSliceLeaky(File, arena, text, .{});
}

/// Records that `actor` is about to change something. Without the record the
/// change is not made.
pub fn begin(a: std.mem.Allocator, connection: *pg_gql.pg_wire.Connection, scope: []const u8, tenant: []const u8, actor: []const u8, method: []const u8, path: []const u8) ![]const u8 {
    var written = try connection.query("INSERT INTO pggql_control.admin_audit (scope, tenant, actor, method, path) " ++
        "VALUES ($1, $2, $3, $4, pg_catalog.left($5, 500)) RETURNING id", &.{
        .{ .text = scope }, .{ .text = tenant }, .{ .text = actor }, .{ .text = method }, .{ .text = path },
    });
    defer written.deinit();
    return a.dupe(u8, written.rows[0].columns[0].?);
}

/// How it ended. A record without a status is a change nobody saw finish.
pub fn finish(connection: *pg_gql.pg_wire.Connection, id: []const u8, status: u16) !void {
    var buffer: [8]u8 = undefined;
    var written = try connection.query("UPDATE pggql_control.admin_audit SET status = $2::int WHERE id = $1::bigint", &.{
        .{ .text = id }, .{ .text = try std.fmt.bufPrint(&buffer, "{d}", .{status}) },
    });
    written.deinit();
}

/// The latest records, newest first.
pub fn latest(a: std.mem.Allocator, connection: *pg_gql.pg_wire.Connection, scope: []const u8, limit: u32) ![]const u8 {
    var buffer: [16]u8 = undefined;
    var found = try connection.query("SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.to_jsonb(r)), '[]') FROM " ++
        "(SELECT id, at, actor, method, path, status, tenant FROM pggql_control.admin_audit WHERE scope = $1 " ++
        "ORDER BY id DESC LIMIT $2::int) r", &.{ .{ .text = scope }, .{ .text = try std.fmt.bufPrint(&buffer, "{d}", .{limit}) } });
    defer found.deinit();
    return a.dupe(u8, found.rows[0].columns[0].?);
}
