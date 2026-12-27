//! Members an application's own table registers. A verified subject with a row
//! there belongs to the served tenant, or where tenants share tables to the one
//! the row names, for as long as the row does. Anyone the manifest lists is
//! decided by the list alone, so a suspension holds.

const std = @import("std");
const pg_gql = @import("pg_gql");

const tenancy_mod = pg_gql.engine.tenancy;
const Pool = pg_gql.pg_wire.Pool;

const Registered = @This();

/// What the manifest answers on its own.
listed: tenancy_mod.Directory,
rule: tenancy_mod.Registration,
tenant: []const u8,
target: []const u8,
epoch: u64,
pool: *Pool,
io: std.Io,
sql: []const u8,

/// `arena` outlives the server. The names are quoted here and were checked to
/// hold no quote when the manifest was read.
pub fn create(arena: std.mem.Allocator, served: *const tenancy_mod.Tenancy, rule: tenancy_mod.Registration, pool: *Pool, io: std.Io) !*Registered {
    const schema, const table = split(rule.table);
    const self = try arena.create(Registered);
    self.* = .{
        .listed = served.directory,
        .rule = rule,
        .tenant = served.tenant,
        .target = served.target,
        .epoch = served.epoch,
        .pool = pool,
        .io = io,
        .sql = if (rule.tenant) |tenant|
            // Two rows are enough to know that the caller has to choose.
            try std.fmt.allocPrint(arena, "SELECT DISTINCT \"{s}\"::pg_catalog.text FROM \"{s}\".\"{s}\" WHERE \"{s}\" = $1 AND \"{s}\" IS NOT NULL " ++
                "AND ($2::pg_catalog.text IS NULL OR \"{s}\"::pg_catalog.text = $2){s} LIMIT 2", .{
                // zig fmt: off
                tenant, schema, table, rule.column, tenant, tenant,
                if (rule.role) |role| try std.fmt.allocPrint(arena, " AND \"{s}\"::pg_catalog.text = $3", .{role}) else "",
                // zig fmt: on
            })
        else
            try std.fmt.allocPrint(arena, "SELECT 1 FROM \"{s}\".\"{s}\" WHERE \"{s}\" = $1 LIMIT 1", .{ schema, table, rule.column }),
    };
    return self;
}

/// The schema and name of a table the manifest names.
pub fn split(named: []const u8) struct { []const u8, []const u8 } {
    const dot = std.mem.indexOfScalar(u8, named, '.') orelse return .{ "public", named };
    return .{ named[0..dot], named[dot + 1 ..] };
}

pub fn directory(self: *Registered) tenancy_mod.Directory {
    return .{ .context = self, .resolveFn = resolve };
}

/// Fails unless the server can read the table, so a wrong name stops startup
/// instead of refusing everyone.
pub fn check(self: *Registered) !void {
    var lease = try self.pool.acquire(self.io);
    defer lease.release(self.io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 5000;
    var result = lease.conn.query(self.sql, ([_]pg_gql.pg_wire.QueryParam{ .null_, .null_, .null_ })[0..self.parameters()]) catch |err| {
        lease.markBrokenUnless(err);
        return if (err == error.ServerError) error.RegisteredMembersUnreadable else err;
    };
    result.deinit();
}

fn resolve(context: *anyopaque, arena: std.mem.Allocator, query: tenancy_mod.Query) tenancy_mod.ResolveError!tenancy_mod.Placement {
    const self: *Registered = @ptrCast(@alignCast(context));
    return self.listed.resolveFn(self.listed.context, arena, query) catch |err| {
        if (err != error.Denied or !self.rule.admits(query, self.tenant)) return err;
        if (!self.rule.ready) return error.Unavailable;
        const tenant = try self.find(arena, query) orelse return error.Denied;
        return .{ .tenant = tenant, .target = self.target, .epoch = self.epoch, .valid_ms = 30_000 };
    };
}

/// Asked for every request, so removing the row takes effect at once. The
/// subject is compared as the column's type; one that is not of that type is
/// nobody's.
fn find(self: *Registered, arena: std.mem.Allocator, query: tenancy_mod.Query) error{ Unavailable, Ambiguous, OutOfMemory }!?[]const u8 {
    const subject = query.identity.subject;
    for ([_][]const u8{ subject, query.tenant orelse "" }) |value| if (std.mem.indexOfScalar(u8, value, 0) != null) return null;
    var lease = self.pool.acquire(self.io) catch return error.Unavailable;
    defer lease.release(self.io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 5000;
    const bound = [_]pg_gql.pg_wire.QueryParam{ .{ .text = subject }, if (query.tenant) |claimed| .{ .text = claimed } else .null_, .{ .text = query.role } };
    var result = lease.conn.query(self.sql, bound[0..self.parameters()]) catch |err| {
        lease.markBrokenUnless(err);
        return if (err == error.ServerError) null else error.Unavailable;
    };
    defer result.deinit();
    if (result.rows.len == 0) return null;
    if (self.rule.tenant == null) return self.tenant;
    if (result.rows.len != 1) return error.Ambiguous;
    return try arena.dupe(u8, result.rows[0].columns[0].?);
}

fn parameters(self: *const Registered) usize {
    if (self.rule.tenant == null) return 1;
    return if (self.rule.role == null) 2 else 3;
}
