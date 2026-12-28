const std = @import("std");
const log = std.log.scoped(.executor);
const schema = @import("schema");
const pg_wire = @import("pg_wire");

pub const Error = pg_wire.Error || schema.Error || std.mem.Allocator.Error || std.fmt.ParseIntError || error{UnexpectedResultShape};

/// `information_schema` does not list materialized views, so they are added.
const tables_query =
    \\SELECT table_name::text AS table_name, table_schema::text AS table_schema FROM information_schema.tables
    \\WHERE (table_schema = 'public' OR ($1::boolean AND table_schema <> 'information_schema' AND left(table_schema, 3) <> 'pg_')) AND table_type IN ('BASE TABLE', 'VIEW')
    \\UNION ALL
    \\SELECT matviewname::text, schemaname::text FROM pg_catalog.pg_matviews
    \\WHERE schemaname = 'public' OR ($1::boolean AND schemaname <> 'information_schema' AND left(schemaname, 3) <> 'pg_')
    \\ORDER BY table_schema, table_name
;

/// `has_default`/`is_generated` feed `schema.ColumnRow` -- see
/// docs/decisions/0010-mutation-procedure-naming.md's insertability policy.
/// A column "has a default" if Postgres supplies a value when none is given,
/// which includes identity columns (`is_identity`) as well as an explicit
/// `DEFAULT` expression (`column_default IS NOT NULL`).
/// An enum column reports as `enum:<type>`, a composite one as
/// `composite:<schema>.<type>` and a domain over one as `domain:...`. A column PostgreSQL cannot write
/// through (a computed view column, or any of a materialized view) counts as
/// generated, so nothing offers to write it.
const columns_query =
    \\SELECT r.relname::text AS table_name, a.attname::text AS column_name,
    \\  CASE WHEN e.typtype = 'e' THEN 'enum:' || e.typname
    \\       WHEN e.typtype = 'c' AND b.typcategory <> 'A' THEN
    \\         CASE WHEN t.typtype = 'c' THEN 'composite:' ELSE 'domain:' END
    \\         || (SELECT s.nspname FROM pg_catalog.pg_namespace s WHERE s.oid = e.typnamespace) || '.' || e.typname
    \\       WHEN e.typnamespace = 'pg_catalog'::pg_catalog.regnamespace THEN pg_catalog.format_type(e.oid, NULL)
    \\       ELSE e.typname::text END || CASE WHEN b.typcategory = 'A' THEN '[]' ELSE '' END,
    \\  coalesce(c.is_nullable::text, CASE WHEN a.attnotnull THEN 'NO' ELSE 'YES' END),
    \\  coalesce(c.column_default IS NOT NULL OR c.is_identity = 'YES', false) AS has_default,
    \\  coalesce(c.is_generated = 'ALWAYS', false)
    \\    OR NOT pg_catalog.pg_column_is_updatable(r.oid, a.attnum, true) AS is_generated,
    \\  pg_catalog.format_type(a.atttypid, a.atttypmod) AS type_display, n.nspname::text AS table_schema
    \\FROM pg_catalog.pg_class r
    \\JOIN pg_catalog.pg_namespace n ON n.oid = r.relnamespace
    \\JOIN pg_catalog.pg_attribute a ON a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped
    \\JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
    \\LEFT JOIN pg_catalog.pg_type d ON d.oid = t.typbasetype
    \\JOIN pg_catalog.pg_type b ON b.oid = coalesce(nullif(d.typbasetype, 0), nullif(t.typbasetype, 0), t.oid)
    \\JOIN pg_catalog.pg_type e ON e.oid = CASE WHEN b.typcategory = 'A' AND b.typelem <> 0 THEN b.typelem ELSE b.oid END
    \\LEFT JOIN information_schema.columns c
    \\  ON c.table_schema = n.nspname AND c.table_name = r.relname AND c.column_name = a.attname
    \\WHERE r.relkind IN ('r', 'p', 'v', 'm', 'f') AND (c.column_name IS NOT NULL OR r.relkind = 'm')
    \\  AND (n.nspname = 'public' OR ($1::boolean AND n.nspname <> 'information_schema' AND left(n.nspname, 3) <> 'pg_'))
    \\ORDER BY n.nspname, r.relname, a.attnum
;

/// Moved to `pg_catalog` (unlike the other introspection queries, still on
/// `information_schema`) specifically to fix a real bug the old
/// `information_schema`-based join had: joining `key_column_usage` ×
/// `constraint_column_usage` on `constraint_name` alone, with no ordinal
/// position, produced a cross-product of (wrong) column pairs for any
/// composite (multi-column) FK. `pg_constraint.conkey`/`confkey` are parallel
/// arrays of attribute numbers in constraint-column order; `unnest(...) WITH
/// ORDINALITY` zips them together with the position needed to reconstruct a
/// composite key's column order in `schema/introspect.zig`. See
/// docs/decisions/0012-permanent-relationship-naming.md.
/// Functions returning rows of a relation, one row per IN argument.
const functions_query =
    \\SELECT n.nspname::text, p.proname::text,
    \\  (SELECT count(*) FROM pg_catalog.pg_proc o WHERE o.pronamespace = p.pronamespace AND o.proname = p.proname),
    \\  p.proretset, coalesce(rn.nspname::text, ''), coalesce(rc.relname::text, ''), p.provolatile = 'v', p.pronargs, p.pronargdefaults,
    \\  coalesce(a.ord, 0), coalesce(p.proargnames[a.ord], ''),
    \\  coalesce(CASE WHEN b.typcategory = 'A' THEN b.typname::text
    \\       WHEN e.typtype = 'e' THEN 'enum:' || e.typname
    \\       WHEN e.typnamespace = 'pg_catalog'::pg_catalog.regnamespace THEN pg_catalog.format_type(e.oid, NULL)
    \\       ELSE e.typname::text END, ''),
    \\  CASE WHEN rc.oid IS NOT NULL THEN '' WHEN rb.typcategory = 'A' THEN rb.typname::text
    \\       WHEN rb.typtype = 'e' THEN 'enum:' || rb.typname
    \\       WHEN rb.typnamespace = 'pg_catalog'::pg_catalog.regnamespace THEN pg_catalog.format_type(rb.oid, NULL)
    \\       ELSE rb.typname::text END,
    \\  coalesce(tn.nspname::text, ''), coalesce(tc.relname::text, '')
    \\FROM pg_catalog.pg_proc p
    \\JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    \\JOIN pg_catalog.pg_type r ON r.oid = p.prorettype
    \\JOIN pg_catalog.pg_type rb ON rb.oid = coalesce(nullif(r.typbasetype, 0), r.oid)
    \\LEFT JOIN pg_catalog.pg_class rc ON rc.oid = r.typrelid AND rc.relkind IN ('r', 'p', 'v', 'm', 'f')
    \\LEFT JOIN pg_catalog.pg_namespace rn ON rn.oid = rc.relnamespace
    \\LEFT JOIN LATERAL unnest(p.proargtypes::pg_catalog.oid[]) WITH ORDINALITY AS a(type, ord) ON true
    \\LEFT JOIN pg_catalog.pg_type t ON t.oid = a.type
    \\LEFT JOIN pg_catalog.pg_class tc ON tc.oid = t.typrelid AND tc.relkind IN ('r', 'p', 'v', 'm', 'f')
    \\LEFT JOIN pg_catalog.pg_namespace tn ON tn.oid = tc.relnamespace
    \\LEFT JOIN pg_catalog.pg_class fc ON fc.reltype = p.proargtypes[0] AND fc.relkind IN ('r', 'p', 'v', 'm', 'f')
    \\LEFT JOIN pg_catalog.pg_type d ON d.oid = t.typbasetype
    \\LEFT JOIN pg_catalog.pg_type b ON b.oid = coalesce(nullif(d.typbasetype, 0), nullif(t.typbasetype, 0), t.oid)
    \\LEFT JOIN pg_catalog.pg_type e ON e.oid = CASE WHEN b.typcategory = 'A' AND b.typelem <> 0 THEN b.typelem ELSE b.oid END
    \\WHERE p.prokind = 'f' AND p.proargmodes IS NULL AND (rc.oid IS NOT NULL OR fc.oid IS NOT NULL)
    \\  AND (n.nspname = 'public' OR ($1::boolean AND n.nspname <> 'information_schema' AND left(n.nspname, 3) <> 'pg_'))
    \\ORDER BY n.nspname, p.proname, p.oid, a.ord
;

const foreign_keys_query =
    \\SELECT con.conname, child.relname, child_att.attname, parent.relname, parent_att.attname, cols.ord, ns.nspname, parent_ns.nspname
    \\FROM pg_constraint con
    \\JOIN pg_class child ON child.oid = con.conrelid
    \\JOIN pg_class parent ON parent.oid = con.confrelid
    \\JOIN pg_namespace ns ON ns.oid = child.relnamespace
    \\JOIN pg_namespace parent_ns ON parent_ns.oid = parent.relnamespace
    \\CROSS JOIN LATERAL unnest(con.conkey, con.confkey) WITH ORDINALITY AS cols(child_attnum, parent_attnum, ord)
    \\JOIN pg_attribute child_att ON child_att.attrelid = child.oid AND child_att.attnum = cols.child_attnum
    \\JOIN pg_attribute parent_att ON parent_att.attrelid = parent.oid AND parent_att.attnum = cols.parent_attnum
    \\WHERE con.contype = 'f' AND (ns.nspname = 'public' OR ($1::boolean AND ns.nspname <> 'information_schema' AND left(ns.nspname, 3) <> 'pg_')) AND (parent_ns.nspname = 'public' OR ($1::boolean AND parent_ns.nspname <> 'information_schema' AND left(parent_ns.nspname, 3) <> 'pg_'))
    \\ORDER BY ns.nspname, child.relname, con.conname, cols.ord
;

const primary_keys_query =
    \\SELECT tc.table_name, kcu.column_name, tc.table_schema
    \\FROM information_schema.table_constraints tc
    \\JOIN information_schema.key_column_usage kcu
    \\  ON tc.constraint_name = kcu.constraint_name AND tc.table_schema = kcu.table_schema
    \\ AND tc.table_name = kcu.table_name
    \\WHERE tc.constraint_type = 'PRIMARY KEY' AND (tc.table_schema = 'public' OR ($1::boolean AND tc.table_schema <> 'information_schema' AND left(tc.table_schema, 3) <> 'pg_'))
    \\ORDER BY tc.table_schema, tc.table_name, kcu.ordinal_position
;

const conflict_constraints_query =
    \\SELECT relation.relname, con.conname, ns.nspname
    \\FROM pg_catalog.pg_constraint con
    \\JOIN pg_catalog.pg_class relation ON relation.oid = con.conrelid
    \\JOIN pg_catalog.pg_namespace ns ON ns.oid = relation.relnamespace
    \\JOIN pg_catalog.pg_index idx ON idx.indexrelid = con.conindid
    \\WHERE (ns.nspname = 'public' OR ($1::boolean AND ns.nspname <> 'information_schema' AND left(ns.nspname, 3) <> 'pg_')) AND con.contype IN ('p', 'u')
    \\  AND NOT con.condeferrable AND idx.indisvalid
    \\ORDER BY relation.relname, con.conname
;

/// Runs milestone 1's introspection SQL (single `public` schema, tables/views
/// only, FK-derived relationships -- see docs/archive/roadmap.md) against a live
/// connection and builds a SchemaModel via schema.buildSchemaModel's pure
/// row-based builder. `allocator` is expected to be an arena the caller owns
/// for the SchemaModel's whole lifetime (same convention as `buildSchemaModel`
/// itself) -- each intermediate QueryResult is freed before this returns, so
/// every string is copied into `allocator` rather than borrowed.
pub fn introspectLive(allocator: std.mem.Allocator, connection: *pg_wire.Connection) Error!schema.SchemaModel {
    return introspectTrackedLive(allocator, connection, null);
}

pub fn introspectTrackedLive(
    allocator: std.mem.Allocator,
    connection: *pg_wire.Connection,
    tables_to_track: ?[]const []const u8,
) Error!schema.SchemaModel {
    const rows = try introspectRowsWithScope(allocator, connection, tables_to_track != null);
    return schema.buildTrackedSchemaModel(allocator, rows, .{ .tables = tables_to_track, .report_unsupported = reportUnsupported });
}

/// Fetches the catalog in one transaction so concurrent DDL cannot produce a
/// snapshot with columns and constraints from different schema versions.
pub fn introspectRows(allocator: std.mem.Allocator, connection: *pg_wire.Connection) Error!schema.IntrospectionRows {
    return introspectRowsWithScope(allocator, connection, false);
}

pub fn introspectRowsWithScope(allocator: std.mem.Allocator, connection: *pg_wire.Connection, include_other_schemas: bool) Error!schema.IntrospectionRows {
    return introspectCatalog(allocator, connection, include_other_schemas, &.{}, &.{}, .{});
}

/// `enum_tables` are the only tables whose rows are read.
pub fn introspectCatalog(allocator: std.mem.Allocator, connection: *pg_wire.Connection, include_other_schemas: bool, enum_tables: []const []const u8, probes: []const schema.NativeProbe, callables: schema.Callables) Error!schema.IntrospectionRows {
    var begin = try connection.query("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY", &.{});
    begin.deinit();
    errdefer {
        if (connection.query("ROLLBACK", &.{})) |result| {
            var rollback = result;
            rollback.deinit();
        } else |_| {}
    }
    var rows = try readRows(allocator, connection, include_other_schemas);
    rows.enum_values = try readEnumValues(allocator, connection, rows, enum_tables);
    const spatial = for (rows.columns) |column| {
        if (schema.isGeoScalar(column.pg_type)) break true;
    } else false;
    rows.callables = try readCallables(allocator, connection, if (spatial) try std.mem.concat(allocator, []const u8, &.{ callables.listed, callables.spatial }) else callables.listed);
    if (spatial) rows.unindexed = try readUnindexed(allocator, connection);
    var commit = try connection.query("COMMIT", &.{});
    commit.deinit();
    rows.native_columns = try readNativeColumns(allocator, connection, probes);
    return rows;
}

/// Functions and operators by name, wherever they are: the declaration that
/// names one says which extension or schema it means.
const callables_query =
    \\WITH wanted AS (SELECT pg_catalog.jsonb_array_elements_text($1::pg_catalog.jsonb) AS name),
    \\found AS (
    \\  SELECT 'pg_catalog.pg_operator'::pg_catalog.regclass AS catalog, o.oid, o.oprnamespace AS namespace, o.oprname::text AS name, true AS operator,
    \\    o.oprleft AS first, o.oprright AS second, 0 AS third, o.oprresult AS result, 2 AS arguments, 2 AS required, p.provolatile = 'v' AS is_volatile
    \\  FROM pg_catalog.pg_operator o JOIN pg_catalog.pg_proc p ON p.oid = o.oprcode
    \\  WHERE o.oprkind = 'b' AND o.oprname::text IN (SELECT name FROM wanted)
    \\  UNION ALL
    \\  SELECT 'pg_catalog.pg_proc'::pg_catalog.regclass, p.oid, p.pronamespace, p.proname::text, false,
    \\    p.proargtypes[0], coalesce(p.proargtypes[1], 0), coalesce(p.proargtypes[2], 0), p.prorettype, p.pronargs, p.pronargs - p.pronargdefaults, p.provolatile = 'v'
    \\  FROM pg_catalog.pg_proc p
    \\  WHERE p.prokind = 'f' AND NOT p.proretset AND p.provariadic = 0 AND p.pronargs > 0 AND p.proname::text IN (SELECT name FROM wanted)
    \\)
    \\SELECT coalesce(e.extname::text, ''), n.nspname::text, f.name, f.operator, ln.nspname::text, l.typname::text,
    \\  coalesce(rn.nspname::text, ''), coalesce(r.typname::text, ''), t.typname::text, f.arguments, f.required, f.is_volatile, coalesce(h.typname::text, '')
    \\FROM found f
    \\JOIN pg_catalog.pg_namespace n ON n.oid = f.namespace
    \\JOIN pg_catalog.pg_type l ON l.oid = f.first
    \\JOIN pg_catalog.pg_namespace ln ON ln.oid = l.typnamespace
    \\JOIN pg_catalog.pg_type t ON t.oid = f.result
    \\LEFT JOIN pg_catalog.pg_type r ON r.oid = f.second
    \\LEFT JOIN pg_catalog.pg_type h ON h.oid = f.third
    \\LEFT JOIN pg_catalog.pg_namespace rn ON rn.oid = r.typnamespace
    \\LEFT JOIN pg_catalog.pg_depend d ON d.classid = f.catalog AND d.objid = f.oid AND d.deptype = 'e'
    \\LEFT JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid
    \\ORDER BY n.nspname, f.name, l.typname, r.typname, f.arguments
;

fn readCallables(allocator: std.mem.Allocator, connection: *pg_wire.Connection, names: []const []const u8) Error![]const schema.extension.CallableRow {
    if (names.len == 0) return &.{};
    var result = try connection.query(callables_query, &.{.{ .text = try std.json.Stringify.valueAlloc(allocator, names, .{}) }});
    defer result.deinit();
    const rows = try allocator.alloc(schema.extension.CallableRow, result.rows.len);
    for (result.rows, rows) |row, *out| {
        const column = row.columns;
        out.* = .{
            .extension = try allocator.dupe(u8, column[0].?),
            .schema_name = try allocator.dupe(u8, column[1].?),
            .name = try allocator.dupe(u8, column[2].?),
            .operator = std.mem.eql(u8, column[3].?, "t"),
            .left_schema = try allocator.dupe(u8, column[4].?),
            .left = try allocator.dupe(u8, column[5].?),
            .right_schema = try allocator.dupe(u8, column[6].?),
            .right = try allocator.dupe(u8, column[7].?),
            .result = try allocator.dupe(u8, column[8].?),
            .arguments = try std.fmt.parseInt(u32, column[9].?, 10),
            .required = try std.fmt.parseInt(u32, column[10].?, 10),
            .is_volatile = std.mem.eql(u8, column[11].?, "t"),
            .third = try allocator.dupe(u8, column[12].?),
        };
    }
    return rows;
}

/// Spatial columns of tables large enough to matter, with no index that can
/// answer what is near.
const unindexed_query =
    \\SELECT n.nspname::text, c.relname::text, a.attname::text
    \\FROM pg_catalog.pg_attribute a
    \\JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
    \\JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    \\JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
    \\WHERE t.typname IN ('geometry', 'geography') AND a.attnum > 0 AND NOT a.attisdropped
    \\  AND c.relkind IN ('r', 'm', 'p') AND c.reltuples >= 1000
    \\  AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class x ON x.oid = i.indexrelid JOIN pg_catalog.pg_am m ON m.oid = x.relam
    \\    WHERE i.indrelid = c.oid AND i.indisvalid AND i.indkey[0] = a.attnum AND m.amname IN ('gist', 'spgist'))
    \\ORDER BY 1, 2, 3
;

fn readUnindexed(allocator: std.mem.Allocator, connection: *pg_wire.Connection) Error![]const schema.UnindexedRow {
    var result = try connection.query(unindexed_query, &.{});
    defer result.deinit();
    const rows = try allocator.alloc(schema.UnindexedRow, result.rows.len);
    for (result.rows, rows) |row, *out| out.* = .{
        .schema_name = try allocator.dupe(u8, row.columns[0].?),
        .table_name = try allocator.dupe(u8, row.columns[1].?),
        .column_name = try allocator.dupe(u8, row.columns[2].?),
    };
    return rows;
}

/// Outside the catalog's transaction, which one broken query would abort.
fn readNativeColumns(allocator: std.mem.Allocator, connection: *pg_wire.Connection, probes: []const schema.NativeProbe) Error![]const schema.NativeColumnRow {
    var rows: std.ArrayListUnmanaged(schema.NativeColumnRow) = .empty;
    for (probes) |probe| {
        var result = connection.query(probe.sql, &.{}) catch |err| {
            log.err("native query {s} is not valid: {t}", .{ probe.query, err });
            return err;
        };
        defer result.deinit();
        if (result.rows.len != 1 or result.rows[0].columns.len != probe.columns.len) return error.UnexpectedResultShape;
        for (probe.columns, result.rows[0].columns) |column, pg_type| try rows.append(allocator, .{
            .query = probe.query,
            .column = column,
            .pg_type = try allocator.dupe(u8, pg_type orelse ""),
        });
    }
    return rows.items;
}

fn readRows(allocator: std.mem.Allocator, connection: *pg_wire.Connection, include_other_schemas: bool) Error!schema.IntrospectionRows {
    const params = [_]pg_wire.QueryParam{.{ .text = if (include_other_schemas) "true" else "false" }};
    var tables_result = try connection.query(tables_query, &params);
    defer tables_result.deinit();
    const tables = try allocator.alloc(schema.TableRow, tables_result.rows.len);
    for (tables_result.rows, tables) |row, *out| {
        out.* = .{
            .schema_name = try allocator.dupe(u8, row.columns[1].?),
            .table_name = try allocator.dupe(u8, row.columns[0].?),
        };
    }

    var columns_result = try connection.query(columns_query, &params);
    defer columns_result.deinit();
    const columns = try allocator.alloc(schema.ColumnRow, columns_result.rows.len);
    for (columns_result.rows, columns) |row, *out| {
        out.* = .{
            .table_name = try allocator.dupe(u8, row.columns[0].?),
            .column_name = try allocator.dupe(u8, row.columns[1].?),
            .pg_type = try allocator.dupe(u8, row.columns[2].?),
            .nullable = std.mem.eql(u8, row.columns[3].?, "YES"),
            // Postgres's text format for boolean is "t"/"f".
            .has_default = std.mem.eql(u8, row.columns[4].?, "t"),
            .is_generated = std.mem.eql(u8, row.columns[5].?, "t"),
            .type_display = try allocator.dupe(u8, row.columns[6].?),
            .schema_name = try allocator.dupe(u8, row.columns[7].?),
        };
    }

    var fk_result = try connection.query(foreign_keys_query, &params);
    defer fk_result.deinit();
    const foreign_keys = try allocator.alloc(schema.ForeignKeyRow, fk_result.rows.len);
    for (fk_result.rows, foreign_keys) |row, *out| {
        out.* = .{
            .constraint_name = try allocator.dupe(u8, row.columns[0].?),
            .table_name = try allocator.dupe(u8, row.columns[1].?),
            .column_name = try allocator.dupe(u8, row.columns[2].?),
            .foreign_table_name = try allocator.dupe(u8, row.columns[3].?),
            .foreign_column_name = try allocator.dupe(u8, row.columns[4].?),
            .ordinal = try std.fmt.parseInt(u32, row.columns[5].?, 10),
            .schema_name = try allocator.dupe(u8, row.columns[6].?),
            .foreign_schema_name = try allocator.dupe(u8, row.columns[7].?),
        };
    }

    var pk_result = try connection.query(primary_keys_query, &params);
    defer pk_result.deinit();
    const primary_keys = try allocator.alloc(schema.PrimaryKeyRow, pk_result.rows.len);
    for (pk_result.rows, primary_keys) |row, *out| {
        out.* = .{
            .table_name = try allocator.dupe(u8, row.columns[0].?),
            .column_name = try allocator.dupe(u8, row.columns[1].?),
            .schema_name = try allocator.dupe(u8, row.columns[2].?),
        };
    }

    var constraint_result = try connection.query(conflict_constraints_query, &params);
    defer constraint_result.deinit();
    const conflict_constraints = try allocator.alloc(schema.ConflictConstraintRow, constraint_result.rows.len);
    for (constraint_result.rows, conflict_constraints) |row, *out| {
        out.* = .{
            .table_name = try allocator.dupe(u8, row.columns[0].?),
            .name = try allocator.dupe(u8, row.columns[1].?),
            .schema_name = try allocator.dupe(u8, row.columns[2].?),
        };
    }

    var functions_result = try connection.query(functions_query, &params);
    defer functions_result.deinit();
    const functions = try allocator.alloc(schema.FunctionRow, functions_result.rows.len);
    for (functions_result.rows, functions) |row, *out| {
        const column = row.columns;
        out.* = .{
            .schema_name = try allocator.dupe(u8, column[0].?),
            .function_name = try allocator.dupe(u8, column[1].?),
            .overloads = try std.fmt.parseInt(u32, column[2].?, 10),
            .returns_set = std.mem.eql(u8, column[3].?, "t"),
            .return_schema = try allocator.dupe(u8, column[4].?),
            .return_table = try allocator.dupe(u8, column[5].?),
            .is_volatile = std.mem.eql(u8, column[6].?, "t"),
            .arguments = try std.fmt.parseInt(u32, column[7].?, 10),
            .defaults = try std.fmt.parseInt(u32, column[8].?, 10),
            .position = try std.fmt.parseInt(u32, column[9].?, 10),
            .argument_name = try allocator.dupe(u8, column[10].?),
            .argument_type = try allocator.dupe(u8, column[11].?),
            .return_type = try allocator.dupe(u8, column[12].?),
            .argument_table_schema = try allocator.dupe(u8, column[13].?),
            .argument_table = try allocator.dupe(u8, column[14].?),
        };
    }

    return .{
        .tables = tables,
        .columns = columns,
        .foreign_keys = foreign_keys,
        .primary_keys = primary_keys,
        .conflict_constraints = conflict_constraints,
        .functions = functions,
    };
}

/// The keys of each enum table that has the shape of one; the schema compiler
/// refuses the others.
fn readEnumValues(allocator: std.mem.Allocator, connection: *pg_wire.Connection, rows: schema.IntrospectionRows, enum_tables: []const []const u8) Error![]const schema.EnumValueRow {
    var values: std.ArrayListUnmanaged(schema.EnumValueRow) = .empty;
    for (rows.tables) |table| {
        for (enum_tables) |name| {
            if (schema.matchesTracking(name, table)) break;
        } else continue;
        var key: ?[]const u8 = null;
        var width: usize = 0;
        for (rows.primary_keys) |primary| {
            if (!std.mem.eql(u8, primary.schema_name, table.schema_name) or !std.mem.eql(u8, primary.table_name, table.table_name)) continue;
            key = primary.column_name;
            width += 1;
        }
        if (width != 1) continue;
        // One row over the limit, so that too many are seen.
        const sql = try std.fmt.allocPrintSentinel(allocator, "SELECT {f}::text FROM {f}.{f} ORDER BY 1 LIMIT {d}", .{
            Quoted{ .name = key.? }, Quoted{ .name = table.schema_name }, Quoted{ .name = table.table_name }, schema.max_enum_values + 1,
        }, 0);
        var result = try connection.query(sql, &.{});
        defer result.deinit();
        for (result.rows) |row| try values.append(allocator, .{
            .schema_name = table.schema_name,
            .table_name = table.table_name,
            .value = try allocator.dupe(u8, row.columns[0].?),
        });
    }
    return values.toOwnedSlice(allocator);
}

const Quoted = struct {
    name: []const u8,

    pub fn format(self: Quoted, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeByte('"');
        for (self.name) |byte| {
            if (byte == '"') try writer.writeByte('"');
            try writer.writeByte(byte);
        }
        try writer.writeByte('"');
    }
};

pub fn reportUnsupported(table: schema.TableRow, column: schema.ColumnRow) void {
    log.warn("unsupported PostgreSQL type {s} at {s}.{s}.{s}", .{
        column.type_display orelse column.pg_type, table.schema_name, table.table_name, column.column_name,
    });
}
