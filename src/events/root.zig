//! Database events (ADR 0021): a trigger writes each change into
//! `pggql_control.event` in the transaction that made it, whoever made it. The
//! triggers are generated here, installed by a migration, and checked here
//! before the project that declares them is served.

const std = @import("std");
const log = std.log.scoped(.events);
const refusal = @import("refusal");
const schema = @import("schema");
const pg_wire = @import("pg_wire");
const request_template = @import("request_template");
pub const store = @import("store.zig");

const Allocator = std.mem.Allocator;
const Declaration = schema.metadata.EventTrigger;
const Place = refusal.Place;
const Reasons = refusal.Reasons;

pub const Error = Allocator.Error || error{InvalidEventTrigger};

/// What every managed trigger and its function are named for.
pub const prefix = "pggql_event_";

/// As v2. With the prefix and the operation it stays a PostgreSQL identifier.
const max_name = 42;

pub const Op = enum { insert, update, delete };

pub const Trigger = struct {
    /// The table's, as the model has it.
    schema: []const u8,
    table: []const u8,
    /// Of the trigger and of its function.
    name: []const u8,
    op: Op,
    /// The function's source, which is all that decides what is captured.
    body: []const u8,

    /// `pg_trigger.tgtype` of an AFTER row trigger for this operation alone.
    fn kind(self: Trigger) u8 {
        return switch (self.op) {
            .insert => 1 | 4,
            .delete => 1 | 8,
            .update => 1 | 16,
        };
    }
};

pub fn isName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    // Every use as SQL quotes it, so `-` is safe; v2 does not start a name with one.
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    if (name[0] == '-') return false;
    return true;
}

/// The body is quoted with `$pggql$`, which no name within may end.
fn holdable(name: []const u8) bool {
    return std.mem.indexOfScalar(u8, name, 0) == null and std.mem.indexOf(u8, name, "$pggql$") == null;
}

fn quoted(arena: Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8, mark: u8) Allocator.Error!void {
    try out.append(arena, mark);
    for (text) |c| {
        if (c == mark) try out.append(arena, mark);
        try out.append(arena, c);
    }
    try out.append(arena, mark);
}

/// One operation of a declaration, and where it is declared.
const Watched = struct {
    model: *const schema.SchemaModel,
    collection: schema.Collection,
    declared: Declaration,
    op: Op,
    at: *const Place,
    reasons: Reasons,
};

fn databaseColumn(watched: Watched, name: []const u8, at: *const Place) Error![]const u8 {
    const object = watched.model.object_types.get(watched.collection.object_type).?;
    if (!object.fields.contains(name))
        return watched.reasons.refuse(error.InvalidEventTrigger, at, "'{s}' has no column '{s}'", .{ watched.declared.table, name });
    const column = for (watched.collection.columns) |column| {
        if (std.mem.eql(u8, column.api, name)) break column.db;
    } else name;
    if (!holdable(column)) return watched.reasons.refuse(error.InvalidEventTrigger, at, "no trigger can name '{s}'", .{column});
    return column;
}

/// `old` or `new` as the event keeps it: the whole row, or the named columns.
fn payload(
    arena: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    watched: Watched,
    row: []const u8,
    columns: ?[]const []const u8,
) Error!void {
    const listed = columns orelse return out.print(arena, "pg_catalog.to_jsonb({s})", .{row});
    try out.appendSlice(arena, "'{}'::pg_catalog.jsonb");
    const at = watched.at.field("payload");
    for (listed, 0..) |name, index| {
        const column = try databaseColumn(watched, name, &at.item(index));
        try out.appendSlice(arena, " || pg_catalog.jsonb_build_object(");
        try quoted(arena, out, column, '\'');
        try out.print(arena, ", {s}.", .{row});
        try quoted(arena, out, column, '"');
        try out.append(arena, ')');
    }
}

fn source(arena: Allocator, watched: Watched, operation: Declaration.Operation) Error![]const u8 {
    const collection = watched.collection;
    const declared = watched.declared;
    const op = watched.op;
    const narrowed = watched.at.field("columns");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.print(arena, "\n-- pg-gql event {s}, {t}\nBEGIN\n  IF ", .{ declared.name, op });
    if (op != .update) {
        if (operation.columns != null)
            return watched.reasons.refuse(error.InvalidEventTrigger, &narrowed, "only an update is narrowed by the columns that change", .{});
        try out.appendSlice(arena, "true");
    } else if (operation.columns) |columns| {
        // As v2: a number rewritten with another scale is the same, and `json`,
        // which keeps its text, is not.
        if (columns.len == 0)
            return watched.reasons.refuse(error.InvalidEventTrigger, &narrowed, "expected at least one column, or no such key for any of them", .{});
        for (columns, 0..) |name, at| {
            const column = try databaseColumn(watched, name, &narrowed.item(at));
            var sides: [2][]const u8 = undefined;
            for (&sides, [_][]const u8{ "OLD", "NEW" }) |*side, row| {
                var reference: std.ArrayListUnmanaged(u8) = .empty;
                try reference.print(arena, "{s}.", .{row});
                try quoted(arena, &reference, column, '"');
                side.* = reference.items;
            }
            if (at != 0) try out.appendSlice(arena, "\n     OR ");
            try out.print(arena,
                \\(CASE WHEN pg_catalog.pg_typeof({[old]s}) IN ('pg_catalog.json'::pg_catalog.regtype, 'pg_catalog._json'::pg_catalog.regtype)
                \\       THEN {[old]s}::pg_catalog.text IS DISTINCT FROM {[new]s}::pg_catalog.text
                \\       ELSE pg_catalog.to_jsonb({[old]s}) IS DISTINCT FROM pg_catalog.to_jsonb({[new]s}) END)
            , .{ .old = sides[0], .new = sides[1] });
        }
        // The whole row by its text, which every type has, and columns added
        // after this was generated are in it.
    } else try out.appendSlice(arena, "OLD::pg_catalog.text IS DISTINCT FROM NEW::pg_catalog.text");
    try out.print(arena,
        \\ THEN
        \\    INSERT INTO pggql_control.event (scope, trigger_name, table_schema, table_name, op, old, new, session{s})
        \\    VALUES (TG_TABLE_SCHEMA, '{s}', TG_TABLE_SCHEMA,
    , .{ if (collection.tenant != null) ", tenant" else "", declared.name });
    try out.append(arena, ' ');
    try quoted(arena, &out, collection.db_table, '\'');
    try out.appendSlice(arena, ", TG_OP,\n      ");
    if (op == .insert) try out.appendSlice(arena, "NULL") else try payload(arena, &out, watched, "OLD", operation.payload);
    try out.appendSlice(arena, ",\n      ");
    if (op == .delete) try out.appendSlice(arena, "NULL") else try payload(arena, &out, watched, "NEW", operation.payload);
    // Set by pg-gql for its own writes. Anyone's other value is not a session.
    try out.appendSlice(arena,
        \\,
        \\      CASE WHEN pg_catalog.pg_input_is_valid(pg_catalog.current_setting('hasura.user', true), 'jsonb')
        \\        THEN pg_catalog.current_setting('hasura.user', true)::pg_catalog.jsonb END
    );
    // Where tenants share the table the row says whose the event is, whoever wrote it.
    if (collection.tenant) |name| {
        try out.print(arena, ",\n      {s}.", .{if (op == .delete) "OLD" else "NEW"});
        try quoted(arena, &out, try databaseColumn(watched, name, watched.at), '"');
        try out.appendSlice(arena, "::pg_catalog.text");
    }
    try out.appendSlice(arena,
        \\);
        \\  END IF;
        \\  RETURN NULL;
        \\END
        \\
    );
    return out.items;
}

/// Every trigger the declarations ask for.
pub fn plan(arena: Allocator, model: *const schema.SchemaModel, declarations: []const Declaration, reasons: Reasons) Error![]const Trigger {
    var out: std.ArrayListUnmanaged(Trigger) = .empty;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    const top: Place = .{};
    const listed = top.field("event_triggers");
    const wrong = error.InvalidEventTrigger;
    for (declarations, 0..) |declared, index| {
        const at = listed.item(index);
        if (!isName(declared.name))
            return reasons.refuse(wrong, &at.field("name"), "expected 1 to {d} letters, digits, '_' and '-', and no '-' at its start", .{max_name});
        if ((try names.getOrPut(arena, declared.name)).found_existing)
            return reasons.refuse(wrong, &at.field("name"), "'{s}' is declared twice", .{declared.name});
        const collection = model.collections.get(declared.table) orelse
            return reasons.refuse(wrong, &at.field("table"), "'{s}' is no tracked table", .{declared.table});
        if (collection.logical)
            return reasons.refuse(wrong, &at.field("table"), "'{s}' is what a query answers, and no table", .{declared.table});
        for ([_][]const u8{ collection.db_schema, collection.db_table }) |name| if (!holdable(name))
            return reasons.refuse(wrong, &at.field("table"), "no trigger can name '{s}'", .{name});
        try checkDelivery(arena, declared, &at, reasons);
        const before = out.items.len;
        for ([_]Op{ .insert, .update, .delete }, [_]?Declaration.Operation{ declared.insert, declared.update, declared.delete }) |op, given| {
            const operation = given orelse continue;
            const here = at.field(@tagName(op));
            try out.append(arena, .{
                .schema = collection.db_schema,
                .table = collection.db_table,
                .name = try std.fmt.allocPrint(arena, "{s}{s}_{t}", .{ prefix, declared.name, op }),
                .op = op,
                .body = try source(arena, .{ .model = model, .collection = collection, .declared = declared, .op = op, .at = &here, .reasons = reasons }, operation),
            });
        }
        // One only the operator invokes needs no database trigger.
        if (out.items.len == before and !declared.manual)
            return reasons.refuse(wrong, &at, "it records nothing: say 'insert', 'update' or 'delete', or that it is 'manual'", .{});
    }
    return out.items;
}

/// `public` is left to the search path, so that one script serves every tenant
/// schema of a schema-isolated project.
fn qualified(arena: Allocator, out: *std.ArrayListUnmanaged(u8), namespace: []const u8, name: []const u8) Allocator.Error!void {
    if (!std.mem.eql(u8, namespace, "public")) {
        try quoted(arena, out, namespace, '"');
        try out.append(arena, '.');
    }
    try quoted(arena, out, name, '"');
}

/// The script that leaves exactly `wanted` installed. `others` are the triggers
/// it replaces, whose schemas are cleared too.
pub fn script(arena: Allocator, wanted: []const Trigger, others: []const Trigger) Allocator.Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(arena,
        \\-- Generated by `pg-gql event-triggers`. Do not edit: the server compares what is installed.
        \\DO $pggql$
        \\DECLARE found record;
        \\BEGIN
        \\  IF pg_catalog.to_regclass('pggql_control.event') IS NULL THEN
        \\    RAISE EXCEPTION 'run `pg-gql setup` first';
        \\  END IF;
        \\  FOR found IN
        \\    SELECT t.tgname, c.oid::pg_catalog.regclass AS relation, t.tgfoid::pg_catalog.regprocedure AS function
        \\    FROM pg_catalog.pg_trigger t
        \\    JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        \\    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        \\    WHERE NOT t.tgisinternal AND t.tgparentid = 0 AND t.tgname LIKE 'pggql\_event\_%'
        \\      AND (n.nspname = pg_catalog.current_schema()
    );
    var cleared: std.StringArrayHashMapUnmanaged(void) = .empty;
    for ([_][]const Trigger{ wanted, others }) |list| for (list) |trigger| {
        if (!std.mem.eql(u8, trigger.schema, "public")) try cleared.put(arena, trigger.schema, {});
    };
    for (cleared.keys()) |namespace| {
        try out.appendSlice(arena, " OR n.nspname = ");
        try quoted(arena, &out, namespace, '\'');
    }
    try out.appendSlice(arena,
        \\)
        \\  LOOP
        \\    EXECUTE pg_catalog.format('DROP TRIGGER %I ON %s', found.tgname, found.relation);
        \\    EXECUTE pg_catalog.format('DROP FUNCTION %s', found.function);
        \\  END LOOP;
        \\END
        \\$pggql$;
        \\
    );
    for (wanted) |trigger| {
        try out.appendSlice(arena, "\nCREATE OR REPLACE FUNCTION ");
        try qualified(arena, &out, trigger.schema, trigger.name);
        // As its owner: a role that may write the table need not see the events.
        try out.print(arena, "() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER\n  SET search_path = pg_catalog, pg_temp SET extra_float_digits = 1 AS $pggql${s}$pggql$;\nREVOKE ALL ON FUNCTION ", .{trigger.body});
        try qualified(arena, &out, trigger.schema, trigger.name);
        try out.appendSlice(arena, "() FROM PUBLIC;\nCREATE TRIGGER ");
        try quoted(arena, &out, trigger.name, '"');
        try out.print(arena, " AFTER {s} ON ", .{switch (trigger.op) {
            .insert => "INSERT",
            .update => "UPDATE",
            .delete => "DELETE",
        }});
        try qualified(arena, &out, trigger.schema, trigger.table);
        try out.appendSlice(arena, "\n  FOR EACH ROW EXECUTE FUNCTION ");
        try qualified(arena, &out, trigger.schema, trigger.name);
        try out.appendSlice(arena, "();\n");
    }
    return out.items;
}

/// A declaration as delivery and the operator see it.
pub const Published = struct {
    declared: Declaration,
    /// The namespace and name of the table, as installed.
    table: []const u8,
    /// Quoted, for `to_regclass`, and unqualified where the search path decides.
    relation: []const u8,
    /// Empty where the search path decides.
    schema: []const u8,
};

/// What `plan` accepted, with what delivery needs to find its events.
pub fn published(arena: Allocator, model: *const schema.SchemaModel, declarations: []const Declaration) Allocator.Error![]const Published {
    const out = try arena.alloc(Published, declarations.len);
    for (declarations, out) |declared, *found| {
        const collection = model.collections.get(declared.table).?;
        var relation: std.ArrayListUnmanaged(u8) = .empty;
        try qualified(arena, &relation, collection.db_schema, collection.db_table);
        found.* = .{
            .declared = declared,
            .table = collection.db_table,
            .relation = relation.items,
            .schema = if (std.mem.eql(u8, collection.db_schema, "public")) "" else collection.db_schema,
        };
    }
    return out;
}

/// Refuses settings no delivery could follow.
fn checkDelivery(arena: Allocator, declared: Declaration, at: *const Place, reasons: Reasons) Error!void {
    const wrong = error.InvalidEventTrigger;
    if (declared.retention_hours == 0) return reasons.refuse(wrong, &at.field("retention_hours"), "expected at least 1", .{});
    inline for (.{ .{ "retries", 0, 100 }, .{ "retry_interval_seconds", 0, 86_400 }, .{ "timeout_seconds", 1, 3_600 } }) |bounded| {
        const given = @field(declared, bounded[0]);
        if (given < bounded[1] or given > bounded[2])
            return reasons.refuse(wrong, &at.field(bounded[0]), "expected {d} to {d}", .{ bounded[1], bounded[2] });
    }
    const url = declared.url orelse {
        if (declared.headers.len != 0) return reasons.refuse(wrong, &at.field("headers"), "it is of no use without 'url'", .{});
        if (declared.request_transform != null) return reasons.refuse(wrong, &at.field("request_transform"), "it is of no use without 'url'", .{});
        return;
    };
    try request_template.checkCall(.{ .url = url, .headers = declared.headers, .timeout_seconds = declared.timeout_seconds }, 3_600, wrong, at, reasons);
    if (declared.request_transform) |request| request_template.check(arena, request, url, &at.field("request_transform"), reasons) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else wrong;
}

pub const Refusal = error{ EventTriggerMissing, EventTriggerDisabled, EventTriggerStale };

/// Refuses a database whose triggers would lose or misreport events. `exact`
/// also refuses one that captures something other than what is declared, which
/// a server already serving tolerates while a release is being rolled out.
pub fn verify(arena: Allocator, connection: *pg_wire.Connection, wanted: []const Trigger, exact: bool) !void {
    var found = try connection.query(
        \\SELECT n.nspname, c.relname, t.tgname, t.tgenabled IN ('O', 'A'),
        \\  p.prosecdef AND t.tgqual IS NULL AND pg_catalog.cardinality(t.tgattr::int2[]) = 0, t.tgtype, p.prosrc
        \\FROM pg_catalog.pg_trigger t
        \\JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        \\JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        \\JOIN pg_catalog.pg_proc p ON p.oid = t.tgfoid
        \\WHERE NOT t.tgisinternal AND t.tgparentid = 0 AND t.tgname LIKE 'pggql\_event\_%'
    , &.{});
    defer found.deinit();
    const matched = try arena.alloc(bool, found.rows.len);
    @memset(matched, false);
    for (wanted) |trigger| {
        const at = for (found.rows, 0..) |row, at| {
            if (std.mem.eql(u8, row.columns[0].?, trigger.schema) and std.mem.eql(u8, row.columns[1].?, trigger.table) and
                std.mem.eql(u8, row.columns[2].?, trigger.name)) break at;
        } else return refuse(error.EventTriggerMissing, trigger.schema, trigger.table, trigger.name);
        matched[at] = true;
        const row = found.rows[at].columns;
        if (!std.mem.eql(u8, row[3].?, "t")) return refuse(error.EventTriggerDisabled, trigger.schema, trigger.table, trigger.name);
        if (exact and (!std.mem.eql(u8, row[4].?, "t") or try std.fmt.parseInt(u8, row[5].?, 10) != trigger.kind() or
            !std.mem.eql(u8, row[6].?, trigger.body))) return refuse(error.EventTriggerStale, trigger.schema, trigger.table, trigger.name);
    }
    if (!exact) return;
    // One left over in a served schema still captures what nothing delivers.
    for (found.rows, matched) |row, used| {
        if (used) continue;
        for (wanted) |trigger| if (std.mem.eql(u8, row.columns[0].?, trigger.schema))
            return refuse(error.EventTriggerStale, row.columns[0].?, row.columns[1].?, row.columns[2].?);
    }
}

fn refuse(err: Refusal, namespace: []const u8, table: []const u8, name: []const u8) Refusal {
    log.err("{t}: {s} on {s}.{s}; install what `pg-gql event-triggers` writes", .{ err, name, namespace, table });
    return err;
}

test {
    _ = store;
}
