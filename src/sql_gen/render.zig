const std = @import("std");
const ast = @import("ast.zig");
const ndc_ir = @import("ndc_ir");

pub const RenderedSql = struct {
    sql: []const u8,
    params: []const ast.Value,
    /// Where the statement's final SELECT starts.
    result_offset: usize = 0,
    /// It joins a rule with something asked, so the order they are tried in
    /// matters if it fails.
    ruled: bool = false,
};

/// PostgreSQL tries conditions in the order it finds cheapest. One that fails on a
/// value may so be tried on a row the rule hides, and failing would tell of it.
pub const Order = enum {
    any,
    /// Reads fewer indexes, so it is for a statement that has failed.
    rule_first,
};

/// Explicit (rather than inferred) because renderSelect/renderSelectItem/
/// appendRowSet call each other in a cycle (a relationship field's subquery
/// is itself a full Select) — Zig requires an explicit error set to break the
/// inferred-error-set dependency loop across mutually recursive functions.
pub const Error = std.mem.Allocator.Error;

const Buffers = struct {
    sql: std.ArrayListUnmanaged(u8) = .empty,
    params: std.ArrayListUnmanaged(ast.Value) = .empty,
    masks: []const ast.Mask = &.{},
    order: Order = .any,
    ruled: bool = false,
};

/// Writes `"name"` with embedded double-quotes doubled, the standard SQL
/// identifier-escaping rule. Table/column names come from schema introspection
/// or from the query IR (never raw, unescaped user text), but escaping costs
/// nothing and removes an entire class of "what if a name is weird" bugs.
fn writeIdent(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, name: []const u8) Error!void {
    try buf.append(allocator, '"');
    for (name) |c| {
        if (c == '"') try buf.append(allocator, '"');
        try buf.append(allocator, c);
    }
    try buf.append(allocator, '"');
}

fn writeLiteral(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, text: []const u8) Error!void {
    try buf.append(allocator, '\'');
    for (text) |byte| {
        if (byte == '\'') try buf.append(allocator, '\'');
        try buf.append(allocator, byte);
    }
    try buf.appendSlice(allocator, "'::pg_catalog.text");
}

/// `g1.` and base64url of `[type, tenant, key...]`; null with any part of the
/// key, as where a composed role hides a cell.
fn writeIdentity(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, row: []const u8, identity: *const @import("schema").Identity) Error!void {
    try buf.appendSlice(allocator, "CASE WHEN ");
    for (identity.key, 0..) |name, index| {
        if (index > 0) try buf.appendSlice(allocator, " OR ");
        try writeIdent(buf, allocator, row);
        try buf.append(allocator, '.');
        try writeIdent(buf, allocator, name);
        try buf.appendSlice(allocator, " IS NULL");
    }
    try buf.appendSlice(allocator, " THEN NULL ELSE 'g1.' || pg_catalog.translate(pg_catalog.encode(pg_catalog.convert_to(pg_catalog.jsonb_build_array(");
    try writeLiteral(buf, allocator, identity.type);
    try buf.appendSlice(allocator, ", ");
    try writeLiteral(buf, allocator, identity.tenant);
    for (identity.key) |name| {
        try buf.appendSlice(allocator, ", ");
        try writeIdent(buf, allocator, row);
        try buf.append(allocator, '.');
        try writeIdent(buf, allocator, name);
    }
    try buf.appendSlice(allocator, ")::pg_catalog.text, 'UTF8'), 'base64'), E'+/=\\n', '-_') END");
}

fn writeColumnRef(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, col: ast.ColumnRef) Error!void {
    if (col.identity) |identity| {
        try writeIdentity(buf, allocator, col.table_alias, identity);
    } else if (col.call) |function| {
        try writeFunctionName(buf, allocator, function.schema, function.name);
        try buf.append(allocator, '(');
        try writeIdent(buf, allocator, col.table_alias);
        try buf.appendSlice(allocator, ".*)");
    } else {
        try writeIdent(buf, allocator, col.table_alias);
        try buf.append(allocator, '.');
        try writeIdent(buf, allocator, col.column);
    }
    if (col.read_as.len != 0) try buf.print(allocator, "::{s}", .{if (std.mem.eql(u8, col.read_as, "String")) "pg_catalog.text" else col.read_as});
}

fn pushParam(bufs: *Buffers, allocator: std.mem.Allocator, value: ast.Value) Error!usize {
    try bufs.params.append(allocator, value);
    return bufs.params.items.len;
}

fn writePlaceholder(bufs: *Buffers, allocator: std.mem.Allocator, value: ast.Value) Error!void {
    if (value == .geo) {
        const n = try pushParam(bufs, allocator, value.geo.inner.*);
        try bufs.sql.print(allocator, "ST_GeomFromGeoJSON(${d}::pg_catalog.text){s}", .{ n, if (value.geo.geography) "::geography" else "" });
        return;
    }
    const n = try pushParam(bufs, allocator, value);
    try bufs.sql.print(allocator, "${d}", .{n});
}

/// How an operator is written between a column and its operand, or as a function
/// of the two. `cast` is for an operand whose type the column does not tell.
const Form = struct { text: []const u8, call: bool = false, cast: []const u8 = "" };

fn formOf(operator: ndc_ir.BinaryOperator) Form {
    return switch (operator) {
        .eq => .{ .text = "=" },
        .neq => .{ .text = "<>" },
        .gt => .{ .text = ">" },
        .gte => .{ .text = ">=" },
        .lt => .{ .text = "<" },
        .lte => .{ .text = "<=" },
        .in => .{ .text = "= ANY" },
        .nin => .{ .text = "<> ALL" },
        .like => .{ .text = "LIKE" },
        .nlike => .{ .text = "NOT LIKE" },
        .ilike => .{ .text = "ILIKE" },
        .nilike => .{ .text = "NOT ILIKE" },
        .regex => .{ .text = "~" },
        .nregex => .{ .text = "!~" },
        .iregex => .{ .text = "~*" },
        .niregex => .{ .text = "!~*" },
        .similar => .{ .text = "SIMILAR TO" },
        .nsimilar => .{ .text = "NOT SIMILAR TO" },
        .contains => .{ .text = "@>" },
        .contained_in => .{ .text = "<@" },
        .has_key => .{ .text = "?" },
        .has_keys_any => .{ .text = "?|" },
        .has_keys_all => .{ .text = "?&" },
        .jsonb_path_exists => .{ .text = "pg_catalog.jsonb_path_exists", .call = true, .cast = "::pg_catalog.jsonpath" },
        .jsonb_path_match => .{ .text = "pg_catalog.jsonb_path_match", .call = true, .cast = "::pg_catalog.jsonpath" },
        .ancestor => .{ .text = "@>" },
        .ancestor_any => .{ .text = "@>", .cast = "::ltree[]" },
        .descendant => .{ .text = "<@" },
        .descendant_any => .{ .text = "<@", .cast = "::ltree[]" },
        .matches => .{ .text = "~", .cast = "::lquery" },
        .matches_any => .{ .text = "?", .cast = "::lquery[]" },
        .matches_fulltext => .{ .text = "@", .cast = "::ltxtquery" },
        .st_contains => .{ .text = "ST_Contains", .call = true },
        .st_crosses => .{ .text = "ST_Crosses", .call = true },
        .st_equals => .{ .text = "ST_Equals", .call = true },
        .st_intersects => .{ .text = "ST_Intersects", .call = true },
        .st_overlaps => .{ .text = "ST_Overlaps", .call = true },
        .st_touches => .{ .text = "ST_Touches", .call = true },
        .st_within => .{ .text = "ST_Within", .call = true },
        .st_d_within => .{ .text = "ST_DWithin", .call = true },
        .st_3d_d_within => .{ .text = "ST_3DDWithin", .call = true },
        .st_3d_intersects => .{ .text = "ST_3DIntersects", .call = true },
    };
}

fn renderBinary(bufs: *Buffers, allocator: std.mem.Allocator, b: ast.BinaryExpr) Error!void {
    const form = formOf(b.op);
    const list = b.op == .in or b.op == .nin;
    if (form.call) {
        try bufs.sql.appendSlice(allocator, form.text);
        try bufs.sql.append(allocator, '(');
    }
    try writeColumnRef(&bufs.sql, allocator, b.column);
    if (form.call)
        try bufs.sql.appendSlice(allocator, ", ")
    else
        try bufs.sql.print(allocator, " {s} ", .{form.text});
    if (list) try bufs.sql.append(allocator, '(');
    switch (b.rhs) {
        .value => |value| {
            try writePlaceholder(bufs, allocator, value);
            if (b.column.cast.len != 0) try bufs.sql.print(allocator, "::{s}{s}", .{ b.column.cast, if (list) "[]" else "" });
        },
        .arguments => |values| for (values, 0..) |value, index| {
            if (index > 0) try bufs.sql.appendSlice(allocator, ", ");
            try writePlaceholder(bufs, allocator, value);
            // From, distance and `use_spheroid`: a parameter has no type of its own.
            try bufs.sql.appendSlice(allocator, ([_][]const u8{ "", "::float8", "::boolean" })[index]);
        },
        .column => |column| try writeColumnRef(&bufs.sql, allocator, column),
    }
    try bufs.sql.appendSlice(allocator, form.cast);
    if (list or form.call) try bufs.sql.append(allocator, ')');
}

/// The condition is written on the bare column where an index can answer it.
fn writeCompared(bufs: *Buffers, allocator: std.mem.Allocator, compared: ast.Compared) Error!void {
    const measured = compared.measured;
    const value = compared.value orelse {
        try writeMeasured(bufs, allocator, measured);
        return bufs.sql.appendSlice(allocator, " IS NULL");
    };
    if (measured.call.within) |within| if (compared.op == .lte or compared.op == .lt) {
        try bufs.sql.append(allocator, '(');
        try writeFunctionName(&bufs.sql, allocator, within.schema_name, within.function);
        try bufs.sql.append(allocator, '(');
        try writeColumnRef(&bufs.sql, allocator, measured.column);
        try bufs.sql.appendSlice(allocator, ", ");
        try writeGiven(bufs, allocator, measured);
        try bufs.sql.appendSlice(allocator, ", ");
        // PostGIS fails on a negative distance, which nothing is within.
        try bufs.sql.appendSlice(allocator, "GREATEST(");
        try writePlaceholder(bufs, allocator, value);
        try bufs.sql.appendSlice(allocator, "::pg_catalog.float8, 0)");
        if (within.last) |last| try bufs.sql.appendSlice(allocator, if (last) ", TRUE" else ", FALSE");
        try bufs.sql.append(allocator, ')');
        if (compared.op == .lte) {
            try bufs.sql.appendSlice(allocator, " AND (");
            try writePlaceholder(bufs, allocator, value);
            try bufs.sql.appendSlice(allocator, "::pg_catalog.float8 >= 0 OR (");
            // Of no place it stays unknown.
            try writeColumnRef(&bufs.sql, allocator, measured.column);
            return bufs.sql.appendSlice(allocator, " IS NULL AND NULL)))");
        }
        try bufs.sql.appendSlice(allocator, " AND ");
    };
    try writeMeasured(bufs, allocator, measured);
    try bufs.sql.print(allocator, " {s} ", .{formOf(compared.op).text});
    try writePlaceholder(bufs, allocator, value);
    // A `real` equals itself only as one.
    try bufs.sql.print(allocator, "::pg_catalog.{s}", .{if (std.mem.eql(u8, measured.call.result, "float4")) "float4" else "float8"});
    if (measured.call.within != null and compared.op == .lt) try bufs.sql.append(allocator, ')');
}

/// The value a measure is taken against, as the type it is taken in.
fn writeGiven(bufs: *Buffers, allocator: std.mem.Allocator, measured: ast.Measured) Error!void {
    try writePlaceholder(bufs, allocator, measured.value);
    if (measured.value == .geo) return;
    try bufs.sql.appendSlice(allocator, "::");
    try writeFunctionName(&bufs.sql, allocator, measured.call.type_schema, measured.call.type_name);
}

fn writeMeasured(bufs: *Buffers, allocator: std.mem.Allocator, measured: ast.Measured) Error!void {
    const call = measured.call;
    if (call.scalar.len == 0) {
        try writeFunctionName(&bufs.sql, allocator, call.schema_name, call.function);
        try bufs.sql.append(allocator, '(');
        try writeColumnRef(&bufs.sql, allocator, measured.column);
        return bufs.sql.append(allocator, ')');
    }
    if (call.operator) {
        try bufs.sql.append(allocator, '(');
        try writeColumnRef(&bufs.sql, allocator, measured.column);
        try bufs.sql.appendSlice(allocator, " OPERATOR(");
        try writeIdent(&bufs.sql, allocator, call.schema_name);
        try bufs.sql.print(allocator, ".{s}) ", .{call.function});
    } else {
        try writeFunctionName(&bufs.sql, allocator, call.schema_name, call.function);
        try bufs.sql.append(allocator, '(');
        try writeColumnRef(&bufs.sql, allocator, measured.column);
        try bufs.sql.appendSlice(allocator, ", ");
    }
    if (call.through) |through| {
        try writeFunctionName(&bufs.sql, allocator, through.schema_name, through.function);
        try bufs.sql.append(allocator, '(');
    }
    try writeGiven(bufs, allocator, measured);
    if (call.through != null) try bufs.sql.append(allocator, ')');
    try bufs.sql.append(allocator, ')');
}

fn renderExpr(bufs: *Buffers, allocator: std.mem.Allocator, expr: ast.SqlExpr) Error!void {
    switch (expr) {
        .and_ => |list| try renderBoolList(bufs, allocator, list, " AND "),
        .or_ => |list| try renderBoolList(bufs, allocator, list, " OR "),
        .not_ => |child| {
            try bufs.sql.appendSlice(allocator, "NOT (");
            try renderExpr(bufs, allocator, child.*);
            try bufs.sql.appendSlice(allocator, ")");
        },
        .ruled => |both| {
            bufs.ruled = true;
            if (bufs.order == .any) return renderBoolList(bufs, allocator, &.{ both.rule.*, both.asked.* }, " AND ");
            try bufs.sql.appendSlice(allocator, "CASE WHEN ");
            try renderExpr(bufs, allocator, both.rule.*);
            try bufs.sql.appendSlice(allocator, " THEN ");
            try renderExpr(bufs, allocator, both.asked.*);
            try bufs.sql.appendSlice(allocator, " ELSE FALSE END");
        },
        .binary => |b| try renderBinary(bufs, allocator, b),
        .is_null => |col| {
            try writeColumnRef(&bufs.sql, allocator, col);
            try bufs.sql.appendSlice(allocator, " IS NULL");
        },
        .holds => |measured| try writeMeasured(bufs, allocator, measured),
        .compared => |compared| try writeCompared(bufs, allocator, compared),
        .exists => |sub_select| {
            try bufs.sql.appendSlice(allocator, "EXISTS (");
            try renderExists(bufs, allocator, sub_select);
            try bufs.sql.appendSlice(allocator, ")");
        },
        .aggregate_exists => |aggregate| {
            try bufs.sql.appendSlice(allocator, "EXISTS (SELECT 1 FROM (SELECT ");
            try bufs.sql.appendSlice(allocator, aggregate.function);
            try bufs.sql.append(allocator, '(');
            if (aggregate.distinct) try bufs.sql.appendSlice(allocator, "DISTINCT ");
            if (aggregate.arguments.len == 0) {
                try bufs.sql.append(allocator, '*');
            } else {
                if (aggregate.arguments.len > 1) try bufs.sql.append(allocator, '(');
                for (aggregate.arguments, 0..) |column, i| {
                    if (i > 0) try bufs.sql.appendSlice(allocator, ", ");
                    try writeColumnRef(&bufs.sql, allocator, column);
                }
                if (aggregate.arguments.len > 1) try bufs.sql.append(allocator, ')');
            }
            try bufs.sql.appendSlice(allocator, ") AS ");
            try writeIdent(&bufs.sql, allocator, ndc_ir.aggregate_value);
            try bufs.sql.appendSlice(allocator, " FROM ");
            try writeSource(bufs, allocator, aggregate.select.from);
            try bufs.sql.appendSlice(allocator, " AS ");
            try writeIdent(&bufs.sql, allocator, aggregate.select.from.alias);
            if (aggregate.select.where) |where| {
                try bufs.sql.appendSlice(allocator, " WHERE ");
                try renderExpr(bufs, allocator, where);
            }
            try bufs.sql.appendSlice(allocator, ") AS ");
            try writeIdent(&bufs.sql, allocator, ast.aggregate_alias);
            try bufs.sql.appendSlice(allocator, " WHERE ");
            try renderExpr(bufs, allocator, aggregate.condition);
            try bufs.sql.append(allocator, ')');
        },
    }
}

fn renderBoolList(bufs: *Buffers, allocator: std.mem.Allocator, list: []const ast.SqlExpr, joiner: []const u8) Error!void {
    if (list.len == 0) {
        try bufs.sql.appendSlice(allocator, if (std.mem.eql(u8, joiner, " AND ")) "TRUE" else "FALSE");
        return;
    }
    try bufs.sql.appendSlice(allocator, "(");
    for (list, 0..) |child, i| {
        if (i > 0) try bufs.sql.appendSlice(allocator, joiner);
        try renderExpr(bufs, allocator, child);
    }
    try bufs.sql.appendSlice(allocator, ")");
}

fn writeColumnValue(bufs: *Buffers, allocator: std.mem.Allocator, item: ast.ColumnItem) Error!void {
    if (item.measured) |measured| return writeMeasured(bufs, allocator, measured);
    if (item.path.len == 0) return writeColumnRef(&bufs.sql, allocator, item.column);
    try bufs.sql.append(allocator, '(');
    try writeColumnRef(&bufs.sql, allocator, item.column);
    try bufs.sql.appendSlice(allocator, " #> ARRAY[");
    for (item.path, 0..) |part, index| {
        if (index > 0) try bufs.sql.appendSlice(allocator, ", ");
        try writePlaceholder(bufs, allocator, .{ .text = part });
    }
    try bufs.sql.appendSlice(allocator, "]::text[])");
}

/// As v2 reads it unless asked for less: 15 decimal digits, and the CRS.
fn writeShape(bufs: *Buffers, allocator: std.mem.Allocator, item: ast.ColumnItem) Error!void {
    try bufs.sql.appendSlice(allocator, "ST_AsGeoJSON(");
    if (item.shape.centre) try bufs.sql.appendSlice(allocator, "ST_Centroid(");
    if (item.shape.simplify != null) try bufs.sql.appendSlice(allocator, "ST_SimplifyPreserveTopology(");
    try writeColumnValue(bufs, allocator, item);
    if (item.shape.simplify) |tolerance| {
        try bufs.sql.appendSlice(allocator, "::geometry, ");
        try writePlaceholder(bufs, allocator, .{ .text = try std.fmt.allocPrint(allocator, "{d}", .{tolerance}) });
        try bufs.sql.appendSlice(allocator, "::float8)");
    }
    if (item.shape.centre) try bufs.sql.append(allocator, ')');
    try bufs.sql.print(allocator, ", {d}, 4)::json", .{item.shape.digits});
}

fn renderSelectItem(bufs: *Buffers, allocator: std.mem.Allocator, item: ast.SelectItem) Error!void {
    switch (item) {
        .column => |c| {
            if (c.geojson) try writeShape(bufs, allocator, c) else try writeColumnValue(bufs, allocator, c);
            if (c.stringify) try bufs.sql.appendSlice(allocator, if (c.array) "::text[]" else "::text");
            try bufs.sql.appendSlice(allocator, " AS ");
            try writeIdent(&bufs.sql, allocator, c.alias);
        },
        .call => |c| {
            try writeFunctionName(&bufs.sql, allocator, c.schema, c.name);
            try writeCallArguments(bufs, allocator, c.row, c.arguments);
            if (c.stringify) try bufs.sql.appendSlice(allocator, "::text");
            try bufs.sql.appendSlice(allocator, " AS ");
            try writeIdent(&bufs.sql, allocator, c.alias);
        },
        .relationship => |r| {
            try bufs.sql.appendSlice(allocator, "(");
            if (r.bare) {
                try bufs.sql.appendSlice(allocator, "SELECT ");
                if (r.single_row)
                    try writeRow(bufs, allocator, "t", r.subquery.row_fields, true)
                else
                    try writeRows(bufs, allocator, "t", r.subquery.row_fields);
                try appendScan(bufs, allocator, r.subquery.select, r.single_row);
            } else try appendRowSet(bufs, allocator, r.subquery, r.single_row);
            try bufs.sql.appendSlice(allocator, ") AS ");
            try writeIdent(&bufs.sql, allocator, r.alias);
        },
    }
}

fn renderOrderValue(bufs: *Buffers, allocator: std.mem.Allocator, value: ast.OrderValue) Error!void {
    switch (value) {
        .column => |column| try writeColumnRef(&bufs.sql, allocator, column),
        .measured => |measured| try writeMeasured(bufs, allocator, measured),
        .aggregate => |aggregate| {
            try bufs.sql.appendSlice(allocator, if (aggregate.function == .column_count) "count" else @tagName(aggregate.function));
            try bufs.sql.appendSlice(allocator, "(");
            if (aggregate.distinct) try bufs.sql.appendSlice(allocator, "DISTINCT ");
            if (aggregate.column) |column|
                try writeColumnRef(&bufs.sql, allocator, column)
            else
                try bufs.sql.appendSlice(allocator, "*");
            try bufs.sql.appendSlice(allocator, ")");
        },
        .related => |related| {
            try bufs.sql.appendSlice(allocator, "(SELECT ");
            try renderOrderValue(bufs, allocator, related.value);
            if (related.aggregate_limit) |limit| {
                try bufs.sql.appendSlice(allocator, " FROM (SELECT ");
                if (related.value.aggregate.column) |column|
                    try writeColumnRef(&bufs.sql, allocator, column)
                else
                    try bufs.sql.appendSlice(allocator, "1");
                try renderRelatedOrderScan(bufs, allocator, related);
                try bufs.sql.print(allocator, " LIMIT {d}) AS ", .{limit});
                try writeIdent(&bufs.sql, allocator, related.from.alias);
            } else {
                try renderRelatedOrderScan(bufs, allocator, related);
                if (related.value != .aggregate) try bufs.sql.appendSlice(allocator, " LIMIT 1");
            }
            try bufs.sql.appendSlice(allocator, ")");
        },
    }
}

fn renderRelatedOrderScan(bufs: *Buffers, allocator: std.mem.Allocator, related: *const ast.RelatedOrder) Error!void {
    try bufs.sql.appendSlice(allocator, " FROM ");
    try writeSource(bufs, allocator, related.from);
    try bufs.sql.appendSlice(allocator, " AS ");
    try writeIdent(&bufs.sql, allocator, related.from.alias);
    try bufs.sql.appendSlice(allocator, " WHERE ");
    try renderExpr(bufs, allocator, related.where);
}

/// A source with only the computed fields its condition reads: PostgreSQL
/// plans every one that is offered. They are written once the condition is,
/// and hold no parameters, so nothing is rendered twice.
fn renderExists(bufs: *Buffers, allocator: std.mem.Allocator, select: *const ast.Select) Error!void {
    const table = select.from;
    if (table.computed.len == 0 or table.mask != null or table.function != null or table.template != null or select.items.len != 0) return renderSelect(bufs, allocator, select);
    var bare = select.*;
    bare.from.computed = &.{};
    const start = bufs.sql.items.len;
    try renderSelect(bufs, allocator, &bare);

    var used: std.ArrayListUnmanaged(@import("schema").ComputedField) = .empty;
    defer used.deinit(allocator);
    var needle: std.ArrayListUnmanaged(u8) = .empty;
    defer needle.deinit(allocator);
    const text = bufs.sql.items[start..];
    for (table.computed) |field| {
        needle.clearRetainingCapacity();
        try writeColumnRef(&needle, allocator, .{ .table_alias = table.alias, .column = field.name });
        if (std.mem.indexOf(u8, text, needle.items) != null) try used.append(allocator, field);
    }
    needle.clearRetainingCapacity();
    try writeColumnRef(&needle, allocator, .{ .table_alias = table.alias, .column = ast.row_column });
    if (used.items.len == 0 and std.mem.indexOf(u8, text, needle.items) == null) return;

    var plain: Buffers = .{};
    defer plain.sql.deinit(allocator);
    defer plain.params.deinit(allocator);
    // The source as it was written, and as it should have been.
    try writeSource(&plain, allocator, bare.from);
    const before = plain.sql.items.len;
    var full = table;
    full.computed = if (used.items.len != 0) used.items else table.computed;
    try writeSource(&plain, allocator, full);
    const prefix = "SELECT NULL FROM ".len;
    try bufs.sql.replaceRange(allocator, start + prefix, before, plain.sql.items[before..]);
}

fn renderSelect(bufs: *Buffers, allocator: std.mem.Allocator, select: *const ast.Select) Error!void {
    try bufs.sql.appendSlice(allocator, "SELECT ");
    if (select.distinct_on.len > 0) {
        try bufs.sql.appendSlice(allocator, "DISTINCT ON (");
        for (select.distinct_on, 0..) |column, i| {
            if (i > 0) try bufs.sql.appendSlice(allocator, ", ");
            try writeColumnRef(&bufs.sql, allocator, column);
        }
        try bufs.sql.appendSlice(allocator, ") ");
    }
    if (select.items.len == 0) {
        // A relationship/collection with no requested fields still needs a
        // valid (if useless) column list; NULL keeps the SQL well-formed.
        try bufs.sql.appendSlice(allocator, "NULL");
    }
    for (select.items, 0..) |item, i| {
        if (i > 0) try bufs.sql.appendSlice(allocator, ", ");
        try renderSelectItem(bufs, allocator, item);
    }

    if (nearestFirst(select)) |rows| {
        try bufs.sql.appendSlice(allocator, " FROM (SELECT *");
        try writeFrom(bufs, allocator, select);
        try writeOrderBy(bufs, allocator, select.order_by[0..1]);
        try bufs.sql.print(allocator, " FETCH FIRST {d} ROWS WITH TIES) AS ", .{rows});
        try writeIdent(&bufs.sql, allocator, select.from.alias);
    } else try writeFrom(bufs, allocator, select);
    try writeOrderBy(bufs, allocator, select.order_by);

    // A forced single_row LIMIT 1 (see appendRowSet) always wins over this;
    // appendRowSet is the only caller and passes select.limit through as-is,
    // overriding it there rather than here keeps this function a faithful,
    // context-free rendering of exactly the Select value it's given.
    if (select.limit) |limit| {
        if (select.with_ties)
            try bufs.sql.print(allocator, " FETCH FIRST {d} ROWS WITH TIES", .{limit})
        else
            try bufs.sql.print(allocator, " LIMIT {d}", .{limit});
    }
    if (select.offset) |offset| {
        try bufs.sql.print(allocator, " OFFSET {d}", .{offset});
    }
}

/// How many rows to take by distance alone before the rest of the order is
/// applied to them and those level with the last. Before version 17 PostgreSQL
/// reads what is nearest from an index only if nothing else is ordered by, and
/// a tie-break, which every page has, would sort the whole table.
fn nearestFirst(select: *const ast.Select) ?u64 {
    const limit = select.limit orelse return null;
    if (select.order_by.len < 2 or select.with_ties or select.distinct_on.len != 0) return null;
    const first = select.order_by[0];
    if (first.value != .measured or (first.direction != .asc and first.direction != .asc_nulls_last)) return null;
    // A computed field takes the row as the table's own type.
    if (select.from.computed.len != 0 or select.from.function != null or select.from.template != null) return null;
    for (select.items) |item| switch (item) {
        .column => {},
        .call => return null,
        .relationship => |found| if (found.subquery.select.from.function_row != null) return null,
    };
    return @as(u64, limit) + (select.offset orelse 0);
}

fn writeFrom(bufs: *Buffers, allocator: std.mem.Allocator, select: *const ast.Select) Error!void {
    try bufs.sql.appendSlice(allocator, " FROM ");
    try writeSource(bufs, allocator, select.from);
    try bufs.sql.appendSlice(allocator, " AS ");
    try writeIdent(&bufs.sql, allocator, select.from.alias);

    if (select.where) |where_expr| {
        try bufs.sql.appendSlice(allocator, " WHERE ");
        try renderExpr(bufs, allocator, where_expr);
    }
}

fn writeOrderBy(bufs: *Buffers, allocator: std.mem.Allocator, order_by: anytype) Error!void {
    if (order_by.len > 0) {
        try bufs.sql.appendSlice(allocator, " ORDER BY ");
        for (order_by, 0..) |item, i| {
            if (i > 0) try bufs.sql.appendSlice(allocator, ", ");
            // An index on a distance measures each row it reads before any condition is
            // tried on it. Never null here, but nothing an index is on.
            const measured = item.value == .measured;
            bufs.ruled = bufs.ruled or measured;
            const veiled = measured and bufs.order == .rule_first;
            if (veiled) {
                try bufs.sql.appendSlice(allocator, "CASE WHEN ");
                try writeColumnRef(&bufs.sql, allocator, item.value.measured.column);
                try bufs.sql.appendSlice(allocator, " IS NULL AND ");
                try writeColumnRef(&bufs.sql, allocator, item.value.measured.column);
                try bufs.sql.appendSlice(allocator, " IS NOT NULL THEN NULL ELSE ");
            }
            try renderOrderValue(bufs, allocator, item.value);
            if (veiled) try bufs.sql.appendSlice(allocator, " END");
            try bufs.sql.appendSlice(allocator, switch (item.direction) {
                .asc => " ASC",
                .desc => " DESC",
                .asc_nulls_first => " ASC NULLS FIRST",
                .asc_nulls_last => " ASC NULLS LAST",
                .desc_nulls_first => " DESC NULLS FIRST",
                .desc_nulls_last => " DESC NULLS LAST",
            });
        }
    }
}

fn writeStringLiteral(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) Error!void {
    try buf.append(allocator, '\'');
    for (s) |c| {
        if (c == '\'') try buf.append(allocator, '\'');
        try buf.append(allocator, c);
    }
    try buf.append(allocator, '\'');
}

fn writeExtent(bufs: *Buffers, allocator: std.mem.Allocator, alias: []const u8) Error!void {
    try bufs.sql.appendSlice(allocator, "ST_Extent(");
    try writeColumnRef(&bufs.sql, allocator, .{ .table_alias = "t", .column = alias });
    try bufs.sql.appendSlice(allocator, "::geometry)");
}

/// Every aggregate reads from the row-set wrapper's own alias ("t", the same
/// one `appendRowSet` wraps `select` in), never the base table -- see
/// docs/decisions/0008-aggregate-rendering.md.
fn renderAggregateExpr(bufs: *Buffers, allocator: std.mem.Allocator, expr: ast.AggregateExpr) Error!void {
    switch (expr) {
        .star_count => try bufs.sql.appendSlice(allocator, "count(*)"),
        .column_count => |cc| {
            try bufs.sql.appendSlice(allocator, "count(");
            if (cc.distinct) try bufs.sql.appendSlice(allocator, "DISTINCT ");
            try writeColumnRef(&bufs.sql, allocator, .{ .table_alias = "t", .column = cc.column_alias });
            try bufs.sql.appendSlice(allocator, ")");
        },
        .composite_count => |cc| {
            try bufs.sql.appendSlice(allocator, if (cc.distinct) "count(DISTINCT (" else "count((");
            for (cc.column_aliases, 0..) |alias, i| {
                if (i > 0) try bufs.sql.appendSlice(allocator, ", ");
                try writeColumnRef(&bufs.sql, allocator, .{ .table_alias = "t", .column = alias });
            }
            try bufs.sql.appendSlice(allocator, "))");
        },
        .single_column => |sc| if (sc.function == .extent) {
            // One pass: PostgreSQL computes equal aggregates once.
            try bufs.sql.appendSlice(allocator, "CASE WHEN ");
            try writeExtent(bufs, allocator, sc.column_alias);
            try bufs.sql.appendSlice(allocator, " IS NOT NULL THEN json_build_array(");
            for ([_][]const u8{ "ST_XMin(", ", ST_YMin(", ", ST_XMax(", ", ST_YMax(" }) |edge| {
                try bufs.sql.appendSlice(allocator, edge);
                try writeExtent(bufs, allocator, sc.column_alias);
                try bufs.sql.append(allocator, ')');
            }
            try bufs.sql.appendSlice(allocator, ") END");
        } else {
            try bufs.sql.appendSlice(allocator, @tagName(sc.function));
            try bufs.sql.appendSlice(allocator, "(");
            try writeColumnRef(&bufs.sql, allocator, .{ .table_alias = "t", .column = sc.column_alias });
            try bufs.sql.appendSlice(allocator, ")");
        },
    }
}

/// The rows of `source` as a list, each showing `fields` or, without, all it has.
fn writeRows(bufs: *Buffers, allocator: std.mem.Allocator, source: []const u8, fields: ?[]const ast.RowField) Error!void {
    try bufs.sql.appendSlice(allocator, "coalesce(json_agg(");
    try writeRow(bufs, allocator, source, fields, false);
    try bufs.sql.appendSlice(allocator, "), '[]'::json)");
}

/// `json`: as a value of that type, which `json_agg` does without.
fn writeRow(bufs: *Buffers, allocator: std.mem.Allocator, source: []const u8, fields: ?[]const ast.RowField, json: bool) Error!void {
    const shown = fields orelse {
        if (json) try bufs.sql.appendSlice(allocator, "row_to_json(");
        try writeIdent(&bufs.sql, allocator, source);
        return bufs.sql.appendSlice(allocator, if (json) ".*)" else ".*");
    };
    if (shown.len == 0) return bufs.sql.appendSlice(allocator, "'{}'::json");
    // Slower than a row by a quarter, but its keys are text and not names.
    if (ast.RowField.unlessNamed(shown) != null) return writeObject(bufs, allocator, source, shown);
    try bufs.sql.appendSlice(allocator, "(SELECT row_to_json(\"disp\".*) FROM (SELECT ");
    for (shown, 0..) |field, i| {
        if (i > 0) try bufs.sql.appendSlice(allocator, ", ");
        try writeColumnRef(&bufs.sql, allocator, .{ .table_alias = source, .column = field.column });
        try bufs.sql.appendSlice(allocator, " AS ");
        try writeIdent(&bufs.sql, allocator, field.key);
    }
    try bufs.sql.appendSlice(allocator, ") AS \"disp\")");
}

/// One object of `members`, aggregates or fields of `source`. `json_build_object` takes a hundred arguments, so
/// more than fifty are written as several objects, joined without the braces
/// between them.
fn writeObject(bufs: *Buffers, allocator: std.mem.Allocator, source: []const u8, members: anytype) Error!void {
    const most = 50;
    const joined = members.len > most;
    if (joined) try bufs.sql.append(allocator, '(');
    var start: usize = 0;
    while (start < members.len) : (start += most) {
        const end = @min(start + most, members.len);
        if (start > 0) try bufs.sql.appendSlice(allocator, " || ', ' || pg_catalog.substr(");
        if (end < members.len) try bufs.sql.appendSlice(allocator, "pg_catalog.left(");
        try bufs.sql.appendSlice(allocator, "json_build_object(");
        for (members[start..end], 0..) |member, i| {
            if (i > 0) try bufs.sql.appendSlice(allocator, ", ");
            if (@TypeOf(member) == ast.RowField) {
                try writeStringLiteral(&bufs.sql, allocator, member.key);
                try bufs.sql.appendSlice(allocator, ", ");
                try writeColumnRef(&bufs.sql, allocator, .{ .table_alias = source, .column = member.column });
            } else {
                try writeStringLiteral(&bufs.sql, allocator, member.alias);
                try bufs.sql.appendSlice(allocator, ", ");
                try renderAggregateExpr(bufs, allocator, member.expr);
                if (member.stringify) try bufs.sql.appendSlice(allocator, if (member.array) "::text[]" else "::text");
            }
        }
        try bufs.sql.append(allocator, ')');
        if (joined) try bufs.sql.appendSlice(allocator, "::pg_catalog.text");
        if (end < members.len) try bufs.sql.appendSlice(allocator, ", -1)");
        if (start > 0) try bufs.sql.appendSlice(allocator, ", 2)");
    }
    if (joined) try bufs.sql.appendSlice(allocator, ")::pg_catalog.json");
}

/// Wraps a row-producing Select (plus any aggregates) as an NDC-shaped RowSet
/// JSON object: `{"rows": [...], "aggregates": {...}}`, either key omitted
/// when not applicable (see docs/decisions/0008-aggregate-rendering.md). Used
/// identically for the top-level query result and for every nested
/// relationship field, which is what makes both object and array
/// relationships (and now aggregates on either) render through the same code
/// path (`force_single_row` just caps the wrapped select at one row for
/// object relationships).
fn appendRowSet(bufs: *Buffers, allocator: std.mem.Allocator, rsq: *const ast.RowSetQuery, force_single_row: bool) Error!void {
    try bufs.sql.appendSlice(allocator, "SELECT json_build_object(");
    // Rows and aggregates share one scan unless that would be wrong: a distinct
    // aggregate re-sorts its input, reordering the rows, and a permission limit
    // caps the rows but not what is aggregated.
    const wants_rows = rsq.include_empty_rows or rsq.aggregates.len == 0 or (if (rsq.row_fields) |fields| fields.len else rsq.select.items.len) > 0;
    const resorts = for (rsq.aggregates) |aggregate| {
        switch (aggregate.expr) {
            .column_count => |count| if (count.distinct) break true,
            .composite_count => |count| if (count.distinct) break true,
            else => {},
        }
    } else false;
    const split = wants_rows and rsq.aggregates.len > 0 and (resorts or rsq.aggregate_window != null);

    if (wants_rows) {
        try bufs.sql.appendSlice(allocator, if (split) "'rows', (SELECT " else "'rows', ");
        try writeRows(bufs, allocator, "t", rsq.row_fields);
    }

    // The same rows under the aggregates' own limit, without the nested
    // selections that only the returned rows need.
    var covered = rsq.select.*;
    if (rsq.aggregate_window) |window| {
        var count: usize = 0;
        const columns = try allocator.alloc(ast.SelectItem, covered.items.len);
        for (covered.items) |item| if (item == .column) {
            columns[count] = item;
            count += 1;
        };
        covered.items = columns[0..count];
        covered.limit = window.limit;
    }
    if (split) {
        try appendScan(bufs, allocator, rsq.select, force_single_row);
        try bufs.sql.appendSlice(allocator, "), 'aggregates', (SELECT ");
    }
    if (rsq.aggregates.len > 0) {
        if (!split) {
            if (wants_rows) try bufs.sql.appendSlice(allocator, ", ");
            try bufs.sql.appendSlice(allocator, "'aggregates', ");
        }
        try writeObject(bufs, allocator, "t", rsq.aggregates);
    }

    if (split) {
        try appendScan(bufs, allocator, &covered, force_single_row);
        try bufs.sql.appendSlice(allocator, "))");
    } else {
        try bufs.sql.appendSlice(allocator, ")");
        try appendScan(bufs, allocator, if (wants_rows) rsq.select else &covered, force_single_row);
    }
}

fn appendScan(bufs: *Buffers, allocator: std.mem.Allocator, select: *const ast.Select, force_single_row: bool) Error!void {
    try bufs.sql.appendSlice(allocator, " FROM (");
    if (force_single_row) {
        var limited = select.*;
        limited.limit = @min(limited.limit orelse 1, 1);
        try renderSelect(bufs, allocator, &limited);
    } else {
        try renderSelect(bufs, allocator, select);
    }
    try bufs.sql.appendSlice(allocator, ") AS \"t\"");
}

/// Renders a top-level query as a single statement returning one row with one
/// JSON column shaped as `{"rows": [...], "aggregates": {...}}`, matching the
/// NDC QueryResponse RowSet shape directly — see
/// docs/decisions/0003-json-shaping-sql-in-generator.md and
/// docs/decisions/0008-aggregate-rendering.md.
fn renderRowSet(allocator: std.mem.Allocator, rsq: *const ast.RowSetQuery, masks: []const ast.Mask) Error!RenderedSql {
    return renderRowSetIn(.any, allocator, rsq, masks);
}

pub fn renderRowSetIn(order: Order, allocator: std.mem.Allocator, rsq: *const ast.RowSetQuery, masks: []const ast.Mask) Error!RenderedSql {
    var bufs = Buffers{ .masks = masks, .order = order };
    try appendRowSet(&bufs, allocator, rsq, false);
    return .{
        .ruled = bufs.ruled,
        .sql = try bufs.sql.toOwnedSlice(allocator),
        .params = try bufs.params.toOwnedSlice(allocator),
    };
}

fn writeTableRef(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, table: ast.TableRef) Error!void {
    try writeIdent(buf, allocator, table.schema);
    try buf.append(allocator, '.');
    try writeIdent(buf, allocator, table.table);
}

/// The table as a composed role reads it: only the rows some parent admits,
/// and null in a cell none of those parents shows. Joins read the raw copies.
fn writeMasked(bufs: *Buffers, allocator: std.mem.Allocator, table: ast.TableRef, mask: ast.Mask) Error!void {
    try bufs.sql.appendSlice(allocator, "(SELECT ");
    var first = true;
    for ([_][]const []const u8{ mask.columns, mask.computed }) |names| for (names) |name| {
        if (!first) try bufs.sql.appendSlice(allocator, ", ");
        first = false;
        const when: ?ast.SqlExpr = for (mask.cells) |cell| {
            if (std.mem.eql(u8, cell.column, name)) break cell.when;
        } else null;
        if (when) |condition| {
            try bufs.sql.appendSlice(allocator, "CASE WHEN ");
            try renderExpr(bufs, allocator, condition);
            try bufs.sql.appendSlice(allocator, " THEN ");
        }
        // Always the column. But a plain one PostgreSQL would look up in its
        // statistics, which sample hidden rows, and try the condition on those.
        const veiled = when == null and bufs.order == .rule_first;
        if (veiled) {
            try bufs.sql.appendSlice(allocator, "CASE WHEN ");
            try writeIdent(&bufs.sql, allocator, ast.masked_alias);
            try bufs.sql.appendSlice(allocator, " IS NULL THEN NULL ELSE ");
        }
        try writeIdent(&bufs.sql, allocator, ast.masked_alias);
        try bufs.sql.append(allocator, '.');
        try writeIdent(&bufs.sql, allocator, name);
        if (when != null or veiled) try bufs.sql.appendSlice(allocator, " END");
        try bufs.sql.appendSlice(allocator, " AS ");
        try writeIdent(&bufs.sql, allocator, name);
        if (when == null) continue;
        try bufs.sql.appendSlice(allocator, ", ");
        try writeIdent(&bufs.sql, allocator, ast.masked_alias);
        try bufs.sql.append(allocator, '.');
        try writeIdent(&bufs.sql, allocator, name);
        try bufs.sql.appendSlice(allocator, " AS ");
        try writeIdent(&bufs.sql, allocator, try std.fmt.allocPrint(allocator, "__pg_gql_raw_{s}", .{name}));
    };
    try bufs.sql.appendSlice(allocator, " FROM ");
    var unmasked = table;
    unmasked.mask = null;
    try writeSource(bufs, allocator, unmasked);
    try bufs.sql.appendSlice(allocator, " AS ");
    try writeIdent(&bufs.sql, allocator, ast.masked_alias);
    if (mask.filter) |filter| {
        try bufs.sql.appendSlice(allocator, " WHERE ");
        try renderExpr(bufs, allocator, filter);
        // What is asked of the narrowed rows stays outside.
        bufs.ruled = true;
        if (bufs.order == .rule_first) try bufs.sql.appendSlice(allocator, " OFFSET 0");
    }
    try bufs.sql.append(allocator, ')');
}

fn writeSource(bufs: *Buffers, allocator: std.mem.Allocator, table: ast.TableRef) Error!void {
    const buf = &bufs.sql;
    if (table.mask) |index| return writeMasked(bufs, allocator, table, bufs.masks[index]);
    const computed = table.computed.len != 0;
    const wrapped = computed or table.columns.len != 0 or table.written;
    if (wrapped) {
        try buf.appendSlice(allocator, "(SELECT ");
        if (table.columns.len != 0) {
            try writeRenamed(buf, allocator, table);
        } else if (computed) {
            try writeIdent(buf, allocator, ast.row_alias);
            try buf.appendSlice(allocator, ".*");
        } else try buf.append(allocator, '*');
        for (table.computed) |field| {
            if (!field.isColumn()) continue;
            try buf.appendSlice(allocator, ", ");
            if (field.identity) |identity| {
                try writeIdentity(buf, allocator, ast.row_alias, identity);
            } else {
                try writeFunctionName(buf, allocator, field.db_schema, field.db_name);
                try buf.append(allocator, '(');
                try writeIdent(buf, allocator, ast.row_alias);
                try buf.appendSlice(allocator, ".*)");
            }
            try buf.appendSlice(allocator, " AS ");
            try writeIdent(buf, allocator, field.name);
        }
        if (computed) {
            try buf.appendSlice(allocator, ", ");
            try writeIdent(buf, allocator, ast.row_alias);
            try buf.appendSlice(allocator, " AS ");
            try writeIdent(buf, allocator, ast.row_column);
        }
        try buf.appendSlice(allocator, " FROM ");
    }
    if (table.template) |parts| {
        try buf.appendSlice(allocator, "(\n");
        for (parts) |part| {
            try buf.appendSlice(allocator, part.text);
            if (part.argument) |index| {
                try buf.appendSlice(allocator, "CAST(");
                try writePlaceholder(bufs, allocator, table.function.?[index].value);
                try buf.appendSlice(allocator, " AS ");
                try buf.appendSlice(allocator, part.cast);
                try buf.append(allocator, ')');
            }
        }
        // A trailing line comment must not swallow the parenthesis.
        try buf.appendSlice(allocator, "\n)");
    } else if (table.function) |arguments| {
        try writeTableRef(buf, allocator, table);
        try writeCallArguments(bufs, allocator, table.function_row, arguments);
    } else if (table.written) {
        try buf.appendSlice(allocator, "pg_catalog.json_populate_recordset(NULL::");
        try writeTableRef(buf, allocator, table);
        try buf.appendSlice(allocator, ", ");
        try writePlaceholder(bufs, allocator, .written_rows);
        try buf.appendSlice(allocator, "::pg_catalog.json)");
    } else try writeTableRef(buf, allocator, table);
    if (computed) {
        try buf.appendSlice(allocator, " AS ");
        try writeIdent(buf, allocator, ast.row_alias);
    }
    if (wrapped) try buf.append(allocator, ')');
}

fn writeFunctionName(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, schema_name: []const u8, name: []const u8) Error!void {
    try writeIdent(buf, allocator, schema_name);
    try buf.append(allocator, '.');
    try writeIdent(buf, allocator, name);
}

fn writeCallArguments(bufs: *Buffers, allocator: std.mem.Allocator, row: ?ast.ColumnRef, arguments: []const ast.FunctionArgument) Error!void {
    try bufs.sql.append(allocator, '(');
    if (row) |first| try writeColumnRef(&bufs.sql, allocator, first);
    for (arguments, 0..) |argument, index| {
        if (index > 0 or row != null) try bufs.sql.appendSlice(allocator, ", ");
        try writeIdent(&bufs.sql, allocator, argument.name);
        try bufs.sql.appendSlice(allocator, " => ");
        try writePlaceholder(bufs, allocator, argument.value);
    }
    try bufs.sql.append(allocator, ')');
}

fn writeRenamed(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, table: ast.TableRef) Error!void {
    for (table.columns, 0..) |column, index| {
        if (index > 0) try buf.appendSlice(allocator, ", ");
        try writeIdent(buf, allocator, column.db);
        try buf.appendSlice(allocator, " AS ");
        try writeIdent(buf, allocator, column.api);
    }
}

fn renderInsert(bufs: *Buffers, allocator: std.mem.Allocator, ins: ast.InsertStatement) Error!void {
    try bufs.sql.appendSlice(allocator, "INSERT INTO ");
    try writeTableRef(&bufs.sql, allocator, ins.table);
    // A target table literally named "excluded" would otherwise hide the
    // special EXCLUDED binding used by ON CONFLICT DO UPDATE.
    if (ins.conflict != null) {
        try bufs.sql.appendSlice(allocator, " AS ");
        try writeIdent(&bufs.sql, allocator, ast.insert_target_alias);
    }
    if (ins.columns.len == 0) {
        try bufs.sql.appendSlice(allocator, " DEFAULT VALUES");
        if (ins.conflict) |conflict| try renderConflict(bufs, allocator, conflict);
        return;
    }
    try bufs.sql.appendSlice(allocator, " (");
    for (ins.columns, 0..) |column, index| {
        if (index > 0) try bufs.sql.appendSlice(allocator, ", ");
        try writeIdent(&bufs.sql, allocator, column);
    }
    try bufs.sql.appendSlice(allocator, ") VALUES ");
    for (ins.rows, 0..) |row, index| {
        if (index > 0) try bufs.sql.appendSlice(allocator, ", ");
        try bufs.sql.append(allocator, '(');
        for (row, 0..) |value, column_index| {
            if (column_index > 0) try bufs.sql.appendSlice(allocator, ", ");
            if (value) |bound|
                try writePlaceholder(bufs, allocator, bound)
            else
                try bufs.sql.appendSlice(allocator, "DEFAULT");
        }
        try bufs.sql.append(allocator, ')');
    }
    if (ins.conflict) |conflict| try renderConflict(bufs, allocator, conflict);
}

fn renderConflict(bufs: *Buffers, allocator: std.mem.Allocator, conflict: ast.InsertConflict) Error!void {
    try bufs.sql.appendSlice(allocator, " ON CONFLICT ON CONSTRAINT ");
    try writeIdent(&bufs.sql, allocator, conflict.constraint);
    if (conflict.update_columns.len == 0) {
        try bufs.sql.appendSlice(allocator, " DO NOTHING");
        return;
    }
    try bufs.sql.appendSlice(allocator, " DO UPDATE SET ");
    for (conflict.update_columns, 0..) |column, index| {
        if (index > 0) try bufs.sql.appendSlice(allocator, ", ");
        try writeIdent(&bufs.sql, allocator, column);
        try bufs.sql.appendSlice(allocator, " = EXCLUDED.");
        try writeIdent(&bufs.sql, allocator, column);
    }
    for (conflict.presets) |preset| {
        try bufs.sql.appendSlice(allocator, ", ");
        try writeIdent(&bufs.sql, allocator, preset.column);
        try bufs.sql.appendSlice(allocator, " = ");
        try writePlaceholder(bufs, allocator, preset.value);
    }
    if (conflict.predicate) |predicate| {
        try bufs.sql.appendSlice(allocator, " WHERE ");
        try renderExpr(bufs, allocator, predicate);
    }
}

fn renderWriteWhere(
    bufs: *Buffers,
    allocator: std.mem.Allocator,
    pk_columns: []const []const u8,
    pk_values: []const ast.Value,
    predicate: ?ast.SqlExpr,
) Error!void {
    try bufs.sql.appendSlice(allocator, " WHERE ");
    for (pk_columns, pk_values, 0..) |col, val, i| {
        if (i > 0) try bufs.sql.appendSlice(allocator, " AND ");
        try writeIdent(&bufs.sql, allocator, col);
        try bufs.sql.appendSlice(allocator, " = ");
        try writePlaceholder(bufs, allocator, val);
    }
    if (predicate) |filter| {
        if (pk_columns.len != 0) try bufs.sql.appendSlice(allocator, " AND ");
        try renderExpr(bufs, allocator, filter);
    } else if (pk_columns.len == 0) {
        try bufs.sql.appendSlice(allocator, "FALSE");
    }
}

fn renderUpdate(bufs: *Buffers, allocator: std.mem.Allocator, upd: ast.UpdateStatement) Error!void {
    if (upd.assignments.len == 0) {
        try bufs.sql.appendSlice(allocator, "SELECT ");
        if (upd.table.columns.len == 0) try bufs.sql.append(allocator, '*') else try writeRenamed(&bufs.sql, allocator, upd.table);
        try bufs.sql.appendSlice(allocator, " FROM ");
        try writeTableRef(&bufs.sql, allocator, upd.table);
        return bufs.sql.appendSlice(allocator, " WHERE FALSE");
    }
    try bufs.sql.appendSlice(allocator, "UPDATE ");
    try writeTableRef(&bufs.sql, allocator, upd.table);
    try bufs.sql.appendSlice(allocator, " SET ");
    for (upd.assignments, 0..) |assignment, i| {
        if (i > 0) try bufs.sql.appendSlice(allocator, ", ");
        try writeIdent(&bufs.sql, allocator, assignment.column);
        try bufs.sql.appendSlice(allocator, " = ");
        const column: ast.ColumnRef = .{ .table_alias = upd.table.alias, .column = assignment.column };
        if (assignment.operator == ._prepend) {
            try writePlaceholder(bufs, allocator, assignment.value);
            try bufs.sql.appendSlice(allocator, "::jsonb || ");
            try writeColumnRef(&bufs.sql, allocator, column);
        } else {
            if (assignment.operator != ._set) {
                try writeColumnRef(&bufs.sql, allocator, column);
                try bufs.sql.appendSlice(allocator, switch (assignment.operator) {
                    ._inc => " + ",
                    ._append => " || ",
                    ._delete_key, ._delete_elem => " - ",
                    ._delete_at_path => " #- ",
                    ._prepend, ._set => unreachable,
                });
            }
            try writePlaceholder(bufs, allocator, assignment.value);
            try bufs.sql.appendSlice(allocator, switch (assignment.operator) {
                ._append => "::jsonb",
                ._delete_key => "::text",
                ._delete_elem => "::integer",
                else => "",
            });
        }
    }
    try renderWriteWhere(bufs, allocator, upd.pk_columns, upd.pk_values, upd.predicate);
}

fn renderDelete(bufs: *Buffers, allocator: std.mem.Allocator, del: ast.DeleteStatement) Error!void {
    try bufs.sql.appendSlice(allocator, "DELETE FROM ");
    try writeTableRef(&bufs.sql, allocator, del.table);
    try renderWriteWhere(bufs, allocator, del.pk_columns, del.pk_values, del.predicate);
}

/// Renders a mutation as `WITH mutated AS (<insert|update|delete> RETURNING
/// *) SELECT json_build_object('affected_rows', (SELECT count(*) FROM
/// mutated), 'returning', (...))`. Both `affected_rows` and `returning` are
/// scalar subqueries against the CTE composed directly into one
/// `json_build_object` call with no outer `FROM` clause of its own -- this is
/// what guarantees the statement always returns exactly one row even when
/// `mutated` itself has zero rows (a `*_by_pk` operation targeting a
/// nonexistent row), rather than the naive `SELECT ... FROM mutated` form
/// returning zero rows in that case. See
/// docs/decisions/0011-mutation-transactions.md.
pub fn renderMutation(order: Order, allocator: std.mem.Allocator, stmt: *const ast.MutationStatement) Error!RenderedSql {
    var bufs = Buffers{ .order = order };
    if (stmt.op == .insert and stmt.op.insert.rows.len == 0) {
        try bufs.sql.appendSlice(allocator, "SELECT json_build_object('affected_rows', 0");
        if (stmt.returning != null) try bufs.sql.appendSlice(allocator, ", 'returning', '[]'::json");
        if (stmt.rows) try bufs.sql.appendSlice(allocator, ", 'rows', '[]'::text");
        if (stmt.post_check != null) try bufs.sql.appendSlice(allocator, ", 'policy_ok', true");
        try bufs.sql.append(allocator, ')');
        return .{ .sql = try bufs.sql.toOwnedSlice(allocator), .params = &.{} };
    }

    try bufs.sql.appendSlice(allocator, "WITH mutated AS (");
    switch (stmt.op) {
        .insert => |ins| try renderInsert(&bufs, allocator, ins),
        .update => |upd| try renderUpdate(&bufs, allocator, upd),
        .delete => |del| try renderDelete(&bufs, allocator, del),
    }
    const target = switch (stmt.op) {
        inline else => |write| write.table,
    };
    // An update that assigns nothing is a read of no rows: see `renderUpdate`.
    if (stmt.op != .update or stmt.op.update.assignments.len != 0) {
        try bufs.sql.appendSlice(allocator, " RETURNING ");
        if (target.columns.len == 0) {
            try bufs.sql.append(allocator, '*');
        } else try writeRenamed(&bufs.sql, allocator, target);
        // PostgreSQL leaves `xmax` zero on a row an upsert inserted, and sets
        // it on one it updated.
        if (stmt.conflict_check != null) try bufs.sql.appendSlice(allocator, ", xmax = 0 AS \"__pg_gql_inserted\"");
    }
    try bufs.sql.appendSlice(allocator, ") ");
    const result_offset = bufs.sql.items.len;
    try bufs.sql.appendSlice(allocator, "SELECT json_build_object('affected_rows', (SELECT count(*) FROM mutated)");

    if (stmt.post_check) |predicate| {
        try bufs.sql.appendSlice(allocator, ", 'policy_ok', (SELECT coalesce(bool_and((");
        if (stmt.conflict_check) |updated| {
            try bufs.sql.appendSlice(allocator, "CASE WHEN \"mutated\".\"__pg_gql_inserted\" THEN (");
            try renderExpr(&bufs, allocator, predicate);
            try bufs.sql.appendSlice(allocator, ") ELSE (");
            try renderExpr(&bufs, allocator, updated);
            try bufs.sql.appendSlice(allocator, ") END");
        } else try renderExpr(&bufs, allocator, predicate);
        try bufs.sql.appendSlice(allocator, ") IS TRUE), true) FROM mutated)");
    }

    if (stmt.rows) {
        try bufs.sql.appendSlice(allocator, ", 'rows', (SELECT coalesce(json_agg(\"db\".*), '[]'::json)::text FROM (SELECT ");
        if (target.columns.len == 0) try bufs.sql.appendSlice(allocator, "mutated.*");
        for (target.columns, 0..) |column, index| {
            if (index > 0) try bufs.sql.appendSlice(allocator, ", ");
            try writeIdent(&bufs.sql, allocator, column.api);
            try bufs.sql.appendSlice(allocator, " AS ");
            try writeIdent(&bufs.sql, allocator, column.db);
        }
        try bufs.sql.appendSlice(allocator, " FROM mutated) AS \"db\")");
    }

    if (stmt.returning) |columns| {
        try bufs.sql.appendSlice(allocator, ", 'returning', (SELECT ");
        try writeRows(&bufs, allocator, "ret", stmt.returning_fields);
        try bufs.sql.appendSlice(allocator, " FROM (SELECT ");
        for (columns, 0..) |c, i| {
            if (i > 0) try bufs.sql.appendSlice(allocator, ", ");
            if (c.geojson) try bufs.sql.appendSlice(allocator, "ST_AsGeoJSON(");
            try writeColumnValue(&bufs, allocator, c);
            if (c.geojson) try bufs.sql.appendSlice(allocator, ", 15, 4)::json");
            if (c.stringify) try bufs.sql.appendSlice(allocator, if (c.array) "::text[]" else "::text");
            try bufs.sql.appendSlice(allocator, " AS ");
            try writeIdent(&bufs.sql, allocator, c.alias);
        }
        try bufs.sql.appendSlice(allocator, " FROM mutated) AS \"ret\")");
    }

    try bufs.sql.appendSlice(allocator, ")");

    return .{
        .ruled = bufs.ruled,
        .sql = try bufs.sql.toOwnedSlice(allocator),
        .params = try bufs.params.toOwnedSlice(allocator),
        .result_offset = result_offset,
    };
}

/// Makes PostgreSQL answer SQL NULL instead of a result larger than
/// `max_bytes` (a value's size counts four more than its text), so an oversized one is never sent. Only the final SELECT is
/// wrapped: a data-modifying CTE must stay at the top level.
pub fn bounded(allocator: std.mem.Allocator, rendered: RenderedSql, max_bytes: usize) std.mem.Allocator.Error![]const u8 {
    var digits: [20]u8 = undefined;
    return boundedBy(allocator, rendered, std.fmt.bufPrint(&digits, "{d}", .{max_bytes}) catch unreachable);
}

/// `bounded` by one more parameter, after `rendered.params`: the text is then
/// the same whatever the limit.
pub fn boundedByParam(allocator: std.mem.Allocator, rendered: RenderedSql) std.mem.Allocator.Error![]const u8 {
    var parameter: [40]u8 = undefined;
    return boundedBy(allocator, rendered, std.fmt.bufPrint(&parameter, "${d}::pg_catalog.int8", .{rendered.params.len + 1}) catch unreachable);
}

fn boundedBy(allocator: std.mem.Allocator, rendered: RenderedSql, limit: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}SELECT CASE WHEN pg_catalog.pg_column_size(bounded.result) - 4 <= {s} THEN bounded.result END FROM ({s}) AS bounded(result)", .{
        rendered.sql[0..rendered.result_offset], limit, rendered.sql[rendered.result_offset..],
    });
}

test "renders a scalar-only select with no predicate" {
    const allocator = std.testing.allocator;
    const select = ast.Select{
        .items = &.{
            .{ .column = .{ .column = .{ .table_alias = "album", .column = "AlbumId" }, .alias = "AlbumId" } },
        },
        .from = .{ .schema = "public", .table = "album", .alias = "album" },
    };

    const rendered = try renderRowSet(allocator, &.{ .select = &select }, &.{});
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "json_build_object('rows'") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "\"album\".\"AlbumId\" AS \"AlbumId\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "FROM \"public\".\"album\" AS \"album\"") != null);
    try std.testing.expectEqual(@as(usize, 0), rendered.params.len);
}

test "renders a WHERE clause with and_/not_ nesting and correct param ordering" {
    const allocator = std.testing.allocator;

    const inner_not = ast.SqlExpr{ .is_null = .{ .table_alias = "album", .column = "Title" } };
    var children = [_]ast.SqlExpr{
        .{ .binary = .{
            .column = .{ .table_alias = "album", .column = "AlbumId" },
            .op = .gt,
            .rhs = .{ .value = .{ .text = "1" } },
        } },
        .{ .not_ = &inner_not },
    };
    const select = ast.Select{
        .items = &.{},
        .from = .{ .schema = "public", .table = "album", .alias = "album" },
        .where = .{ .and_ = &children },
    };

    const rendered = try renderRowSet(allocator, &.{ .select = &select }, &.{});
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "WHERE (\"album\".\"AlbumId\" > $1 AND NOT (\"album\".\"Title\" IS NULL))") != null);
    try std.testing.expectEqual(@as(usize, 1), rendered.params.len);
    try std.testing.expectEqualStrings("1", rendered.params[0].text);
}

test "a list is one parameter, so that lists of any length share a statement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const list: ast.BinaryRhs = .{ .value = .{ .text = "{1,2,3}" } };
    for ([_]struct { ast.BinaryExpr, []const u8 }{
        .{ .{ .column = .{ .table_alias = "album", .column = "Title" }, .op = .in, .rhs = list }, "\"album\".\"Title\" = ANY ($1)" },
        .{ .{ .column = .{ .table_alias = "album", .column = "spot", .cast = "\"geo\".\"spot\"" }, .op = .nin, .rhs = list }, "\"album\".\"spot\" <> ALL ($1::\"geo\".\"spot\"[])" },
    }) |case| {
        const select = ast.Select{
            .items = &.{},
            .from = .{ .schema = "public", .table = "album", .alias = "album" },
            .where = .{ .binary = case[0] },
        };
        const rendered = try renderRowSet(arena.allocator(), &.{ .select = &select }, &.{});
        try std.testing.expect(std.mem.indexOf(u8, rendered.sql, case[1]) != null);
        try std.testing.expectEqual(1, rendered.params.len);
    }
}

test "renders order_by, limit and offset" {
    const allocator = std.testing.allocator;
    const order_by = [_]ast.OrderByItem{
        .{ .value = .{ .column = .{ .table_alias = "album", .column = "Title" } }, .direction = .asc },
    };
    const select = ast.Select{
        .items = &.{},
        .from = .{ .schema = "public", .table = "album", .alias = "album" },
        .order_by = &order_by,
        .limit = 10,
        .offset = 5,
    };

    const rendered = try renderRowSet(allocator, &.{ .select = &select }, &.{});
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "ORDER BY \"album\".\"Title\" ASC LIMIT 10 OFFSET 5") != null);
}

test "a sort by a measure that failed is asked again without its index, though nothing is filtered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const spot: ast.ColumnRef = .{ .table_alias = "place", .column = "spot" };
    const select = ast.Select{
        .items = &.{},
        .from = .{ .schema = "public", .table = "place", .alias = "place" },
        .order_by = &.{.{ .value = .{ .measured = .{ .column = spot, .call = .{ .name = "to", .schema_name = "public", .function = "<->", .operator = true, .scalar = "geometry", .type_schema = "public", .type_name = "geometry" }, .value = .{ .text = "x" } } }, .direction = .asc }},
    };
    const first = try renderRowSetIn(.any, arena.allocator(), &.{ .select = &select }, &.{});
    const again = try renderRowSetIn(.rule_first, arena.allocator(), &.{ .select = &select }, &.{});
    try std.testing.expect(first.ruled);
    try std.testing.expectEqual(first.params.len, again.params.len);
    try std.testing.expect(std.mem.indexOf(u8, first.sql, "CASE WHEN") == null);
    try std.testing.expect(std.mem.indexOf(u8, again.sql, "ORDER BY CASE WHEN") != null);
}

test "renders a relationship field as a correlated subquery, forcing LIMIT 1 for object relationships" {
    const allocator = std.testing.allocator;
    const nested_items = [_]ast.SelectItem{
        .{ .column = .{ .column = .{ .table_alias = "artist", .column = "Name" }, .alias = "Name" } },
    };
    const join_condition = ast.SqlExpr{ .binary = .{
        .column = .{ .table_alias = "artist", .column = "artist_id" },
        .op = .eq,
        .rhs = .{ .column = .{ .table_alias = "album", .column = "artist_id" } },
    } };
    const nested_select = ast.Select{
        .items = &nested_items,
        .from = .{ .schema = "public", .table = "artist", .alias = "artist" },
        .where = join_condition,
        .limit = 99, // must be overridden to 1 by force_single_row
    };
    const nested_rsq = ast.RowSetQuery{ .select = &nested_select };
    const items = [_]ast.SelectItem{
        .{ .relationship = .{ .alias = "Artist", .subquery = &nested_rsq, .single_row = true } },
    };
    const select = ast.Select{
        .items = &items,
        .from = .{ .schema = "public", .table = "album", .alias = "album" },
    };

    const rendered = try renderRowSet(allocator, &.{ .select = &select }, &.{});
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "\"artist\".\"artist_id\" = \"album\".\"artist_id\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "LIMIT 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, ") AS \"Artist\"") != null);
    // The join condition is column-to-column, so it must not consume a parameter slot.
    try std.testing.expectEqual(@as(usize, 0), rendered.params.len);
}

test "an exists source offers only the computed fields its condition reads" {
    const allocator = std.testing.allocator;
    const computed = [_]@import("schema").ComputedField{
        .{ .name = "headline", .db_schema = "public", .db_name = "post_headline" },
        .{ .name = "score", .db_schema = "public", .db_name = "post_score" },
    };
    for ([_][]const u8{ "id", "score" }) |column| {
        const inner: ast.Select = .{
            .items = &.{},
            .from = .{ .schema = "public", .table = "post", .alias = "post", .computed = &computed },
            .where = .{ .binary = .{ .column = .{ .table_alias = "post", .column = column }, .op = .eq, .rhs = .{ .value = .{ .text = "1" } } } },
        };
        var bufs: Buffers = .{};
        defer bufs.sql.deinit(allocator);
        defer bufs.params.deinit(allocator);
        try renderExpr(&bufs, allocator, .{ .exists = &inner });
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, column, "id"))
            "EXISTS (SELECT NULL FROM \"public\".\"post\" AS \"post\" WHERE \"post\".\"id\" = $1)"
        else
            "EXISTS (SELECT NULL FROM (SELECT \"__pg_gql\".*, \"public\".\"post_score\"(\"__pg_gql\".*) AS \"score\", \"__pg_gql\" AS \"__pg_gql_row\" FROM \"public\".\"post\" AS \"__pg_gql\") AS \"post\" WHERE \"post\".\"score\" = $1)", bufs.sql.items);
    }
}

test "renders an exists expression as EXISTS (SELECT ... FROM ... WHERE ...)" {
    const allocator = std.testing.allocator;

    const join_condition = ast.SqlExpr{ .binary = .{
        .column = .{ .table_alias = "artist", .column = "artist_id" },
        .op = .eq,
        .rhs = .{ .column = .{ .table_alias = "album", .column = "artist_id" } },
    } };
    const name_predicate = ast.SqlExpr{ .binary = .{
        .column = .{ .table_alias = "artist", .column = "name" },
        .op = .eq,
        .rhs = .{ .value = .{ .text = "AC/DC" } },
    } };
    const conjuncts = [_]ast.SqlExpr{ join_condition, name_predicate };
    const exists_select = ast.Select{
        .items = &.{},
        .from = .{ .schema = "public", .table = "artist", .alias = "artist" },
        .where = .{ .and_ = &conjuncts },
    };

    const select = ast.Select{
        .items = &.{},
        .from = .{ .schema = "public", .table = "album", .alias = "album" },
        .where = .{ .exists = &exists_select },
    };

    const rendered = try renderRowSet(allocator, &.{ .select = &select }, &.{});
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "WHERE EXISTS (SELECT NULL FROM \"public\".\"artist\" AS \"artist\" WHERE (\"artist\".\"artist_id\" = \"album\".\"artist_id\" AND \"artist\".\"name\" = $1))") != null);
    try std.testing.expectEqual(@as(usize, 1), rendered.params.len);
    try std.testing.expectEqualStrings("AC/DC", rendered.params[0].text);
}

test "renders rows and aggregates together, computed over the same wrapped subquery" {
    const allocator = std.testing.allocator;
    const items = [_]ast.SelectItem{
        .{ .column = .{ .column = .{ .table_alias = "album", .column = "Title" }, .alias = "Title" } },
    };
    const select = ast.Select{
        .items = &items,
        .from = .{ .schema = "public", .table = "album", .alias = "album" },
    };
    const aggregates = [_]ast.AggregateItem{
        .{ .alias = "count", .expr = .star_count },
        .{ .alias = "max_id", .expr = .{ .single_column = .{ .column_alias = "AlbumId", .function = .max } } },
    };
    const rsq = ast.RowSetQuery{ .select = &select, .aggregates = &aggregates };

    const rendered = try renderRowSet(allocator, &rsq, &.{});
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    // Exactly one FROM-subquery scan ("t"), referenced by both 'rows' and 'aggregates'.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered.sql, "FROM ("));
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "'rows', coalesce(json_agg(\"t\".*), '[]'::json)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "'aggregates', json_build_object('count', count(*), 'max_id', max(\"t\".\"AlbumId\"))") != null);
}

test "no object is built of more than fifty aggregates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const select: ast.Select = .{ .items = &.{}, .from = .{ .schema = "public", .table = "album", .alias = "album" } };
    for ([_]usize{ 1, 50, 51, 100, 101, 120 }) |count| {
        const aggregates = try a.alloc(ast.AggregateItem, count);
        for (aggregates, 0..) |*aggregate, i| aggregate.* = .{ .alias = try std.fmt.allocPrint(a, "n{d}", .{i}), .expr = .star_count };
        const rendered = try renderRowSet(a, &.{ .select = &select, .row_fields = &.{}, .aggregates = aggregates }, &.{});
        // The first is the row set's own.
        var objects = std.mem.splitSequence(u8, rendered.sql, "json_build_object(");
        _ = objects.next();
        _ = objects.next();
        var written: usize = 0;
        var parts: usize = 0;
        while (objects.next()) |object| : (parts += 1) {
            const held = std.mem.count(u8, object, "count(*)");
            try std.testing.expect(held > 0 and held <= 50);
            written += held;
        }
        try std.testing.expectEqual(count, written);
        try std.testing.expectEqual((count + 49) / 50, parts);
        try std.testing.expectEqual(std.mem.count(u8, rendered.sql, "("), std.mem.count(u8, rendered.sql, ")"));
    }
}

test "aggregate-only query (no display fields) omits the 'rows' key" {
    const allocator = std.testing.allocator;
    const select = ast.Select{
        .items = &.{},
        .from = .{ .schema = "public", .table = "album", .alias = "album" },
    };
    const aggregates = [_]ast.AggregateItem{.{ .alias = "count", .expr = .star_count }};
    const rsq = ast.RowSetQuery{ .select = &select, .row_fields = &.{}, .aggregates = &aggregates };

    const rendered = try renderRowSet(allocator, &rsq, &.{});
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "'rows'") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "'aggregates', json_build_object('count', count(*))") != null);
}

test "row_fields re-projects 't' so an aggregate-only column doesn't leak into rows" {
    const allocator = std.testing.allocator;
    // "t" carries both the display field (Title) and an aggregate-support-only
    // column (AlbumId) -- row_fields says only "Title" should appear in
    // the 'rows' JSON, even though "t" itself has both columns.
    const items = [_]ast.SelectItem{
        .{ .column = .{ .column = .{ .table_alias = "album", .column = "Title" }, .alias = "Title" } },
        .{ .column = .{ .column = .{ .table_alias = "album", .column = "AlbumId" }, .alias = "AlbumId" } },
    };
    const select = ast.Select{
        .items = &items,
        .from = .{ .schema = "public", .table = "album", .alias = "album" },
    };
    const row_fields = [_]ast.RowField{.{ .key = "Title", .column = "Title" }};
    const aggregates = [_]ast.AggregateItem{
        .{ .alias = "max_id", .expr = .{ .single_column = .{ .column_alias = "AlbumId", .function = .max } } },
    };
    const rsq = ast.RowSetQuery{ .select = &select, .row_fields = &row_fields, .aggregates = &aggregates };

    const rendered = try renderRowSet(allocator, &rsq, &.{});
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "'rows', coalesce(json_agg((SELECT row_to_json(\"disp\".*) FROM (SELECT \"t\".\"Title\" AS \"Title\") AS \"disp\")), '[]'::json)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "max(\"t\".\"AlbumId\")") != null);
}

test "renders an insert with RETURNING data as one always-one-row statement" {
    const allocator = std.testing.allocator;
    const stmt = ast.MutationStatement{
        .op = .{ .insert = .{
            .table = .{ .schema = "public", .table = "album", .alias = "album" },
            .columns = &.{ "Title", "ArtistId" },
            .rows = &.{&.{ .{ .text = "Highway to Hell" }, .{ .text = "1" } }},
        } },
        .returning = &.{
            .{ .column = .{ .table_alias = "mutated", .column = "AlbumId" }, .alias = "AlbumId" },
        },
    };

    const rendered = try renderMutation(.any, allocator, &stmt);
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expectEqualStrings(
        "WITH mutated AS (INSERT INTO \"public\".\"album\" (\"Title\", \"ArtistId\") VALUES ($1, $2) RETURNING *) SELECT json_build_object('affected_rows', (SELECT count(*) FROM mutated), 'returning', (SELECT coalesce(json_agg(\"ret\".*), '[]'::json) FROM (SELECT \"mutated\".\"AlbumId\" AS \"AlbumId\" FROM mutated) AS \"ret\"))",
        rendered.sql,
    );
    try std.testing.expectEqual(@as(usize, 2), rendered.params.len);
    try std.testing.expectEqualStrings("Highway to Hell", rendered.params[0].text);
    try std.testing.expectEqualStrings("1", rendered.params[1].text);
}

test "renders an update by pk with a multi-column SET and WHERE" {
    const allocator = std.testing.allocator;
    const stmt = ast.MutationStatement{
        .op = .{ .update = .{
            .table = .{ .schema = "public", .table = "album", .alias = "album" },
            .assignments = &.{.{ .column = "Title", .value = .{ .text = "Renamed" } }},
            .pk_columns = &.{"AlbumId"},
            .pk_values = &.{.{ .text = "1" }},
        } },
    };

    const rendered = try renderMutation(.any, allocator, &stmt);
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expectEqualStrings(
        "WITH mutated AS (UPDATE \"public\".\"album\" SET \"Title\" = $1 WHERE \"AlbumId\" = $2 RETURNING *) SELECT json_build_object('affected_rows', (SELECT count(*) FROM mutated))",
        rendered.sql,
    );
    try std.testing.expectEqual(@as(usize, 2), rendered.params.len);
}

test "renders a delete by pk with no RETURNING key when fields were not requested" {
    const allocator = std.testing.allocator;
    const stmt = ast.MutationStatement{
        .op = .{ .delete = .{
            .table = .{ .schema = "public", .table = "album", .alias = "album" },
            .pk_columns = &.{"AlbumId"},
            .pk_values = &.{.{ .text = "1" }},
        } },
    };

    const rendered = try renderMutation(.any, allocator, &stmt);
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expectEqualStrings(
        "WITH mutated AS (DELETE FROM \"public\".\"album\" WHERE \"AlbumId\" = $1 RETURNING *) SELECT json_build_object('affected_rows', (SELECT count(*) FROM mutated))",
        rendered.sql,
    );
    try std.testing.expectEqual(@as(usize, 1), rendered.params.len);
}

test "a multi-column primary key ANDs every pk equality in WHERE" {
    const allocator = std.testing.allocator;
    const stmt = ast.MutationStatement{
        .op = .{ .delete = .{
            .table = .{ .schema = "public", .table = "order_item", .alias = "order_item" },
            .pk_columns = &.{ "OrderId", "LineNo" },
            .pk_values = &.{ .{ .text = "1" }, .{ .text = "2" } },
        } },
    };

    const rendered = try renderMutation(.any, allocator, &stmt);
    defer allocator.free(rendered.sql);
    defer allocator.free(rendered.params);

    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "WHERE \"OrderId\" = $1 AND \"LineNo\" = $2") != null);
}
