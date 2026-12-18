//! Members an application's own table registers. A verified subject with a row
//! there belongs to the served tenant for as long as the row does. Anyone the
//! manifest lists is decided by the list alone, so a suspension holds.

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
    var table: []const u8 = rule.table;
    var schema: []const u8 = "public";
    if (std.mem.indexOfScalar(u8, table, '.')) |dot| {
        schema = table[0..dot];
        table = table[dot + 1 ..];
    }
    const self = try arena.create(Registered);
    self.* = .{
        .listed = served.directory,
        .rule = rule,
        .tenant = served.tenant,
        .target = served.target,
        .epoch = served.epoch,
        .pool = pool,
        .io = io,
        .sql = try std.fmt.allocPrint(arena, "SELECT 1 FROM \"{s}\".\"{s}\" WHERE \"{s}\" = $1 LIMIT 1", .{ schema, table, rule.column }),
    };
    return self;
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
    var result = lease.conn.query(self.sql, &.{.null_}) catch |err| {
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
        if (!try self.has(query.identity.subject)) return error.Denied;
        return .{ .tenant = self.tenant, .target = self.target, .epoch = self.epoch, .valid_ms = 30_000 };
    };
}

/// Asked for every request, so removing the row takes effect at once. The
/// subject is compared as the column's type; one that is not of that type is
/// nobody's.
fn has(self: *Registered, subject: []const u8) error{Unavailable}!bool {
    if (std.mem.indexOfScalar(u8, subject, 0) != null) return false;
    var lease = self.pool.acquire(self.io) catch return error.Unavailable;
    defer lease.release(self.io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 5000;
    var result = lease.conn.query(self.sql, &.{.{ .text = subject }}) catch |err| {
        lease.markBrokenUnless(err);
        return if (err == error.ServerError) false else error.Unavailable;
    };
    defer result.deinit();
    return result.rows.len != 0;
}
