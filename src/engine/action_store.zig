//! Asynchronous action calls, kept in the application's database so that any
//! instance can deliver one or answer for it. See docs/decisions/0018.
//!
//! A call is `pending`, then `sending` while one worker holds its lease, then
//! `done` or `error`. What was sent is erased once it is over.
//!
//! A tenant's call carries its schema and tenant, and an instance touches only
//! those of the tenant it serves. See docs/decisions/0023.

const std = @import("std");
const pg_wire = @import("pg_wire");

const Connection = pg_wire.Connection;
const Allocator = std.mem.Allocator;

pub const table = "pggql_control.action_call";

fn text(value: []const u8) pg_wire.QueryParam {
    return .{ .text = value };
}

fn optional(value: ?[]const u8) pg_wire.QueryParam {
    return if (value) |given| .{ .text = given } else .null_;
}

fn run(connection: *Connection, sql: []const u8, params: []const pg_wire.QueryParam) !void {
    var result = try connection.query(sql, params);
    result.deinit();
}

/// Whose calls an instance may touch: nobody's in particular without tenants,
/// else one tenant's for as long as setup places it here at this epoch. The
/// tenant is empty where they share tables: every tenant's calls, and each says
/// whose it is.
pub const Holder = struct { scope: []const u8 = "", tenant: ?[]const u8 = null, epoch: u64 = 0 };

/// The clause for the holder given as parameters `first` and the two after it.
fn held(comptime first: u8) []const u8 {
    const scope = std.fmt.comptimePrint("${d}", .{first});
    const tenant = std.fmt.comptimePrint("${d}", .{first + 1});
    const epoch = std.fmt.comptimePrint("${d}", .{first + 2});
    return "scope = " ++ scope ++ " AND (" ++ tenant ++ "::text IS NULL OR (" ++ tenant ++ " IN ('', tenant)" ++
        " AND pggql_control.serves(scope, " ++ tenant ++ ", " ++ epoch ++ "::bigint)))";
}

/// Whether the connected role may keep calls.
pub fn ready(connection: *Connection) !bool {
    var found = try connection.query("SELECT CASE WHEN to_regclass('" ++ table ++ "') IS NULL THEN false ELSE " ++
        "has_table_privilege('" ++ table ++ "', 'SELECT') AND has_table_privilege('" ++ table ++ "', 'INSERT') " ++
        "AND has_table_privilege('" ++ table ++ "', 'UPDATE') " ++
        "AND EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass('" ++ table ++ "') AND attname = 'scope') END", &.{});
    defer found.deinit();
    return std.mem.eql(u8, found.rows[0].columns[0].?, "t");
}

pub const Submitted = struct {
    action: []const u8,
    /// The caller's; empty without tenants.
    tenant: []const u8,
    role: []const u8,
    /// Session variables, as JSON.
    session: []const u8,
    /// The body the handler will get.
    payload: []const u8,
    /// Client headers to forward, as a JSON object.
    headers: ?[]const u8 = null,
};

/// The new call's ID. A tenant placed elsewhere since stores nothing.
pub fn submit(arena: Allocator, connection: *Connection, holder: Holder, call: Submitted) ![]const u8 {
    var buffer: [20]u8 = undefined;
    var found = try connection.query("INSERT INTO " ++ table ++ " (action, role, session, payload, headers, scope, tenant) " ++
        "SELECT $1, $2, $3::jsonb, $4, $5::jsonb, $6, NULLIF($9, '') " ++
        "WHERE $7::text IS NULL OR pggql_control.serves($6, $7, $8::bigint) RETURNING id", &.{
        text(call.action),       text(call.role),                                             text(call.session),
        text(call.payload),      optional(call.headers),                                      text(holder.scope),
        optional(holder.tenant), text(try std.fmt.bufPrint(&buffer, "{d}", .{holder.epoch})), text(call.tenant),
    });
    defer found.deinit();
    if (found.rows.len == 0) return error.StalePlacement;
    return arena.dupe(u8, found.rows[0].columns[0].?);
}

pub const Stored = struct { id: []const u8, created_at: []const u8, output: ?[]const u8, errors: ?[]const u8 };

pub const Owner = struct { role: []const u8, session: []const u8 };

/// A call of `action` by `tenant`, to whoever asked for it; `owner` null is the operator.
pub fn find(arena: Allocator, connection: *Connection, holder: Holder, tenant: []const u8, action: []const u8, id: []const u8, owner: ?Owner) !?Stored {
    var buffer: [20]u8 = undefined;
    var found = try connection.query("SELECT id, to_char(created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"'), " ++
        "output, errors FROM " ++ table ++ " WHERE id = $1::uuid AND action = $2 " ++
        "AND ($3::text IS NULL OR (role = $3 AND session = $4::jsonb)) AND tenant IS NOT DISTINCT FROM NULLIF($8, '') AND " ++ comptime held(5), &.{
        text(id),                                                    text(action),
        optional(if (owner) |who| who.role else null),               optional(if (owner) |who| who.session else null),
        text(holder.scope),                                          optional(holder.tenant),
        text(try std.fmt.bufPrint(&buffer, "{d}", .{holder.epoch})), text(tenant),
    });
    defer found.deinit();
    if (found.rows.len == 0) return null;
    const columns = found.rows[0].columns;
    return .{
        .id = try arena.dupe(u8, columns[0].?),
        .created_at = try arena.dupe(u8, columns[1].?),
        .output = if (columns[2]) |value| try arena.dupe(u8, value) else null,
        .errors = if (columns[3]) |value| try arena.dupe(u8, value) else null,
    };
}

pub const Claimed = struct { id: []const u8, payload: []const u8, headers: ?[]const u8, lease: []const u8, tenant: ?[]const u8 };

/// The oldest pending calls of `action`, now this worker's for `seconds`.
pub fn claim(arena: Allocator, connection: *Connection, holder: Holder, action: []const u8, seconds: u32, limit: usize) ![]const Claimed {
    var buffer: [3][20]u8 = undefined;
    var found = try connection.query("UPDATE " ++ table ++ " SET status = 'sending', " ++
        "claimed_until = clock_timestamp() + make_interval(secs => $2::int) " ++
        "WHERE id IN (SELECT id FROM " ++ table ++ " WHERE action = $1 AND status = 'pending' AND " ++ comptime held(4) ++ " " ++
        "ORDER BY created_at LIMIT $3::int FOR UPDATE SKIP LOCKED) RETURNING id, payload, headers, claimed_until, tenant", &.{
        text(action),
        text(try std.fmt.bufPrint(&buffer[0], "{d}", .{seconds})),
        text(try std.fmt.bufPrint(&buffer[1], "{d}", .{limit})),
        text(holder.scope),
        optional(holder.tenant),
        text(try std.fmt.bufPrint(&buffer[2], "{d}", .{holder.epoch})),
    });
    defer found.deinit();
    const out = try arena.alloc(Claimed, found.rows.len);
    for (found.rows, out) |row, *claimed| claimed.* = .{
        .id = try arena.dupe(u8, row.columns[0].?),
        .payload = try arena.dupe(u8, row.columns[1].?),
        .headers = if (row.columns[2]) |value| try arena.dupe(u8, value) else null,
        .lease = try arena.dupe(u8, row.columns[3].?),
        .tenant = if (row.columns[4]) |value| try arena.dupe(u8, value) else null,
    };
    return out;
}

/// Records how a call ended, unless its lease has since passed to another.
pub fn finish(connection: *Connection, id: []const u8, lease: []const u8, output: ?[]const u8, errors: ?[]const u8) !void {
    try run(connection, "UPDATE " ++ table ++ " SET status = CASE WHEN $4::json IS NULL THEN 'done' ELSE 'error' END, " ++
        "output = $3::json, errors = $4::json, payload = NULL, headers = NULL, claimed_until = NULL " ++
        "WHERE id = $1::uuid AND status = 'sending' AND claimed_until = $2::timestamptz", &.{
        text(id), text(lease), optional(output), optional(errors),
    });
}

/// Gives back a claimed call that was never sent.
pub fn unclaim(connection: *Connection, id: []const u8, lease: []const u8) !void {
    try run(connection, "UPDATE " ++ table ++ " SET status = 'pending', claimed_until = NULL " ++
        "WHERE id = $1::uuid AND status = 'sending' AND claimed_until = $2::timestamptz", &.{ text(id), text(lease) });
}

/// Calls whose worker died while sending. Whether the handler acted is not
/// known: an idempotent one is sent again, any other ends in `errors`.
pub fn recover(connection: *Connection, holder: Holder, action: []const u8, idempotent: bool, errors: []const u8) !void {
    var buffer: [20]u8 = undefined;
    const epoch = try std.fmt.bufPrint(&buffer, "{d}", .{holder.epoch});
    const expired = " WHERE action = $1 AND status = 'sending' AND claimed_until < clock_timestamp() AND ";
    if (idempotent) {
        try run(connection, "UPDATE " ++ table ++ " SET status = 'pending', claimed_until = NULL" ++ expired ++ comptime held(2), &.{
            text(action), text(holder.scope), optional(holder.tenant), text(epoch),
        });
    } else try run(connection, "UPDATE " ++ table ++ " SET status = 'error', errors = $2::json, payload = NULL, " ++
        "headers = NULL, claimed_until = NULL" ++ expired ++ comptime held(3), &.{
        text(action), text(errors), text(holder.scope), optional(holder.tenant), text(epoch),
    });
}
