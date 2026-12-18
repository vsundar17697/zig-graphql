//! What the database says is served, so that every replica serves it: an
//! activation is recorded there with a sequence, and each replica polls for one
//! it has not taken up. Polling, so there is no notification to lose. See
//! docs/decisions/0029.

const std = @import("std");
const pg_gql = @import("pg_gql");
const Connection = pg_gql.pg_wire.Connection;

pub const max_seconds = 60;

pub const Published = struct { sequence: u64, metadata: []const u8 };

/// Zero where nothing was ever published.
pub fn sequence(connection: *Connection, scope: []const u8) !u64 {
    var found = try connection.query("SELECT sequence FROM pggql_control.published WHERE scope = $1", &.{.{ .text = scope }});
    defer found.deinit();
    if (found.rows.len == 0) return 0;
    return std.fmt.parseInt(u64, found.rows[0].columns[0].?, 10);
}

pub fn latest(a: std.mem.Allocator, connection: *Connection, scope: []const u8) !?Published {
    var found = try connection.query("SELECT sequence, metadata FROM pggql_control.published WHERE scope = $1", &.{.{ .text = scope }});
    defer found.deinit();
    if (found.rows.len == 0) return null;
    const columns = found.rows[0].columns;
    return .{ .sequence = try std.fmt.parseInt(u64, columns[0].?, 10), .metadata = try a.dupe(u8, columns[1].?) };
}

/// Records the next publication, unless another has been made since `from`.
pub fn advance(connection: *Connection, scope: []const u8, from: u64, revision: []const u8, metadata: []const u8) !bool {
    var buffer: [24]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{d}", .{from});
    var written = try connection.query(if (from == 0)
        "INSERT INTO pggql_control.published (scope, sequence, revision, metadata) " ++
            "VALUES ($1, $2::bigint + 1, $3, $4) ON CONFLICT (scope) DO NOTHING RETURNING sequence"
    else
        "UPDATE pggql_control.published SET sequence = sequence + 1, revision = $3, metadata = $4, at = now() " ++
            "WHERE scope = $1 AND sequence = $2::bigint RETURNING sequence", &.{
        .{ .text = scope }, .{ .text = text }, .{ .text = revision }, .{ .text = metadata },
    });
    defer written.deinit();
    return written.rows.len == 1;
}
