//! One isolation model per project, chosen at setup and written into every
//! database it uses. The record decides where migrations go and what a server
//! accepts. Nothing updates it: another model is another project.

const std = @import("std");
const json = @import("json");
const log = std.log.scoped(.tenancy);
const pg_wire = @import("pg_wire");
const tenancy = @import("root.zig");

const Connection = pg_wire.Connection;

pub const Model = enum { database, schema, shared };

/// The server's own schema (PostgreSQL reserves `pg_`). Never tracked, never a
/// tenant's.
pub const control_schema = "pggql_control";

/// The advisory lock that orders tenant writes against a change of placement.
/// Whatever writes to a tenant holds it shared.
pub const placement_lock = "7308900317717";

/// What one database is bound to.
pub const Record = struct { project: []const u8, model: Model, target: []const u8 };

pub const Refusal = error{
    ProjectNotSetUp,
    ProjectMismatch,
    IsolationMismatch,
    TargetMismatch,
    UnsupportedRecord,
};

pub fn compare(found: Record, wanted: Record) Refusal!void {
    if (!std.mem.eql(u8, found.project, wanted.project)) return error.ProjectMismatch;
    if (found.model != wanted.model) return error.IsolationMismatch;
    if (!std.mem.eql(u8, found.target, wanted.target)) return error.TargetMismatch;
}

/// Whether a server may serve a database holding `record`.
pub fn admit(record: ?Record, pinned: ?*const tenancy.Tenancy) (Refusal || error{ MissingIsolation, TenancyRequired })!void {
    const serving = pinned orelse {
        // The choice is made even with one tenant. Without membership checks
        // only a database of one tenant is safe.
        const found = record orelse return error.ProjectNotSetUp;
        if (found.model != .database) return error.TenancyRequired;
        return;
    };
    const model = serving.isolation orelse return error.MissingIsolation;
    // Several tenants' rows, and nothing to tell them apart by.
    if ((model == .shared) != (serving.rows != null)) return error.IsolationMismatch;
    try compare(record orelse return error.ProjectNotSetUp, .{ .project = serving.project, .model = model, .target = serving.target });
    if ((model == .schema) != (serving.schema.len != 0)) return error.IsolationMismatch;
}

fn run(connection: *Connection, sql: []const u8, params: []const pg_wire.QueryParam) !void {
    var result = try connection.query(sql, params);
    result.deinit();
}

fn text(value: []const u8) pg_wire.QueryParam {
    return .{ .text = value };
}

/// The database's record, or null if it was never set up.
pub fn read(arena: std.mem.Allocator, connection: *Connection) !?Record {
    var present = try connection.query("SELECT to_regclass('" ++ control_schema ++ ".project') IS NOT NULL", &.{});
    defer present.deinit();
    if (!std.mem.eql(u8, present.rows[0].columns[0].?, "t")) return null;
    var found = try connection.query("SELECT format, id, isolation, target FROM " ++ control_schema ++ ".project", &.{});
    defer found.deinit();
    if (found.rows.len == 0) return null;
    const columns = found.rows[0].columns;
    // A later release's record may mean something this one does not know.
    if (!std.mem.eql(u8, columns[0].?, "1")) return error.UnsupportedRecord;
    return .{
        .project = try arena.dupe(u8, columns[1].?),
        .model = std.meta.stringToEnum(Model, columns[2].?) orelse return error.UnsupportedRecord,
        .target = try arena.dupe(u8, columns[3].?),
    };
}

/// Setup and migrations take turns. Taken before the transaction starts: one
/// begun earlier can keep a stale "no such table" from the catalog cache.
fn exclude(connection: *Connection) !void {
    try run(connection, "SELECT pg_advisory_lock(7308900317716)", &.{});
}

fn release(connection: *Connection) void {
    run(connection, "SELECT pg_advisory_unlock(7308900317716)", &.{}) catch {};
}

const create_control =
    \\CREATE SCHEMA IF NOT EXISTS pggql_control;
    \\CREATE TABLE IF NOT EXISTS pggql_control.project (
    \\  one boolean PRIMARY KEY DEFAULT true CHECK (one), format integer NOT NULL DEFAULT 1,
    \\  id text NOT NULL, isolation text NOT NULL, target text NOT NULL);
    \\CREATE TABLE IF NOT EXISTS pggql_control.ledger (
    \\  scope text NOT NULL, name text NOT NULL, sha256 text NOT NULL, PRIMARY KEY (scope, name));
    \\CREATE TABLE IF NOT EXISTS pggql_control.receipt (
    \\  scope text NOT NULL, command text NOT NULL, key text NOT NULL, fingerprint text NOT NULL,
    \\  result text, expires_at timestamptz NOT NULL, PRIMARY KEY (scope, command, key));
    \\CREATE INDEX IF NOT EXISTS receipt_expiry ON pggql_control.receipt (expires_at);
    \\CREATE TABLE IF NOT EXISTS pggql_control.action_call (
    \\  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), action text NOT NULL, role text NOT NULL,
    \\  session jsonb NOT NULL, payload text, headers jsonb, status text NOT NULL DEFAULT 'pending',
    \\  claimed_until timestamptz, output json, errors json, created_at timestamptz NOT NULL DEFAULT now());
    \\CREATE INDEX IF NOT EXISTS action_call_open ON pggql_control.action_call (action, created_at)
    \\  WHERE status IN ('pending', 'sending');
    \\ALTER TABLE pggql_control.action_call
    \\  ADD COLUMN IF NOT EXISTS scope text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS tenant text;
    \\ALTER TABLE pggql_control.action_call ENABLE ROW LEVEL SECURITY;
    \\DROP POLICY IF EXISTS scoped ON pggql_control.action_call;
    \\CREATE POLICY scoped ON pggql_control.action_call USING (CASE WHEN scope = '' THEN true
    \\  ELSE pg_catalog.has_schema_privilege(pg_catalog.to_regnamespace(pg_catalog.quote_ident(scope))::oid, 'USAGE') END);
    \\CREATE TABLE IF NOT EXISTS pggql_control.event (
    \\  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), sequence bigint GENERATED ALWAYS AS IDENTITY,
    \\  scope text NOT NULL, trigger_name text NOT NULL, table_schema text NOT NULL, table_name text NOT NULL,
    \\  op text NOT NULL, old jsonb, new jsonb, session jsonb, created_at timestamptz NOT NULL DEFAULT now(),
    \\  status text NOT NULL DEFAULT 'pending', tries integer NOT NULL DEFAULT 0, lost integer NOT NULL DEFAULT 0,
    \\  due_at timestamptz NOT NULL DEFAULT now(), lease uuid, claimed_until timestamptz, tenant text);
    \\ALTER TABLE pggql_control.event
    \\  ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'pending', ADD COLUMN IF NOT EXISTS tries integer NOT NULL DEFAULT 0,
    \\  ADD COLUMN IF NOT EXISTS lost integer NOT NULL DEFAULT 0, ADD COLUMN IF NOT EXISTS due_at timestamptz NOT NULL DEFAULT now(),
    \\  ADD COLUMN IF NOT EXISTS lease uuid, ADD COLUMN IF NOT EXISTS claimed_until timestamptz,
    \\  ADD COLUMN IF NOT EXISTS tenant text;
    \\CREATE INDEX IF NOT EXISTS event_open ON pggql_control.event (trigger_name, due_at, sequence)
    \\  WHERE status IN ('pending', 'sending');
    \\CREATE INDEX IF NOT EXISTS event_failed ON pggql_control.event (trigger_name) WHERE status = 'error';
    \\CREATE TABLE IF NOT EXISTS pggql_control.event_invocation (
    \\  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    \\  event_id uuid NOT NULL REFERENCES pggql_control.event ON DELETE CASCADE,
    \\  at timestamptz NOT NULL DEFAULT now(), http_status integer, response text, url text);
    \\ALTER TABLE pggql_control.event_invocation ADD COLUMN IF NOT EXISTS url text;
    \\CREATE INDEX IF NOT EXISTS event_invocation_of ON pggql_control.event_invocation (event_id, id);
    \\CREATE UNLOGGED TABLE IF NOT EXISTS pggql_control.rate (
    \\  scope text NOT NULL, tenant text NOT NULL, role text NOT NULL, minute bigint NOT NULL, used integer NOT NULL,
    \\  PRIMARY KEY (scope, tenant, role));
    \\ALTER TABLE pggql_control.rate ENABLE ROW LEVEL SECURITY;
    \\DROP POLICY IF EXISTS scoped ON pggql_control.rate;
    \\CREATE POLICY scoped ON pggql_control.rate USING (CASE WHEN scope = '' THEN true
    \\  ELSE pg_catalog.has_schema_privilege(pg_catalog.to_regnamespace(pg_catalog.quote_ident(scope))::oid, 'USAGE') END);
    \\CREATE TABLE IF NOT EXISTS pggql_control.admin_audit (
    \\  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, at timestamptz NOT NULL DEFAULT now(),
    \\  scope text NOT NULL, tenant text NOT NULL, actor text NOT NULL, method text NOT NULL, path text NOT NULL, status integer);
    \\ALTER TABLE pggql_control.admin_audit ENABLE ROW LEVEL SECURITY;
    \\DROP POLICY IF EXISTS scoped ON pggql_control.admin_audit;
    \\CREATE POLICY scoped ON pggql_control.admin_audit USING (CASE WHEN scope = '' THEN true
    \\  ELSE pg_catalog.has_schema_privilege(pg_catalog.to_regnamespace(pg_catalog.quote_ident(scope))::oid, 'USAGE') END);
    \\CREATE TABLE IF NOT EXISTS pggql_control.published (
    \\  scope text PRIMARY KEY, sequence bigint NOT NULL, revision text NOT NULL, metadata text NOT NULL,
    \\  at timestamptz NOT NULL DEFAULT now());
    \\ALTER TABLE pggql_control.published ENABLE ROW LEVEL SECURITY;
    \\DROP POLICY IF EXISTS scoped ON pggql_control.published;
    \\CREATE POLICY scoped ON pggql_control.published USING (CASE WHEN scope = '' THEN true
    \\  ELSE pg_catalog.has_schema_privilege(pg_catalog.to_regnamespace(pg_catalog.quote_ident(scope))::oid, 'USAGE') END);
    \\CREATE TABLE IF NOT EXISTS pggql_control.placement (
    \\  scope text PRIMARY KEY, tenant text NOT NULL, epoch bigint NOT NULL, state text NOT NULL);
    \\CREATE OR REPLACE FUNCTION pggql_control.serves(text, text, bigint) RETURNS boolean
    \\  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS
    \\  $$ SELECT EXISTS (SELECT 1 FROM pggql_control.placement p
    \\    WHERE p.scope IN ($1, '') AND p.tenant = $2 AND p.epoch = $3 AND p.state = 'ready') $$;
    \\CREATE OR REPLACE FUNCTION pggql_control.stamp() RETURNS trigger
    \\  LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS
    \\  $$ BEGIN
    \\    NEW.tenant := COALESCE((SELECT NULLIF(p.tenant, '') FROM pggql_control.placement p WHERE p.scope IN (NEW.scope, '') LIMIT 1), NEW.tenant);
    \\    RETURN NEW;
    \\  END $$;
    \\CREATE OR REPLACE TRIGGER stamp BEFORE INSERT ON pggql_control.event
    \\  FOR EACH ROW EXECUTE FUNCTION pggql_control.stamp();
    \\ALTER TABLE pggql_control.event ENABLE ROW LEVEL SECURITY;
    \\DROP POLICY IF EXISTS scoped ON pggql_control.event;
    \\CREATE POLICY scoped ON pggql_control.event
    \\  USING (pg_catalog.has_schema_privilege(pg_catalog.to_regnamespace(pg_catalog.quote_ident(scope))::oid, 'USAGE'));
    \\ALTER TABLE pggql_control.event_invocation ENABLE ROW LEVEL SECURITY;
    \\DROP POLICY IF EXISTS scoped ON pggql_control.event_invocation;
    \\CREATE POLICY scoped ON pggql_control.event_invocation
    \\  USING (EXISTS (SELECT 1 FROM pggql_control.event e WHERE e.id = event_id));
    \\CREATE OR REPLACE FUNCTION pggql_control.refuse() RETURNS trigger LANGUAGE plpgsql AS
    \\  $$ BEGIN RAISE EXCEPTION 'the project lock is immutable'; END $$;
    \\CREATE OR REPLACE TRIGGER immutable BEFORE UPDATE OR DELETE OR TRUNCATE ON pggql_control.project
    \\  FOR EACH STATEMENT EXECUTE FUNCTION pggql_control.refuse();
    \\GRANT USAGE ON SCHEMA pggql_control TO PUBLIC;
    \\GRANT SELECT ON pggql_control.project, pggql_control.ledger TO PUBLIC;
;

/// Binds the database to `wanted`, once. True if this call did it. A database
/// already bound differently is left untouched.
pub fn lock(arena: std.mem.Allocator, connection: *Connection, wanted: Record) !bool {
    try exclude(connection);
    defer release(connection);
    try connection.begin();
    errdefer connection.rollback() catch {};
    if (try read(arena, connection)) |found| {
        try compare(found, wanted);
        // Tables a later release added.
        try connection.script(create_control);
        try connection.commit();
        return false;
    }
    try connection.script(create_control);
    try run(connection, "INSERT INTO " ++ control_schema ++ ".project (id, isolation, target) VALUES ($1, $2, $3)", &.{ text(wanted.project), text(@tagName(wanted.model)), text(wanted.target) });
    try connection.commit();
    return true;
}

/// Where setup says one tenant of a database is, and since when.
pub const Placement = struct {
    /// The tenant's schema; empty where the database is the tenant's own.
    scope: []const u8,
    /// Empty where tenants share the tables, and each row says whose it is.
    tenant: []const u8,
    epoch: u64,
    ready: bool,
};

/// Records every tenant of this database. A tenant no longer listed is removed,
/// and what it still had to send is never sent; an epoch never goes back.
pub fn place(arena: std.mem.Allocator, connection: *Connection, placements: []const Placement) !void {
    try exclude(connection);
    defer release(connection);
    try connection.begin();
    errdefer connection.rollback() catch {};
    // Once this commits, no write checked against an earlier placement can.
    try run(connection, "SELECT pg_advisory_xact_lock(" ++ placement_lock ++ ")", &.{});
    var listed: std.ArrayListUnmanaged([]const u8) = .empty;
    for (placements) |placement| {
        try listed.append(arena, placement.scope);
        var written = try connection.query("INSERT INTO pggql_control.placement AS p (scope, tenant, epoch, state) " ++
            "VALUES ($1, $2, $3::bigint, $4) ON CONFLICT (scope) DO UPDATE SET tenant = excluded.tenant, epoch = excluded.epoch, " ++
            "state = excluded.state WHERE p.tenant <> excluded.tenant OR p.epoch <= excluded.epoch RETURNING 1", &.{
            text(placement.scope),                                          text(placement.tenant),
            text(try std.fmt.allocPrint(arena, "{d}", .{placement.epoch})), text(if (placement.ready) "ready" else "disabled"),
        });
        defer written.deinit();
        if (written.rows.len == 0) return error.StalePlacement;
    }
    try run(connection, "UPDATE pggql_control.placement SET state = 'removed' WHERE state <> 'removed' AND scope NOT IN " ++
        "(SELECT pg_catalog.jsonb_array_elements_text($1::jsonb))", &.{
        text(try json.text(arena, listed.items)),
    });
    try run(connection, "WITH gone AS (UPDATE pggql_control.event e SET status = 'error', lease = NULL, claimed_until = NULL " ++
        "WHERE e.status IN ('pending', 'sending') AND e.tenant IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pggql_control.placement p " ++
        "WHERE p.scope IN (e.scope, '') AND p.tenant IN (e.tenant, '') AND p.state <> 'removed') RETURNING e.id) " ++
        "INSERT INTO pggql_control.event_invocation (event_id, response) SELECT id, 'the tenant was removed' FROM gone", &.{});
    try run(connection, "UPDATE pggql_control.action_call c SET status = 'error', payload = NULL, headers = NULL, claimed_until = NULL, " ++
        "errors = '{\"code\":\"unexpected\",\"error\":\"the tenant was removed\",\"path\":\"$\"}' " ++
        "WHERE c.status IN ('pending', 'sending') AND c.tenant IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pggql_control.placement p " ++
        "WHERE p.scope IN (c.scope, '') AND p.tenant IN (c.tenant, '') AND p.state <> 'removed')", &.{});
    try connection.commit();
}

/// Whether the connected role may keep the receipts that typed commands need.
pub fn receiptsReady(connection: *Connection) !bool {
    var found = try connection.query(
        \\SELECT CASE WHEN to_regclass('pggql_control.receipt') IS NULL THEN false ELSE
        \\  has_table_privilege('pggql_control.receipt', 'SELECT') AND has_table_privilege('pggql_control.receipt', 'INSERT')
        \\  AND has_table_privilege('pggql_control.receipt', 'UPDATE') AND has_table_privilege('pggql_control.receipt', 'DELETE') END
    , &.{});
    defer found.deinit();
    return std.mem.eql(u8, found.rows[0].columns[0].?, "t");
}

pub const Migration = struct {
    name: []const u8,
    sql: []const u8,
    /// Undoes `sql`, from the file beside it.
    down: ?[]const u8 = null,

    /// A step for what every tenant schema of a database shares: it runs once
    /// there, and each tenant still records it.
    pub fn once(self: Migration) bool {
        const first = self.sql[0 .. std.mem.indexOfScalar(u8, self.sql, '\n') orelse self.sql.len];
        return std.mem.eql(u8, std.mem.trimEnd(u8, first, " \r"), "-- pg-gql: once");
    }

    /// A file this one was squashed from, and its checksum then.
    pub const Replaced = struct { name: []const u8, sha256: []const u8 };

    const replaced_line = "-- pg-gql: replaces ";

    /// What a squashed migration stands for, from the lines it begins with.
    pub fn replaces(self: Migration, arena: std.mem.Allocator) ![]const Replaced {
        var out: std.ArrayListUnmanaged(Replaced) = .empty;
        var lines = std.mem.splitScalar(u8, self.sql, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, replaced_line)) break;
            const said = std.mem.trimEnd(u8, line[replaced_line.len..], " \r");
            const space = std.mem.lastIndexOfScalar(u8, said, ' ') orelse return error.InvalidSquash;
            try out.append(arena, .{ .name = said[0..space], .sha256 = said[space + 1 ..] });
        }
        return out.items;
    }

    pub fn header(arena: std.mem.Allocator, replaced: Migration) ![]const u8 {
        return std.fmt.allocPrint(arena, replaced_line ++ "{s} {s}\n", .{ replaced.name, &replaced.digest() });
    }

    fn digest(self: Migration) [64]u8 {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.sql, &hash, .{});
        return std.fmt.bytesToHex(hash, .lower);
    }
};

/// Which of `wanted`, in name order, `scope` still lacks. Refuses a ledger
/// these cannot account for, before anything changes.
pub fn pending(arena: std.mem.Allocator, connection: *Connection, scope: []const u8, wanted: []const Migration) ![]const Migration {
    var applied = try connection.query("SELECT name, sha256 FROM " ++ control_schema ++ ".ledger WHERE scope = $1 AND name LIKE '%.sql'", &.{text(scope)});
    defer applied.deinit();
    var recorded: std.StringHashMapUnmanaged([]const u8) = .empty;
    var last: []const u8 = "";
    for (applied.rows) |row| {
        const name = try arena.dupe(u8, row.columns[0].?);
        try recorded.put(arena, name, try arena.dupe(u8, row.columns[1].?));
        if (std.mem.lessThan(u8, last, name)) last = name;
    }
    var missing: std.ArrayListUnmanaged(Migration) = .empty;
    var known: usize = 0;
    for (wanted) |migration| {
        if (recorded.get(migration.name)) |sha256| if (std.mem.eql(u8, sha256, &migration.digest())) {
            known += 1;
            continue;
        };
        // A squash stands for the files it lists: all applied, or none.
        const replaced = try migration.replaces(arena);
        var held: usize = 0;
        for (replaced) |old| if (recorded.get(old.name)) |sha256| {
            if (!std.mem.eql(u8, sha256, old.sha256)) return error.ChecksumMismatch;
            held += 1;
        };
        if (held != 0) {
            if (held != replaced.len) return error.PartlySquashed;
            known += held;
            continue;
        }
        if (recorded.contains(migration.name)) return error.ChecksumMismatch;
        if (std.mem.lessThan(u8, migration.name, last)) return error.OutOfOrderMigration;
        try missing.append(arena, migration);
    }
    // The database has run something this release has never heard of.
    if (known != recorded.count()) return error.OlderRelease;
    return missing.items;
}

/// How long a migration waits for a lock before giving up, so that it cannot
/// queue every request behind itself. A script may set its own.
const lock_wait = "SET LOCAL lock_timeout = '5s'";

fn enter(arena: std.mem.Allocator, connection: *Connection, scope: []const u8) !void {
    try connection.script(lock_wait);
    if (scope.len != 0) try connection.script(try std.fmt.allocPrint(arena, "CREATE SCHEMA IF NOT EXISTS \"{s}\"; SET LOCAL search_path TO \"{s}\"", .{ scope, scope }));
}

/// Runs an operator's own script inside the open transaction.
fn execute(connection: *Connection, name: []const u8, sql: []const u8) !void {
    connection.script(sql) catch |err| {
        // The operator wrote this SQL and has to fix it.
        log.warn("{s}: {s}", .{ name, connection.lastMessage() });
        return err;
    };
    // A script that committed for itself may be half applied; say so.
    if (!connection.inTransaction()) return error.NontransactionalMigration;
}

/// The names of the migrations `scope` has recorded, in order.
pub fn history(arena: std.mem.Allocator, connection: *Connection, scope: []const u8) ![]const []const u8 {
    var found = try connection.query("SELECT name FROM " ++ control_schema ++ ".ledger WHERE scope = $1 AND name LIKE '%.sql' ORDER BY name COLLATE \"C\"", &.{text(scope)});
    defer found.deinit();
    const names = try arena.alloc([]const u8, found.rows.len);
    for (found.rows, names) |row, *name| name.* = try arena.dupe(u8, row.columns[0].?);
    return names;
}

/// Records migrations as applied without running them, for a database that
/// already holds what they create. Only a scope with no history can adopt one.
pub fn baseline(arena: std.mem.Allocator, connection: *Connection, scope: []const u8, adopted: []const Migration) !void {
    try exclude(connection);
    defer release(connection);
    try connection.begin();
    errdefer connection.rollback() catch {};
    if ((try history(arena, connection, scope)).len != 0) return error.AlreadyMigrated;
    for (adopted) |migration| {
        const sha256 = migration.digest();
        try run(connection, "INSERT INTO " ++ control_schema ++ ".ledger (scope, name, sha256) VALUES ($1, $2, $3)", &.{ text(scope), text(migration.name), text(&sha256) });
    }
    try connection.commit();
}

/// Undoes one applied migration and forgets it, in one transaction.
pub fn revert(arena: std.mem.Allocator, connection: *Connection, scope: []const u8, migration: Migration) !void {
    if (scope.len != 0 and !tenancy.isTenantSchema(scope)) return error.UnsafeTenantSchema;
    const down = migration.down orelse return error.IrreversibleMigration;
    try exclude(connection);
    defer release(connection);
    try connection.begin();
    errdefer connection.rollback() catch {};
    // A shared step is undone by whoever holds it last.
    const shared = migration.once() and try ledgered(connection, "scope <> $1 AND name = $2", &.{ text(scope), text(migration.name) }) != null;
    if (!shared) {
        try enter(arena, connection, if (migration.once()) "" else scope);
        try execute(connection, migration.name, down);
    }
    const forget = "DELETE FROM " ++ control_schema ++ ".ledger WHERE scope = $1 AND name = $2";
    try run(connection, forget, &.{ text(scope), text(migration.name) });
    for (try migration.replaces(arena)) |old| try run(connection, forget, &.{ text(scope), text(old.name) });
    try connection.commit();
}

/// The checksum of a ledger entry matching `filter`, if there is one.
fn ledgered(connection: *Connection, comptime filter: []const u8, params: []const pg_wire.QueryParam) !?[64]u8 {
    var found = try connection.query("SELECT sha256 FROM " ++ control_schema ++ ".ledger WHERE " ++ filter ++ " LIMIT 1", params);
    defer found.deinit();
    if (found.rows.len == 0) return null;
    const sha256 = found.rows[0].columns[0].?;
    if (sha256.len != 64) return error.ChecksumMismatch;
    return sha256[0..64].*;
}

/// Whether `scope` has run the step a release ends with.
pub fn caughtUp(connection: *Connection, scope: []const u8, name: []const u8) !bool {
    return try ledgered(connection, "scope = $1 AND name = $2", &.{ text(scope), text(name) }) != null;
}

/// Applies one migration to one scope, with its ledger entry, in one
/// transaction. False if another runner got there first. An empty `scope` is
/// the database; otherwise it is a tenant schema, created if absent.
pub fn apply(arena: std.mem.Allocator, connection: *Connection, scope: []const u8, migration: Migration) !bool {
    var unused: []const u8 = "";
    return applyExplained(arena, connection, scope, migration, &unused);
}

/// `apply`, keeping in `why` what PostgreSQL said against the script. It may
/// quote rows, so it is for whoever wrote the script and nobody else.
pub fn applyExplained(arena: std.mem.Allocator, connection: *Connection, scope: []const u8, migration: Migration, why: *[]const u8) !bool {
    if (scope.len != 0 and !tenancy.isTenantSchema(scope)) return error.UnsafeTenantSchema;
    try exclude(connection);
    defer release(connection);
    try connection.begin();
    errdefer connection.rollback() catch {};
    const sha256 = migration.digest();
    var done = try connection.query("SELECT sha256 FROM " ++ control_schema ++ ".ledger WHERE scope = $1 AND name = $2", &.{ text(scope), text(migration.name) });
    defer done.deinit();
    if (done.rows.len != 0) {
        if (!std.mem.eql(u8, done.rows[0].columns[0].?, &sha256)) return error.ChecksumMismatch;
        try connection.commit();
        return false;
    }
    // What another tenant already ran here must be the same step.
    const elsewhere = if (migration.once()) try ledgered(connection, "name = $1", &.{text(migration.name)}) else null;
    if (elsewhere) |found| {
        if (!std.mem.eql(u8, &found, &sha256)) return error.ChecksumMismatch;
    } else {
        try enter(arena, connection, if (migration.once()) "" else scope);
        execute(connection, migration.name, migration.sql) catch |err| {
            // Read before the rollback clears it.
            why.* = try arena.dupe(u8, connection.lastMessage());
            return err;
        };
    }
    try run(connection, "INSERT INTO " ++ control_schema ++ ".ledger (scope, name, sha256) VALUES ($1, $2, $3)", &.{ text(scope), text(migration.name), text(&sha256) });
    try connection.commit();
    return true;
}

test "a server serves only what the database is bound to" {
    const north: Record = .{ .project = "shop", .model = .schema, .target = "db" };
    var serving: tenancy.Tenancy = .{ .project = "shop", .tenant = "north", .target = "db", .epoch = 1, .directory = undefined, .schema = "north", .isolation = .schema };
    try admit(north, &serving);
    try std.testing.expectError(error.ProjectNotSetUp, admit(null, &serving));
    try std.testing.expectError(error.TenancyRequired, admit(north, null));
    try admit(.{ .project = "shop", .model = .database, .target = "db" }, null);
    try std.testing.expectError(error.ProjectNotSetUp, admit(null, null));
    serving.project = "other";
    try std.testing.expectError(error.ProjectMismatch, admit(north, &serving));
    serving.project = "shop";
    serving.target = "db-south";
    try std.testing.expectError(error.TargetMismatch, admit(north, &serving));
    serving.target = "db";
    serving.isolation = .database;
    try std.testing.expectError(error.IsolationMismatch, admit(north, &serving));
    serving.isolation = null;
    try std.testing.expectError(error.MissingIsolation, admit(north, &serving));
    serving.isolation = .shared;
    try std.testing.expectError(error.IsolationMismatch, admit(north, &serving));
    serving.rows = .{ .column = "tenant_id" };
    serving.schema = "";
    try std.testing.expectError(error.IsolationMismatch, admit(north, &serving));
    try admit(.{ .project = "shop", .model = .shared, .target = "db" }, &serving);
}
