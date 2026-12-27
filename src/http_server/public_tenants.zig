//! The tenants an application's own table lists as public, for callers with no
//! identity where tenants share tables. One is public for as long as its row is
//! there, so a view can choose them.

const std = @import("std");
const pg_gql = @import("pg_gql");

const tenancy_mod = pg_gql.engine.tenancy;
const Pool = pg_gql.pg_wire.Pool;

const PublicTenants = @This();

target: []const u8,
epoch: u64,
pool: *Pool,
io: std.Io,
sql: []const u8,

/// `arena` outlives the server. The names were checked to hold no quote.
pub fn create(arena: std.mem.Allocator, served: *const tenancy_mod.Tenancy, rule: tenancy_mod.Manifest.Public, pool: *Pool, io: std.Io) !*PublicTenants {
    const schema, const table = @import("registered.zig").split(rule.table);
    const self = try arena.create(PublicTenants);
    self.* = .{
        .target = served.target,
        .epoch = served.epoch,
        .pool = pool,
        .io = io,
        // The column's own text, so one tenant has one name whatever the caller wrote.
        .sql = try std.fmt.allocPrint(arena, "SELECT \"{s}\"::pg_catalog.text FROM \"{s}\".\"{s}\" WHERE \"{s}\" = $1 LIMIT 1", .{ rule.column, schema, table, rule.column }),
    };
    return self;
}

pub fn directory(self: *PublicTenants) tenancy_mod.Directory {
    return .{ .context = self, .resolveFn = resolve };
}

/// Fails unless the server can read the table, so a wrong name stops startup.
pub fn check(self: *PublicTenants) !void {
    var lease = try self.pool.acquire(self.io);
    defer lease.release(self.io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 5000;
    var result = lease.conn.query(self.sql, &.{.null_}) catch |err| {
        lease.markBrokenUnless(err);
        return if (err == error.ServerError) error.PublicTenantsUnreadable else err;
    };
    result.deinit();
}

/// Asked for every request, so removing the row takes effect at once. What is
/// not of the column's type is no tenant.
fn resolve(context: *anyopaque, arena: std.mem.Allocator, query: tenancy_mod.Query) tenancy_mod.ResolveError!tenancy_mod.Placement {
    const self: *PublicTenants = @ptrCast(@alignCast(context));
    const wanted = query.tenant orelse return error.Denied;
    if (wanted.len == 0 or std.mem.indexOfScalar(u8, wanted, 0) != null) return error.Denied;
    var lease = self.pool.acquire(self.io) catch return error.Unavailable;
    defer lease.release(self.io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 5000;
    var result = lease.conn.query(self.sql, &.{.{ .text = wanted }}) catch |err| {
        lease.markBrokenUnless(err);
        return if (err == error.ServerError) error.Denied else error.Unavailable;
    };
    defer result.deinit();
    if (result.rows.len != 1) return error.Denied;
    const id = result.rows[0].columns[0] orelse return error.Denied;
    return .{ .tenant = try arena.dupe(u8, id), .target = self.target, .epoch = self.epoch, .valid_ms = tenancy_mod.public_valid_ms };
}
