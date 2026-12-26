//! Delivery of the events triggers record. See docs/decisions/0022.
//!
//! An event is `pending`, then `sending` while one worker holds its lease, then
//! `delivered` or `error`. A lease is a token: what a worker says after losing
//! it changes nothing. Every statement here that names a schema leaves `public`
//! to the search path, so an instance sees only the tenant it serves.

const std = @import("std");
const pg_wire = @import("pg_wire");

const Connection = pg_wire.Connection;
const Allocator = std.mem.Allocator;

/// Leases that may lapse before an event is given up on: one that stops its
/// worker would otherwise be sent for ever.
pub const max_lost = 5;

/// One trigger's events: those of the table it is installed on.
pub const Source = struct { trigger: []const u8, table: []const u8, relation: []const u8 };

/// Of parameters $1, $2 and $3 as `Source` gives them.
const of_source = "e.trigger_name = $1 AND e.table_name = $2 AND e.table_schema = (SELECT n.nspname " ++
    "FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = pg_catalog.to_regclass($3))";

/// What an instance may touch: the schemas it serves and, where it serves a
/// tenant, that tenant's events for as long as setup places it here at this
/// epoch. Asked of the database each time, so a failover stops an old instance.
pub const Served = struct {
    /// Declared schemas beside the current one, as a JSON array.
    schemas: []const u8,
    /// Null without tenants, and empty where they share tables: then every
    /// tenant's events are served, and each says whose it is.
    tenant: ?[]const u8 = null,
    epoch: u64 = 0,
};

/// Of parameters $1, $2 and $3 as `Served` gives them.
const served = "e.scope IN (SELECT pg_catalog.current_schema() UNION SELECT pg_catalog.jsonb_array_elements_text($1::jsonb)) " ++
    "AND " ++ placed("$2", "$3");

/// Of the tenant and the epoch of a `Served`, given as these parameters.
fn placed(comptime tenant: []const u8, comptime epoch: []const u8) []const u8 {
    return "(" ++ tenant ++ "::text IS NULL OR (" ++ tenant ++ " IN ('', e.tenant) AND pggql_control.serves(e.scope, " ++ tenant ++ ", " ++ epoch ++ "::bigint)))";
}

const stamp = "pg_catalog.rtrim(pg_catalog.rtrim(to_char({s} AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US'), '0'), '.')";

fn when(comptime column: []const u8) []const u8 {
    return comptime std.fmt.comptimePrint(stamp, .{column});
}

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

fn number(a: Allocator, value: anytype) !pg_wire.QueryParam {
    return text(try std.fmt.allocPrint(a, "{d}", .{value}));
}

/// The first column of the first row, or null.
fn one(a: Allocator, connection: *Connection, sql: []const u8, params: []const pg_wire.QueryParam) !?[]const u8 {
    var found = try connection.query(sql, params);
    defer found.deinit();
    if (found.rows.len == 0) return null;
    return if (found.rows[0].columns[0]) |value| try a.dupe(u8, value) else null;
}

/// Whether the connected role may deliver.
pub fn ready(connection: *Connection) !bool {
    var found = try connection.query("SELECT CASE WHEN pg_catalog.to_regclass('pggql_control.event_invocation') IS NULL THEN false ELSE " ++
        "pg_catalog.has_table_privilege('pggql_control.event', 'SELECT') AND pg_catalog.has_table_privilege('pggql_control.event', 'UPDATE') " ++
        "AND pg_catalog.has_table_privilege('pggql_control.event_invocation', 'SELECT') " ++
        "AND pg_catalog.has_table_privilege('pggql_control.event_invocation', 'INSERT') END", &.{});
    defer found.deinit();
    return std.mem.eql(u8, found.rows[0].columns[0].?, "t");
}

/// Whether an event keeps the tenant its row names. A database set up by an
/// earlier release loses it.
pub fn keepsRowTenant(connection: *Connection) !bool {
    var found = try connection.query("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_proc WHERE oid = pg_catalog.to_regprocedure('pggql_control.stamp()') " ++
        "AND pg_catalog.strpos(prosrc, ', NEW.tenant)') > 0)", &.{});
    defer found.deinit();
    return std.mem.eql(u8, found.rows[0].columns[0].?, "t");
}

pub const Claimed = struct {
    id: []const u8,
    lease: []const u8,
    /// Attempts recorded before this one.
    tries: u32,
    /// Of the table.
    schema: []const u8,
    created_at: []const u8,
    op: []const u8,
    old: ?[]const u8,
    new: ?[]const u8,
    session: ?[]const u8,
    /// Whose it is, or null where it is nobody's in particular.
    tenant: ?[]const u8,
};

/// The oldest due events of `source`, now this worker's for `seconds`.
pub fn claim(a: Allocator, connection: *Connection, source: Source, holder: Served, seconds: u32, limit: usize) ![]const Claimed {
    // Materialized, so that no plan locks and takes more than the limit.
    var found = try connection.query("WITH due AS MATERIALIZED (SELECT e.id FROM pggql_control.event e " ++
        "WHERE e.status = 'pending' AND e.due_at <= pg_catalog.now() AND " ++ of_source ++
        " AND " ++ comptime placed("$6", "$7") ++ " ORDER BY e.due_at, e.sequence LIMIT $5::int FOR UPDATE SKIP LOCKED) " ++
        "UPDATE pggql_control.event u SET status = 'sending', lease = pg_catalog.gen_random_uuid(), " ++
        "claimed_until = pg_catalog.clock_timestamp() + pg_catalog.make_interval(secs => $4::int) FROM due WHERE u.id = due.id " ++
        "RETURNING u.id, u.lease, u.tries, u.table_schema, " ++ when("u.created_at") ++ ", u.op, u.old, u.new, u.session, u.tenant", &.{
        text(source.trigger),        text(source.table),   text(source.relation),
        try number(a, seconds),      try number(a, limit), optional(holder.tenant),
        try number(a, holder.epoch),
    });
    defer found.deinit();
    const out = try a.alloc(Claimed, found.rows.len);
    for (found.rows, out) |row, *claimed| {
        var copied: [10]?[]const u8 = undefined;
        for (&copied, row.columns[0..10]) |*to, from| to.* = if (from) |value| try a.dupe(u8, value) else null;
        claimed.* = .{
            .id = copied[0].?,
            .lease = copied[1].?,
            .tries = try std.fmt.parseInt(u32, copied[2].?, 10),
            .schema = copied[3].?,
            .created_at = copied[4].?,
            .op = copied[5].?,
            .old = copied[6],
            .new = copied[7],
            .session = copied[8],
            .tenant = copied[9],
        };
    }
    return out;
}

/// Events whose worker stopped while sending. Whether the receiver acted is not
/// known, so they are sent again under the same ID.
pub fn recover(a: Allocator, connection: *Connection, source: Source, holder: Served) !void {
    try run(connection, "UPDATE pggql_control.event e SET lost = lost + 1, lease = NULL, claimed_until = NULL, " ++
        "status = CASE WHEN lost + 1 >= $4::int THEN 'error' ELSE 'pending' END " ++
        "WHERE e.status = 'sending' AND e.claimed_until < pg_catalog.clock_timestamp() AND " ++ of_source ++
        " AND " ++ comptime placed("$5", "$6"), &.{
        text(source.trigger),    text(source.table),          text(source.relation), try number(a, max_lost),
        optional(holder.tenant), try number(a, holder.epoch),
    });
}

/// Gives back a claimed event that was never sent.
pub fn unclaim(connection: *Connection, id: []const u8, lease: []const u8) !void {
    try run(connection, "UPDATE pggql_control.event SET status = 'pending', lease = NULL, claimed_until = NULL " ++
        "WHERE id = $1::uuid AND lease = $2::uuid", &.{ text(id), text(lease) });
}

pub const Attempt = struct {
    /// Null where nothing answered.
    http_status: ?u16,
    /// The answer, or why there was none.
    response: []const u8,
    /// `delivered`, `error`, or `pending` to be tried again after `delay`.
    status: enum { delivered, @"error", pending },
    delay: u32 = 0,
    /// Where it was sent, as declared then.
    url: []const u8 = "",
};

/// Records one attempt. The event changes only if `lease` still holds it.
pub fn finish(a: Allocator, connection: *Connection, id: []const u8, lease: []const u8, attempt: Attempt) !void {
    try run(connection, "WITH kept AS (UPDATE pggql_control.event SET status = $3, tries = tries + 1, lease = NULL, " ++
        "claimed_until = NULL, due_at = pg_catalog.clock_timestamp() + pg_catalog.make_interval(secs => $4::int) " ++
        "WHERE id = $1::uuid AND lease = $2::uuid) " ++
        "INSERT INTO pggql_control.event_invocation (event_id, http_status, response, url) " ++
        "SELECT id, $5::int, $6, $7 FROM pggql_control.event WHERE id = $1::uuid", &.{
        text(id),                                                            text(lease),
        text(@tagName(attempt.status)),                                      try number(a, attempt.delay),
        if (attempt.http_status) |status| try number(a, status) else .null_, text(attempt.response),
        text(attempt.url),
    });
}

const event_json = "pg_catalog.jsonb_build_object('id', e.id, 'trigger_name', e.trigger_name, 'schema_name', e.table_schema, " ++
    "'table_name', e.table_name, 'payload', pg_catalog.jsonb_build_object('op', e.op, 'data', " ++
    "pg_catalog.jsonb_build_object('old', e.old, 'new', e.new), 'session_variables', e.session), " ++
    "'tenant', e.tenant, 'status', e.status, 'tries', e.tries, 'created_at', " ++ when("e.created_at") ++ ", " ++
    "'next_attempt_at', CASE WHEN e.status = 'pending' THEN " ++ when("e.due_at") ++ " END)";

pub const Filter = struct { trigger: ?[]const u8 = null, status: ?[]const u8 = null, tenant: ?[]const u8 = null, limit: u32 = 50 };

/// The served schemas' backlog by trigger and status, and the newest events.
pub fn list(a: Allocator, connection: *Connection, holder: Served, filter: Filter) ![]const u8 {
    return (try one(a, connection, "SELECT pg_catalog.jsonb_build_object('counts', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(c)) " ++
        "FROM (SELECT e.trigger_name, e.status, count(*) AS events, " ++ comptime when("min(e.created_at)") ++ " AS oldest " ++
        "FROM pggql_control.event e WHERE " ++ served ++ " AND ($7::text IS NULL OR e.tenant = $7) GROUP BY 1, 2 ORDER BY 1, 2) c), '[]'), " ++
        "'events', COALESCE((SELECT pg_catalog.jsonb_agg(f.event) FROM (SELECT " ++ event_json ++ " AS event FROM pggql_control.event e " ++
        "WHERE " ++ served ++ " AND ($4::text IS NULL OR e.trigger_name = $4) AND ($5::text IS NULL OR e.status = $5) AND ($7::text IS NULL OR e.tenant = $7) " ++
        "ORDER BY e.sequence DESC LIMIT $6::int) f), '[]'))", &.{
        text(holder.schemas),     optional(holder.tenant), try number(a, holder.epoch),
        optional(filter.trigger), optional(filter.status), try number(a, filter.limit),
        optional(filter.tenant),
    })).?;
}

/// What one trigger still has to send or has given up on.
pub const Backlog = struct {
    trigger: []const u8,
    pending: []const u8,
    sending: []const u8,
    failed: []const u8,
    /// Since the oldest unsent one was written.
    lag_seconds: []const u8,
};

pub fn backlog(a: Allocator, connection: *Connection, holder: Served) ![]const Backlog {
    var found = try connection.query("SELECT e.trigger_name, count(*) FILTER (WHERE e.status = 'pending'), " ++
        "count(*) FILTER (WHERE e.status = 'sending'), count(*) FILTER (WHERE e.status = 'error'), " ++
        "COALESCE(EXTRACT(EPOCH FROM pg_catalog.now() - min(e.created_at) FILTER (WHERE e.status <> 'error'))::numeric(20, 3), 0) " ++
        "FROM pggql_control.event e WHERE e.status IN ('pending', 'sending', 'error') AND " ++ served ++ " GROUP BY 1", &.{
        text(holder.schemas), optional(holder.tenant), try number(a, holder.epoch),
    });
    defer found.deinit();
    const out = try a.alloc(Backlog, found.rows.len);
    for (out, found.rows) |*one_, row| one_.* = .{
        .trigger = try a.dupe(u8, row.columns[0].?),
        .pending = try a.dupe(u8, row.columns[1].?),
        .sending = try a.dupe(u8, row.columns[2].?),
        .failed = try a.dupe(u8, row.columns[3].?),
        .lag_seconds = try a.dupe(u8, row.columns[4].?),
    };
    return out;
}

/// One event and its latest attempts, or null where there is none served.
pub fn find(a: Allocator, connection: *Connection, holder: Served, id: []const u8) !?[]const u8 {
    return one(a, connection, "SELECT pg_catalog.jsonb_build_object('event', " ++ event_json ++ ", 'invocations', COALESCE((" ++
        "SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(i)) FROM (SELECT v.url, v.http_status, v.response, " ++ comptime when("v.at") ++ " AS at " ++
        "FROM pggql_control.event_invocation v WHERE v.event_id = e.id ORDER BY v.id DESC LIMIT 100) i), '[]')) " ++
        "FROM pggql_control.event e WHERE " ++ served ++ " AND e.id = $4::uuid", &.{ text(holder.schemas), optional(holder.tenant), try number(a, holder.epoch), text(id) });
}

/// Sends an event again, under its ID and with all its attempts. False where
/// there is none, or one is being sent.
pub fn redeliver(a: Allocator, connection: *Connection, holder: Served, id: []const u8) !bool {
    return try one(a, connection, "UPDATE pggql_control.event e SET status = 'pending', tries = 0, lost = 0, due_at = pg_catalog.now() " ++
        "WHERE " ++ served ++ " AND e.id = $4::uuid AND e.status <> 'sending' RETURNING id", &.{
        text(holder.schemas), optional(holder.tenant), try number(a, holder.epoch), text(id),
    }) != null;
}

/// An event of the operator's own making, for `tenant` where tenants share the
/// table. Its ID.
pub fn invoke(a: Allocator, connection: *Connection, source: Source, holder: Served, tenant: ?[]const u8, payload: []const u8) !?[]const u8 {
    return one(a, connection, "INSERT INTO pggql_control.event (scope, trigger_name, table_schema, table_name, op, new, session, tenant) " ++
        "SELECT n.nspname, $1, n.nspname, $2, 'MANUAL', $4::jsonb, '{\"x-hasura-role\":\"admin\"}', $7 " ++
        "FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace " ++
        "WHERE c.oid = pg_catalog.to_regclass($3) " ++
        "AND ($5::text IS NULL OR pggql_control.serves(n.nspname, $5, $6::bigint)) RETURNING id", &.{
        text(source.trigger), text(source.table),      text(source.relation),
        text(payload),        optional(holder.tenant), try number(a, holder.epoch),
        optional(tenant),
    });
}

pub const Cleanup = struct { older_than_seconds: u64, statuses: []const u8, trigger: ?[]const u8 = null, tenant: ?[]const u8 = null, limit: u32 };

/// Removes old events and their attempts. One being sent is never removed.
pub fn prune(a: Allocator, connection: *Connection, holder: Served, cleanup: Cleanup) !u32 {
    const removed = (try one(a, connection, "WITH old AS MATERIALIZED (SELECT e.id FROM pggql_control.event e " ++
        "WHERE " ++ served ++ " AND e.status IN (SELECT pg_catalog.jsonb_array_elements_text($4::jsonb)) AND e.status <> 'sending' " ++
        "AND e.created_at <= pg_catalog.now() - pg_catalog.make_interval(secs => $5::double precision) " ++
        "AND ($6::text IS NULL OR e.trigger_name = $6) AND ($8::text IS NULL OR e.tenant = $8) ORDER BY e.sequence LIMIT $7::int FOR UPDATE SKIP LOCKED), " ++
        "gone AS (DELETE FROM pggql_control.event d USING old WHERE d.id = old.id RETURNING 1) " ++
        "SELECT count(*) FROM gone", &.{
        text(holder.schemas),                      optional(holder.tenant),
        try number(a, holder.epoch),               text(cleanup.statuses),
        try number(a, cleanup.older_than_seconds), optional(cleanup.trigger),
        try number(a, cleanup.limit),              optional(cleanup.tenant),
    })).?;
    return std.fmt.parseInt(u32, removed, 10);
}
