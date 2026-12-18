//! One request budget for each role, whichever replica is asked: a row of the
//! database, counted by the database's clock. See docs/decisions/0024.

const std = @import("std");
const pg_wire = @import("pg_wire");

const Connection = pg_wire.Connection;

/// Whose budget: a tenant's schema and ID where there is one, and the role.
pub const Bucket = struct { scope: []const u8 = "", tenant: []const u8 = "", role: []const u8 };

pub const Taken = struct {
    admitted: bool,
    /// Until the database's next minute.
    reset_ms: u32,
};

/// A minute behind the row's is a transaction that began before the boundary,
/// and counts into the row. Further behind is a clock that went back.
const sql =
    "WITH clock AS (SELECT EXTRACT(EPOCH FROM pg_catalog.clock_timestamp())::numeric AS at), " ++
    "taken AS (INSERT INTO pggql_control.rate AS r (scope, tenant, role, minute, used) " ++
    "SELECT $1, $2, $3, pg_catalog.floor(at / 60)::bigint, 1 FROM clock " ++
    "ON CONFLICT (scope, tenant, role) DO UPDATE SET " ++
    "minute = CASE WHEN r.minute BETWEEN excluded.minute AND excluded.minute + 1 THEN r.minute ELSE excluded.minute END, " ++
    "used = CASE WHEN r.minute BETWEEN excluded.minute AND excluded.minute + 1 THEN r.used + 1 ELSE 1 END " ++
    "WHERE r.minute NOT BETWEEN excluded.minute AND excluded.minute + 1 OR r.used < $4::int " ++
    "RETURNING 1) " ++
    "SELECT (SELECT pg_catalog.count(*) FROM taken), pg_catalog.ceil((60 - pg_catalog.mod(at, 60)) * 1000)::int FROM clock";

/// Counts one request, unless the minute's `limit` is already spent.
pub fn take(connection: *Connection, bucket: Bucket, limit: u32) !Taken {
    var buffer: [16]u8 = undefined;
    var found = try connection.query(sql, &.{
        .{ .text = bucket.scope },                                   .{ .text = bucket.tenant }, .{ .text = bucket.role },
        .{ .text = try std.fmt.bufPrint(&buffer, "{d}", .{limit}) },
    });
    defer found.deinit();
    const columns = found.rows[0].columns;
    return .{ .admitted = std.mem.eql(u8, columns[0].?, "1"), .reset_ms = try std.fmt.parseInt(u32, columns[1].?, 10) };
}

/// Removes counters of minutes gone by, which keys of their own would pile up.
pub fn prune(connection: *Connection) !void {
    var done = try connection.query("DELETE FROM pggql_control.rate WHERE minute < " ++
        "pg_catalog.floor(EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) / 60)::bigint - 1", &.{});
    done.deinit();
}

/// Whether the connected role may count, and where `pruning`, remove.
pub fn ready(connection: *Connection, pruning: bool) !bool {
    var found = try connection.query("SELECT CASE WHEN pg_catalog.to_regclass('pggql_control.rate') IS NULL THEN false ELSE " ++
        "pg_catalog.has_table_privilege('pggql_control.rate', 'SELECT') AND pg_catalog.has_table_privilege('pggql_control.rate', 'INSERT') " ++
        "AND pg_catalog.has_table_privilege('pggql_control.rate', 'UPDATE') " ++
        "AND (NOT $1::boolean OR pg_catalog.has_table_privilege('pggql_control.rate', 'DELETE')) END", &.{.{ .text = if (pruning) "t" else "f" }});
    defer found.deinit();
    return std.mem.eql(u8, found.rows[0].columns[0].?, "t");
}
