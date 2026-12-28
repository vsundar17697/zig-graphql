const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const ast = @import("ast.zig");
const pg_array = @import("pg_array.zig");

pub const Error = error{
    UnknownCollection,
    UnknownRelationship,
    UnsupportedComparisonValue,
    InvalidCompositeCount,
    UnsupportedJsonPath,
    InvalidDistinctColumn,
    InvalidAggregateColumn,
    InvalidDistinctOrder,
    InvalidOrderPath,
    InvalidOrderColumn,
} || std.mem.Allocator.Error;

fn functionArguments(allocator: std.mem.Allocator, call: ndc_ir.FunctionCall) Error![]const ast.FunctionArgument {
    const arguments = try allocator.alloc(ast.FunctionArgument, call.arguments.len);
    for (call.arguments, arguments) |given, *out| {
        // A list for an `_int4` argument is bound as an array of its elements.
        const array = given.value == .array and std.mem.startsWith(u8, given.scalar_type, "_");
        const scalar_type = if (!array) given.scalar_type else if (std.mem.startsWith(u8, given.scalar_type, "_json")) "jsonb" else "String";
        out.* = .{
            .name = given.name,
            .value = try columnValue(allocator, .{ .scalar_type = scalar_type, .array = array, .nullable = true }, given.value),
        };
    }
    return arguments;
}

/// A value bound where `field`'s type is expected. PostgreSQL parses the text
/// it is sent: JSON for `json` columns, an array literal for arrays.
pub fn columnValue(allocator: std.mem.Allocator, field: schema.ObjectField, value: std.json.Value) Error!ast.Value {
    if (value == .null) return .null_;
    if (schema.isGeoScalar(field.scalar_type)) {
        // GeoJSON or the text of it, which no array of them has here.
        const text = switch (value) {
            .string => |text| text,
            .object => try valueText(allocator, "jsonb", value),
            else => return Error.UnsupportedComparisonValue,
        };
        return if (field.array) Error.UnsupportedComparisonValue else geoValue(allocator, field.scalar_type, .{ .text = text });
    }
    if (!field.array) return .{ .text = try valueText(allocator, field.scalar_type, value) };
    // A string is an array already, in PostgreSQL's own notation, as in v2.
    if (value == .string) return .{ .text = value.string };
    if (value != .array) return Error.UnsupportedComparisonValue;
    const elements = try allocator.alloc(?[]const u8, value.array.items.len);
    for (value.array.items, elements) |item, *element|
        element.* = if (item == .null) null else try valueText(allocator, field.scalar_type, item);
    return .{ .text = try pg_array.encodeLiteral(allocator, elements) };
}

fn valueText(allocator: std.mem.Allocator, scalar: []const u8, value: std.json.Value) Error![]const u8 {
    // A list for a type that is not built in is its text, as a `vector` is written.
    if (schema.isJsonScalar(scalar) or (value == .array and schema.isEnumScalar(scalar)))
        return std.json.Stringify.valueAlloc(allocator, value, .{});
    return switch (value) {
        .string, .number_string => |text| text,
        .bool => |flag| if (flag) "t" else "f",
        inline .integer, .float => |number| std.fmt.allocPrint(allocator, "{d}", .{number}),
        .null, .array, .object => Error.UnsupportedComparisonValue,
    };
}

/// What an operator compares with: a value of the query, or a variable of it.
fn operandValue(allocator: std.mem.Allocator, field: schema.ObjectField, given: ndc_ir.ComparisonValue) Error!ast.Value {
    const geo = schema.isGeoScalar(field.scalar_type);
    const variable = try allocator.create(ast.Variable);
    variable.* = switch (given) {
        .scalar => |value| return columnValue(allocator, field, value),
        .session, .column => return Error.UnsupportedComparisonValue,
        .variable => |name| .{ .name = name, .type = if (geo) .{ .scalar_type = "jsonb", .nullable = true } else field },
    };
    return if (geo) geoValue(allocator, field.scalar_type, .{ .variable = variable }) else .{ .variable = variable };
}

/// `{distance, from, use_spheroid}` as `ST_DWithin` takes them.
fn distanceArguments(allocator: std.mem.Allocator, field: schema.ObjectField, given: ndc_ir.ComparisonValue) Error![]const ast.Value {
    // A variable would hold the whole object, which is three parameters.
    if (given != .scalar or given.scalar != .object) return Error.UnsupportedComparisonValue;
    const object = given.scalar.object;
    const distance = object.get("distance") orelse return Error.UnsupportedComparisonValue;
    const spheroid: std.json.Value = object.get("use_spheroid") orelse .{ .bool = true };
    const from = object.get("from") orelse return Error.UnsupportedComparisonValue;
    if (distance == .bool or from == .null or (spheroid != .bool and spheroid != .string)) return Error.UnsupportedComparisonValue;
    const arguments = try allocator.dupe(ast.Value, &.{
        try columnValue(allocator, field, from),
        .{ .text = try valueText(allocator, "Float", distance) },
        .{ .text = try valueText(allocator, "Boolean", spheroid) },
    });
    return if (std.mem.eql(u8, field.scalar_type, "geography")) arguments else arguments[0..2];
}

fn columnNamed(model: *const schema.SchemaModel, collection: []const u8, name: []const u8) Error!schema.ObjectField {
    const found = model.collections.get(collection) orelse return Error.UnknownCollection;
    const object = model.object_types.get(found.object_type) orelse return Error.UnknownCollection;
    return object.fields.get(name) orelse Error.UnsupportedComparisonValue;
}

fn measure(allocator: std.mem.Allocator, column: ast.ColumnRef, call: schema.extension.Call, value: std.json.Value) Error!ast.Measured {
    if (call.scalar.len == 0) return if (value == .null) .{ .column = column, .call = call, .value = .null_ } else Error.UnsupportedComparisonValue;
    return .{ .column = column, .call = call, .value = try columnValue(allocator, .{ .scalar_type = call.scalar, .nullable = true }, value) };
}

/// The measure is looked up in the server's own schema: a query names one, and
/// never what computes it.
fn measuredColumn(allocator: std.mem.Allocator, model: *const schema.SchemaModel, collection: []const u8, column: ast.ColumnRef, given: ndc_ir.Measured) Error!ast.Measured {
    const field = try columnNamed(model, collection, column.column);
    for (field.measures) |known| if (std.mem.eql(u8, known.field, given.name))
        return measure(allocator, column, known.method(given.method) orelse return Error.UnsupportedComparisonValue, given.value);
    return Error.UnsupportedComparisonValue;
}

/// `inner` read as GeoJSON where a `geometry` or a `geography` is expected.
fn geoValue(allocator: std.mem.Allocator, scalar_type: []const u8, inner: ast.Value) Error!ast.Value {
    const owned = try allocator.create(ast.Value);
    owned.* = inner;
    return .{ .geo = .{ .inner = owned, .geography = std.mem.eql(u8, scalar_type, "geography") } };
}

/// A table as a statement reads it, and those that it is read inside of.
pub const Scope = struct {
    /// Empty for what an aggregate comes to, which is no table's.
    collection: []const u8,
    alias: []const u8,
    outer: ?*const Scope = null,
    depth: usize = 0,

    /// `collection` read inside this one. Its alias is new all the way out, so it
    /// hides no table that a condition within may name. A table's own name is not:
    /// it may come again, and PostgreSQL drops what is over 63 bytes of it.
    fn inner(self: *const Scope, allocator: std.mem.Allocator, collection: []const u8) Error!Scope {
        const depth = self.depth + 1;
        return .{
            .collection = collection,
            .alias = try std.fmt.allocPrint(allocator, "__pg_gql_{d}", .{depth}),
            .outer = self,
            .depth = depth,
        };
    }

    fn table(self: *const Scope, model: *const schema.SchemaModel) Error!ast.TableRef {
        const found = model.collections.get(self.collection) orelse return Error.UnknownCollection;
        return .{ .schema = found.db_schema, .table = found.db_table, .alias = self.alias, .columns = found.columns, .computed = found.computed, .mask = found.mask };
    }

    fn column(self: *const Scope, name: []const u8) ast.ColumnRef {
        return .{ .table_alias = self.alias, .column = name };
    }

    /// The column that a rule compares one of this table with.
    fn other(self: *const Scope, model: *const schema.SchemaModel, given: ndc_ir.OtherColumn) Error!ast.ColumnRef {
        var found = self;
        for (0..given.out) |_| found = found.outer orelse return Error.UnsupportedComparisonValue;
        _ = try columnNamed(model, found.collection, given.name);
        return found.column(given.name);
    }
};

/// Appends the FK-equality conjuncts joining `source` (the collection
/// already being queried) to `target` (the collection a relationship or
/// exists check reaches into) onto `out`, from a Relationship's column_mapping
/// (key = source column, value = target column -- see docs/decisions/0006 and
/// schema/introspect.zig's forward/reverse derivation). Shared between
/// relationship-field lowering and `exists(related: ...)` lowering so the two
/// don't drift.
fn appendJoinConjuncts(
    allocator: std.mem.Allocator,
    schema_model: *const schema.SchemaModel,
    out: *std.ArrayListUnmanaged(ast.SqlExpr),
    rel: ndc_ir.Relationship,
    from: *const Scope,
    to: *const Scope,
) Error!void {
    const source = schema_model.collections.get(from.collection) orelse return Error.UnknownCollection;
    const target = schema_model.collections.get(to.collection) orelse return Error.UnknownCollection;
    // A join on nothing would match every row.
    if (rel.column_mapping.count() == 0) return Error.UnknownRelationship;
    var mapping_it = rel.column_mapping.iterator();
    while (mapping_it.next()) |mapping| {
        try out.append(allocator, .{ .binary = .{
            .column = to.column(try target.joinColumn(allocator, mapping.value_ptr.*)),
            .op = .eq,
            .rhs = .{ .column = from.column(try source.joinColumn(allocator, mapping.key_ptr.*)) },
        } });
    }
}

/// A condition on the rows of `scope`. `query` is only for the relationships that
/// it carries: see `resolveRelationship`.
pub fn translateExpr(
    allocator: std.mem.Allocator,
    query: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
    scope: *const Scope,
    expr: ndc_ir.Expression,
) Error!ast.SqlExpr {
    switch (expr) {
        .and_ => |list| {
            const out = try allocator.alloc(ast.SqlExpr, list.len);
            for (list, 0..) |child, i| out[i] = try translateExpr(allocator, query, schema_model, scope, child);
            return .{ .and_ = out };
        },
        .or_ => |list| {
            const out = try allocator.alloc(ast.SqlExpr, list.len);
            for (list, 0..) |child, i| out[i] = try translateExpr(allocator, query, schema_model, scope, child);
            return .{ .or_ = out };
        },
        .not_ => |child| {
            const inner = try allocator.create(ast.SqlExpr);
            inner.* = try translateExpr(allocator, query, schema_model, scope, child.*);
            return .{ .not_ = inner };
        },
        .ruled => |both| {
            const out = try allocator.alloc(ast.SqlExpr, 2);
            for ([_]*const ndc_ir.Expression{ both.rule, both.asked }, out) |child, *translated|
                translated.* = try translateExpr(allocator, query, schema_model, scope, child.*);
            return .{ .ruled = .{ .rule = &out[0], .asked = &out[1] } };
        },
        .binary_op => |b| {
            // Nothing equals null, and a filter that is never true is a mistake.
            if (b.value == .scalar and b.value.scalar == .null) return Error.UnsupportedComparisonValue;
            if (b.column.measured) |given| {
                switch (b.operator) {
                    .eq, .gt, .gte, .lt, .lte => {},
                    else => return Error.UnsupportedComparisonValue,
                }
                if (b.value != .scalar) return Error.UnsupportedComparisonValue;
                return .{ .compared = .{
                    .measured = try measuredColumn(allocator, schema_model, scope.collection, scope.column(b.column.name), given),
                    .op = b.operator,
                    .value = try columnValue(allocator, .{ .scalar_type = "Float", .nullable = true }, b.value.scalar),
                } };
            }
            // An aggregate's own condition names no column of the table.
            const stored: schema.ObjectField = if (scope.collection.len == 0)
                .{ .scalar_type = "", .nullable = true }
            else
                try columnNamed(schema_model, scope.collection, b.column.name);
            const read = if (b.column.cast_to.len == 0) stored else schema.castTo(stored, b.column.cast_to) orelse return Error.UnsupportedComparisonValue;
            const column: ast.ColumnRef = .{ .table_alias = scope.alias, .column = b.column.name, .read_as = b.column.cast_to, .cast = stored.cast };
            const rhs: ast.BinaryRhs = switch (schema.operand(read, b.operator) orelse return Error.UnsupportedComparisonValue) {
                .value => |field| if (b.value == .column)
                    .{ .column = try scope.other(schema_model, b.value.column) }
                else
                    .{ .value = try operandValue(allocator, field, b.value) },
                .within => |field| .{ .arguments = try distanceArguments(allocator, field, b.value) },
                .any_of => |field| list: {
                    if (!field.array and !schema.isGeoScalar(field.scalar_type)) {
                        var values = field;
                        values.array = true;
                        break :list .{ .value = try operandValue(allocator, values, b.value) };
                    }
                    // One array cannot hold arrays, or GeoJSON, so each is compared by itself.
                    if (b.value != .scalar or b.value.scalar != .array) return Error.UnsupportedComparisonValue;
                    const each = try allocator.alloc(ast.SqlExpr, b.value.scalar.array.items.len);
                    for (b.value.scalar.array.items, each) |item, *out| out.* = .{ .binary = .{
                        .column = column,
                        .op = if (b.operator == .in) .eq else .neq,
                        .rhs = .{ .value = try columnValue(allocator, field, item) },
                    } };
                    return if (b.operator == .in) .{ .or_ = each } else .{ .and_ = each };
                },
            };
            return .{ .binary = .{ .column = column, .op = b.operator, .rhs = rhs } };
        },
        .unary_op => |u| {
            if (u.operator == .holds) {
                const given = u.column.measured orelse return Error.UnsupportedComparisonValue;
                const field = try columnNamed(schema_model, scope.collection, u.column.name);
                for (field.filters) |filter| if (std.mem.eql(u8, filter.name, given.name))
                    return .{ .holds = try measure(allocator, scope.column(u.column.name), filter, given.value) };
                return Error.UnsupportedComparisonValue;
            }
            if (u.column.measured) |given| return .{ .compared = .{
                .measured = try measuredColumn(allocator, schema_model, scope.collection, scope.column(u.column.name), given),
                .value = null,
            } };
            return .{ .is_null = scope.column(u.column.name) };
        },
        .exists => |e| {
            var conjuncts: std.ArrayListUnmanaged(ast.SqlExpr) = .empty;
            const target = switch (e.in_collection) {
                .related => |r| blk: {
                    const rel = resolveRelationship(query, schema_model, scope.collection, r.relationship) orelse return Error.UnknownRelationship;
                    const target = try scope.inner(allocator, rel.target_collection);
                    try appendJoinConjuncts(allocator, schema_model, &conjuncts, rel, scope, &target);
                    break :blk target;
                },
                .unrelated => |u| try scope.inner(allocator, u.collection),
            };
            if (e.predicate) |pred| try conjuncts.append(allocator, try translateExpr(allocator, query, schema_model, &target, pred.*));

            const sub_select = try allocator.create(ast.Select);
            sub_select.* = .{
                .items = &.{},
                .from = try target.table(schema_model),
                .where = if (conjuncts.items.len > 0) .{ .and_ = try conjuncts.toOwnedSlice(allocator) } else null,
            };
            return .{ .exists = sub_select };
        },
        .aggregate => |a| {
            const rel = resolveRelationship(query, schema_model, scope.collection, a.relationship) orelse return Error.UnknownRelationship;
            const target = try scope.inner(allocator, rel.target_collection);
            var conjuncts: std.ArrayListUnmanaged(ast.SqlExpr) = .empty;
            try appendJoinConjuncts(allocator, schema_model, &conjuncts, rel, scope, &target);
            if (a.filter) |filter| try conjuncts.append(allocator, try translateExpr(allocator, query, schema_model, &target, filter.*));

            const arguments = try allocator.alloc(ast.ColumnRef, a.columns.len);
            for (a.columns, arguments) |column, *argument| {
                _ = columnNamed(schema_model, target.collection, column) catch return Error.InvalidAggregateColumn;
                argument.* = target.column(column);
            }
            const sub_select = try allocator.create(ast.Select);
            sub_select.* = .{
                .items = &.{},
                .from = try target.table(schema_model),
                .where = .{ .and_ = try conjuncts.toOwnedSlice(allocator) },
            };
            const aggregate = try allocator.create(ast.AggregateExists);
            aggregate.* = .{
                .function = @tagName(a.function),
                .distinct = a.distinct,
                .arguments = arguments,
                .select = sub_select,
                .condition = try translateExpr(allocator, query, schema_model, &.{ .collection = "", .alias = ast.aggregate_alias, .outer = scope, .depth = scope.depth + 1 }, a.condition.*),
            };
            return .{ .aggregate_exists = aggregate };
        },
    }
}

fn translateOrderBy(allocator: std.mem.Allocator, scope: *const Scope, query: *const ndc_ir.Query, model: *const schema.SchemaModel) Error![]const ast.OrderByItem {
    const out = try allocator.alloc(ast.OrderByItem, query.order_by.len);
    for (query.order_by, 0..) |element, i| {
        if (element.target.path.len >= 64 or
            (element.path_predicates.len != 0 and element.path_predicates.len != element.target.path.len) or
            (element.aggregate != null and element.target.path.len == 0) or
            (element.aggregate_limit != null and element.aggregate == null) or
            (element.distinct and element.aggregate != .column_count))
            return Error.InvalidOrderPath;
        out[i] = .{
            .value = try translateOrderValue(allocator, query, model, element, scope, 0),
            .direction = switch (element.direction) {
                .asc => .asc,
                .desc => .desc,
                .asc_nulls_first => .asc_nulls_first,
                .asc_nulls_last => .asc_nulls_last,
                .desc_nulls_first => .desc_nulls_first,
                .desc_nulls_last => .desc_nulls_last,
            },
        };
    }
    return out;
}

fn translateOrderValue(
    allocator: std.mem.Allocator,
    query: *const ndc_ir.Query,
    model: *const schema.SchemaModel,
    element: ndc_ir.OrderByElement,
    scope: *const Scope,
    depth: usize,
) Error!ast.OrderValue {
    if (depth == element.target.path.len) {
        const column = scope.column(element.target.name);
        if (element.target.measured) |given| {
            if (element.aggregate != null) return Error.InvalidOrderPath;
            return .{ .measured = try measuredColumn(allocator, model, scope.collection, column, given) };
        }
        if (element.aggregate == .count) return .{ .aggregate = .{ .function = .count, .column = null } };
        if (depth > 0) {
            const info = columnNamed(model, scope.collection, element.target.name) catch return Error.InvalidOrderColumn;
            if (element.aggregate) |function| {
                if (!info.supportsAggregateOrder(function)) return Error.InvalidOrderColumn;
                return .{ .aggregate = .{ .function = function, .column = column, .distinct = element.distinct } };
            }
        }
        return .{ .column = column };
    }

    const name = element.target.path[depth];
    const rel = resolveRelationship(query, model, scope.collection, name) orelse return Error.UnknownRelationship;
    const is_aggregate_target = element.aggregate != null and depth + 1 == element.target.path.len;
    const expected: @TypeOf(rel.relationship_type) = if (is_aggregate_target) .array else .object;
    if (rel.relationship_type != expected or rel.column_mapping.count() == 0)
        return Error.InvalidOrderPath;
    const target = try scope.inner(allocator, rel.target_collection);
    var conjuncts: std.ArrayListUnmanaged(ast.SqlExpr) = .empty;
    try appendJoinConjuncts(allocator, model, &conjuncts, rel, scope, &target);
    if (element.path_predicates.len != 0) {
        if (element.path_predicates[depth]) |predicate| {
            try conjuncts.append(allocator, try translateExpr(allocator, query, model, &target, predicate));
        }
    }
    const related = try allocator.create(ast.RelatedOrder);
    related.* = .{
        .from = try target.table(model),
        .where = .{ .and_ = try conjuncts.toOwnedSlice(allocator) },
        .value = try translateOrderValue(allocator, query, model, element, &target, depth + 1),
        .aggregate_limit = if (is_aggregate_target) element.aggregate_limit else null,
    };
    return .{ .related = related };
}

/// Resolves a relationship by name, preferring `query.relationships` (populated
/// by every producer -- graphql_parser, query_builder, and the NDC-JSON
/// producer -- to mirror NDC's wire-level `collection_relationships`) and
/// falling back to the schema's own derived relationships. Honoring
/// `query.relationships` first is what makes `query_builder.selectRelationship`'s
/// "caller supplies the Relationship" contract real rather than illusory (see
/// docs/decisions/0007-sql-gen-honors-query-relationships.md).
///
/// `query.relationships` is only consulted when `current_collection` still
/// matches `query.collection` -- i.e. at the top of the expression/field tree.
/// Once `exists` changes context to a different collection partway through a
/// tree, further relationship lookups (nested exists inside an exists
/// predicate) resolve from the schema only, since `query.relationships` is
/// scoped to fields selected directly on `query`, not to an arbitrary
/// collection an expression happens to be evaluated against.
fn resolveRelationship(query: *const ndc_ir.Query, schema_model: *const schema.SchemaModel, current_collection: []const u8, name: []const u8) ?ndc_ir.Relationship {
    if (std.mem.eql(u8, current_collection, query.collection)) {
        if (query.relationships.get(name)) |rel| return rel;
    }
    const collection_relationships = schema_model.relationships.get(current_collection) orelse return null;
    return collection_relationships.get(name);
}

/// Finds or creates a display-independent column selection for an aggregate
/// that needs a raw column value (`column_count`/`single_column`), returning
/// whatever alias it's available under in `items`. Reuses an existing display
/// field's alias if one already selects the same column (no point adding a
/// duplicate); otherwise appends a new item under an available alias and
/// flags `added_extra.*` so the caller knows to re-project 'rows' down to only
/// the originally-requested aliases (see docs/decisions/0008-aggregate-rendering.md).
fn ensureColumnAvailable(
    items: *std.ArrayListUnmanaged(ast.SelectItem),
    allocator: std.mem.Allocator,
    scope: *const Scope,
    column_name: []const u8,
    added_extra: *bool,
) Error![]const u8 {
    for (items.items) |item| {
        switch (item) {
            .column => |c| if (c.measured == null and !c.stringify and !c.geojson and c.path.len == 0 and std.mem.eql(u8, c.column.column, column_name)) return c.alias,
            .relationship, .call => {},
        }
    }
    var support_alias = column_name;
    var next_suffix: usize = 0;
    while (true) {
        for (items.items) |item| {
            const existing = switch (item) {
                .column => |column| column.alias,
                .relationship => |relationship| relationship.alias,
                .call => |call| call.alias,
            };
            if (std.mem.eql(u8, existing, support_alias)) break;
        } else break;
        support_alias = try std.fmt.allocPrint(allocator, "_aggregate_{d}", .{next_suffix});
        next_suffix += 1;
    }
    try items.append(allocator, .{ .column = .{
        .column = scope.column(column_name),
        .alias = support_alias,
    } });
    added_extra.* = true;
    return support_alias;
}

/// Translates an ndc_ir.Query into a SQL AST, resolving collection/relationship
/// names against the given SchemaModel. Pure function: no I/O, no allocation
/// lifetime beyond what `allocator` owns (an arena is expected — see
/// docs/architecture.md's arena-per-request convention).
pub fn translate(allocator: std.mem.Allocator, query: *const ndc_ir.Query, schema_model: *const schema.SchemaModel) Error!*const ast.RowSetQuery {
    const rows = try translateRows(allocator, query, schema_model, &.{ .collection = query.collection, .alias = query.collection });
    if (!query.over_written_rows) return rows;
    var select = try allocator.create(ast.Select);
    select.* = rows.select.*;
    select.from.written = true;
    const out = try allocator.create(ast.RowSetQuery);
    out.* = rows.*;
    out.select = select;
    return out;
}

fn translateRows(allocator: std.mem.Allocator, query: *const ndc_ir.Query, schema_model: *const schema.SchemaModel, scope: *const Scope) Error!*const ast.RowSetQuery {
    const collection = schema_model.collections.get(query.collection) orelse return Error.UnknownCollection;

    const object = schema_model.object_types.get(collection.object_type) orelse schema.ObjectType{};
    var items = try std.ArrayListUnmanaged(ast.SelectItem).initCapacity(allocator, query.fields.count());
    var field_it = query.fields.iterator();
    while (field_it.next()) |entry| {
        const field_alias = entry.key_ptr.*;
        switch (entry.value_ptr.*) {
            .column => |c| {
                if (c.measured) |given| {
                    const column = scope.column(c.column);
                    try items.append(allocator, .{ .column = .{
                        .column = column,
                        .measured = try measuredColumn(allocator, schema_model, query.collection, column, given),
                        .alias = field_alias,
                    } });
                    continue;
                }
                if (c.path.len != 0) if (object.fields.get(c.column)) |field| {
                    if (field.array or !schema.isJsonScalar(field.scalar_type)) return Error.UnsupportedJsonPath;
                };
                try items.append(allocator, .{ .column = .{
                    .path = c.path,
                    .column = scope.column(c.column),
                    .alias = field_alias,
                    .stringify = if (object.fields.get(c.column)) |field| field.isExactDecimal() else false,
                    .geojson = if (object.fields.get(c.column)) |field| (schema.isGeoScalar(field.scalar_type) and !field.array) else false,
                    .shape = c.shape,
                    .array = if (object.fields.get(c.column)) |field| field.array else false,
                } });
            },
            .relationship => |r| {
                const rel = resolveRelationship(query, schema_model, query.collection, r.relationship) orelse return Error.UnknownRelationship;

                const target = try scope.inner(allocator, r.query.collection);
                const nested_rsq = try translateRows(allocator, r.query, schema_model, &target);

                // Fold the FK join condition into the nested select's WHERE, ANDed
                // with whatever predicate the nested query already carries.
                var join_conjuncts: std.ArrayListUnmanaged(ast.SqlExpr) = .empty;
                try appendJoinConjuncts(allocator, schema_model, &join_conjuncts, rel, scope, &target);
                if (nested_rsq.select.where) |existing| try join_conjuncts.append(allocator, existing);

                var joined_select = nested_rsq.select.*;
                joined_select.where = .{ .and_ = try join_conjuncts.toOwnedSlice(allocator) };
                const joined_select_ptr = try allocator.create(ast.Select);
                joined_select_ptr.* = joined_select;

                var joined_rsq = nested_rsq.*;
                joined_rsq.select = joined_select_ptr;
                const joined_rsq_ptr = try allocator.create(ast.RowSetQuery);
                joined_rsq_ptr.* = joined_rsq;

                try items.append(allocator, .{ .relationship = .{
                    .alias = field_alias,
                    .subquery = joined_rsq_ptr,
                    .single_row = rel.relationship_type == .object,
                } });
            },
            .computed => |computed| {
                const row = scope.column(ast.row_column);
                const nested = computed.query orelse {
                    try items.append(allocator, .{ .call = .{
                        .schema = computed.call.schema,
                        .name = computed.call.name,
                        .row = row,
                        .arguments = try functionArguments(allocator, computed.call),
                        .alias = field_alias,
                        .stringify = std.mem.eql(u8, computed.scalar_type, "numeric"),
                    } });
                    continue;
                };
                const target = try scope.inner(allocator, nested.collection);
                const nested_rsq = try translateRows(allocator, nested, schema_model, &target);
                const select = try allocator.create(ast.Select);
                select.* = nested_rsq.select.*;
                select.from = try target.table(schema_model);
                select.from.schema = computed.call.schema;
                select.from.table = computed.call.name;
                select.from.function = try functionArguments(allocator, computed.call);
                select.from.function_row = row;
                const joined = try allocator.create(ast.RowSetQuery);
                joined.* = nested_rsq.*;
                joined.select = select;
                try items.append(allocator, .{ .relationship = .{
                    .alias = field_alias,
                    .subquery = joined,
                    .single_row = false,
                } });
            },
        }
    }

    // Snapshot the display-field aliases (both column and relationship items)
    // before the aggregate loop below might append aggregate-support-only
    // columns -- these are exactly the aliases 'rows' should expose if a
    // re-projection turns out to be needed.
    const display_aliases = try allocator.alloc([]const u8, items.items.len);
    for (items.items, display_aliases) |item, *out| {
        out.* = switch (item) {
            .column => |c| c.alias,
            .relationship => |r| r.alias,
            .call => |c| c.alias,
        };
    }

    var aggregate_items: std.ArrayListUnmanaged(ast.AggregateItem) = .empty;
    var added_extra_column = false;
    var agg_it = query.aggregates.iterator();
    while (agg_it.next()) |entry| {
        const agg_alias = entry.key_ptr.*;
        switch (entry.value_ptr.*) {
            .star_count => try aggregate_items.append(allocator, .{ .alias = agg_alias, .expr = .star_count }),
            .column_count => |cc| {
                const col_alias = try ensureColumnAvailable(&items, allocator, scope, cc.column, &added_extra_column);
                try aggregate_items.append(allocator, .{ .alias = agg_alias, .expr = .{ .column_count = .{ .column_alias = col_alias, .distinct = cc.distinct } } });
            },
            .composite_count => |cc| {
                if (cc.columns.len < 2) return Error.InvalidCompositeCount;
                const aliases = try allocator.alloc([]const u8, cc.columns.len);
                for (cc.columns, aliases) |column, *column_alias| {
                    column_alias.* = try ensureColumnAvailable(&items, allocator, scope, column, &added_extra_column);
                }
                try aggregate_items.append(allocator, .{ .alias = agg_alias, .expr = .{ .composite_count = .{ .column_aliases = aliases, .distinct = cc.distinct } } });
            },
            .single_column => |sc| {
                const scalar = if (schema_model.object_types.contains(collection.object_type)) blk: {
                    const field = object.fields.get(sc.column) orelse return Error.InvalidAggregateColumn;
                    break :blk field.aggregateResultScalar(sc.function) orelse return Error.InvalidAggregateColumn;
                } else "";
                const col_alias = try ensureColumnAvailable(&items, allocator, scope, sc.column, &added_extra_column);
                try aggregate_items.append(allocator, .{
                    .alias = agg_alias,
                    .stringify = std.mem.eql(u8, scalar, "numeric"),
                    .array = if (object.fields.get(sc.column)) |field| field.aggregateResultIsArray(sc.function) else false,
                    .expr = .{ .single_column = .{ .column_alias = col_alias, .function = sc.function } },
                });
            },
        }
    }

    const where = if (query.predicate) |predicate| try translateExpr(allocator, query, schema_model, scope, predicate) else null;
    const order_by = try translateOrderBy(allocator, scope, query, schema_model);
    if (!query.distinctOrderMatches()) return Error.InvalidDistinctOrder;
    const distinct_on = try allocator.alloc(ast.ColumnRef, query.distinct_on.len);
    if (distinct_on.len > 0) {
        for (query.distinct_on, distinct_on) |column, *ref| {
            if (!object.fields.contains(column)) return Error.InvalidDistinctColumn;
            ref.* = scope.column(column);
        }
    }

    if (collection.logical and query.function == null) return Error.UnknownCollection;
    var from = try scope.table(schema_model);
    if (query.function) |call| {
        from.schema = call.schema;
        from.table = call.name;
        from.function = try functionArguments(allocator, call);
        from.template = call.template;
    }
    const select = try allocator.create(ast.Select);
    select.* = .{
        .items = try items.toOwnedSlice(allocator),
        .from = from,
        .where = where,
        .order_by = order_by,
        .distinct_on = distinct_on,
        .limit = query.limit,
        .with_ties = query.with_ties,
        .offset = query.offset,
    };

    const rsq = try allocator.create(ast.RowSetQuery);
    rsq.* = .{
        .aggregate_window = if (query.aggregate_window) |window| .{ .limit = window.limit } else null,
        .select = select,
        .row_field_aliases = if (added_extra_column) display_aliases else null,
        .include_empty_rows = query.include_empty_rows,
        .aggregates = try aggregate_items.toOwnedSlice(allocator),
    };
    return rsq;
}

test "translates a scalar-only query against a schema fixture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });

    var query = ndc_ir.Query{ .collection = "album" };
    try query.fields.put(allocator, "AlbumId", .{ .column = .{ .column = "AlbumId" } });

    const rsq = try translate(allocator, &query, &schema_model);

    try std.testing.expectEqualStrings("album", rsq.select.from.table);
    try std.testing.expectEqual(@as(usize, 1), rsq.select.items.len);
    try std.testing.expectEqualStrings("AlbumId", rsq.select.items[0].column.alias);
    try std.testing.expect(rsq.row_field_aliases == null);
    try std.testing.expectEqual(@as(usize, 0), rsq.aggregates.len);
}

test "translates a predicate, order_by, limit and offset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });

    var album: schema.ObjectType = .{};
    try album.fields.put(allocator, "ArtistId", .{ .scalar_type = "Int", .nullable = false });
    try schema_model.object_types.put(allocator, "album", album);

    var query = ndc_ir.Query{ .collection = "album" };
    query.predicate = .{ .binary_op = .{
        .column = .{ .name = "ArtistId" },
        .operator = .eq,
        .value = .{ .scalar = .{ .integer = 1 } },
    } };
    query.order_by = try allocator.dupe(ndc_ir.OrderByElement, &.{
        .{ .target = .{ .name = "Title" }, .direction = .asc },
    });
    query.limit = 10;
    query.offset = 5;

    const rsq = try translate(allocator, &query, &schema_model);

    try std.testing.expect(rsq.select.where != null);
    try std.testing.expectEqual(ndc_ir.BinaryOperator.eq, rsq.select.where.?.binary.op);
    try std.testing.expectEqual(@as(usize, 1), rsq.select.order_by.len);
    try std.testing.expectEqual(@as(?u32, 10), rsq.select.limit);
    try std.testing.expectEqual(@as(?u32, 5), rsq.select.offset);
}

test "translates a nested object relationship, folding the FK join into the nested WHERE" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });
    try schema_model.collections.put(allocator, "artist", .{ .db_schema = "public", .db_table = "artist", .object_type = "artist" });

    var rel = ndc_ir.Relationship{ .target_collection = "artist", .relationship_type = .object };
    try rel.column_mapping.put(allocator, "artist_id", "artist_id");
    var album_relationships = ndc_ir.RelationshipMap{};
    try album_relationships.put(allocator, "artist", rel);
    try schema_model.relationships.put(allocator, "album", album_relationships);

    var nested_query = try allocator.create(ndc_ir.Query);
    nested_query.* = ndc_ir.Query{ .collection = "artist" };
    try nested_query.fields.put(allocator, "Name", .{ .column = .{ .column = "Name" } });

    var query = ndc_ir.Query{ .collection = "album" };
    try query.fields.put(allocator, "Artist", .{ .relationship = .{ .relationship = "artist", .query = nested_query } });

    const rsq = try translate(allocator, &query, &schema_model);

    try std.testing.expectEqual(@as(usize, 1), rsq.select.items.len);
    const rel_item = rsq.select.items[0].relationship;
    try std.testing.expectEqualStrings("Artist", rel_item.alias);
    try std.testing.expect(rel_item.single_row);
    try std.testing.expectEqualStrings("artist", rel_item.subquery.select.from.table);
    try std.testing.expect(rel_item.subquery.select.where != null);
    try std.testing.expectEqual(@as(usize, 1), rel_item.subquery.select.where.?.and_.len);
    const join_expr = rel_item.subquery.select.where.?.and_[0].binary;
    try std.testing.expectEqualStrings("artist_id", join_expr.column.column);
    try std.testing.expectEqualStrings("artist_id", join_expr.rhs.column.column);
    try std.testing.expectEqualStrings("album", join_expr.rhs.column.table_alias);
}

test "query.relationships takes precedence over the schema's own derived relationships (docs/decisions/0007)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });
    try schema_model.collections.put(allocator, "artist", .{ .db_schema = "public", .db_table = "artist", .object_type = "artist" });
    // Deliberately no schema_model.relationships entry for "album" at all --
    // this relationship exists only because the query carries it.

    var nested_query = try allocator.create(ndc_ir.Query);
    nested_query.* = ndc_ir.Query{ .collection = "artist" };
    try nested_query.fields.put(allocator, "Name", .{ .column = .{ .column = "Name" } });

    var query = ndc_ir.Query{ .collection = "album" };
    try query.fields.put(allocator, "Artist", .{ .relationship = .{ .relationship = "artist", .query = nested_query } });

    var caller_supplied_rel = ndc_ir.Relationship{ .target_collection = "artist", .relationship_type = .object };
    try caller_supplied_rel.column_mapping.put(allocator, "artist_id", "artist_id");
    try query.relationships.put(allocator, "artist", caller_supplied_rel);

    const rsq = try translate(allocator, &query, &schema_model);

    try std.testing.expectEqual(@as(usize, 1), rsq.select.items.len);
    try std.testing.expectEqualStrings("artist", rsq.select.items[0].relationship.subquery.select.from.table);
}

test "translates exists(related: ...) into a joined EXISTS subquery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });
    try schema_model.collections.put(allocator, "artist", .{ .db_schema = "public", .db_table = "artist", .object_type = "artist" });

    var artist: schema.ObjectType = .{};
    try artist.fields.put(allocator, "name", .{ .scalar_type = "String", .nullable = true });
    try schema_model.object_types.put(allocator, "artist", artist);

    var rel = ndc_ir.Relationship{ .target_collection = "artist", .relationship_type = .object };
    try rel.column_mapping.put(allocator, "artist_id", "artist_id");
    var album_relationships = ndc_ir.RelationshipMap{};
    try album_relationships.put(allocator, "artist", rel);
    try schema_model.relationships.put(allocator, "album", album_relationships);

    const inner_predicate = try allocator.create(ndc_ir.Expression);
    inner_predicate.* = .{ .binary_op = .{
        .column = .{ .name = "name" },
        .operator = .eq,
        .value = .{ .scalar = .{ .string = "AC/DC" } },
    } };

    var query = ndc_ir.Query{ .collection = "album" };
    query.predicate = .{ .exists = .{
        .in_collection = .{ .related = .{ .relationship = "artist" } },
        .predicate = inner_predicate,
    } };

    const rsq = try translate(allocator, &query, &schema_model);

    try std.testing.expect(rsq.select.where != null);
    const exists_select = rsq.select.where.?.exists;
    try std.testing.expectEqualStrings("artist", exists_select.from.table);
    try std.testing.expectEqual(@as(usize, 2), exists_select.where.?.and_.len);

    const join_expr = exists_select.where.?.and_[0].binary;
    try std.testing.expectEqualStrings("artist_id", join_expr.column.column);
    try std.testing.expectEqualStrings("__pg_gql_1", join_expr.column.table_alias);
    try std.testing.expectEqualStrings("artist_id", join_expr.rhs.column.column);
    try std.testing.expectEqualStrings("album", join_expr.rhs.column.table_alias);

    const name_expr = exists_select.where.?.and_[1].binary;
    try std.testing.expectEqualStrings("name", name_expr.column.column);
    try std.testing.expectEqualStrings("AC/DC", name_expr.rhs.value.text);
}

test "a condition that could match too much or never is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var model = schema.SchemaModel{};
    var album: schema.ObjectType = .{};
    try album.fields.put(allocator, "id", .{ .scalar_type = "Int", .nullable = false });
    try model.object_types.put(allocator, "album", album);
    try model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });
    var relationships = ndc_ir.RelationshipMap{};
    try relationships.put(allocator, "itself", .{ .target_collection = "album", .relationship_type = .object });
    try model.relationships.put(allocator, "album", relationships);

    const equals = struct {
        fn call(column: []const u8, value: std.json.Value) ndc_ir.Expression {
            return .{ .binary_op = .{ .column = .{ .name = column }, .operator = .eq, .value = .{ .scalar = value } } };
        }
    }.call;
    // The owner's rows, of an owner that nobody has filled in.
    var owner: ndc_ir.Expression = equals("id", .null);
    owner.binary_op.value = .{ .session = .{ .variable = .{ .name = "x-hasura-user-id", .scalar = "Int" } } };
    const query: ndc_ir.Query = .{ .collection = "album" };
    for ([_]struct { ndc_ir.Expression, Error }{
        .{ equals("id", .null), Error.UnsupportedComparisonValue },
        .{ equals("typo", .{ .integer = 1 }), Error.UnsupportedComparisonValue },
        .{ owner, Error.UnsupportedComparisonValue },
        // It has no columns to join on.
        .{ .{ .exists = .{ .in_collection = .{ .related = .{ .relationship = "itself" } }, .predicate = null } }, Error.UnknownRelationship },
    }) |case| try std.testing.expectError(case[1], translateExpr(allocator, &query, &model, &.{ .collection = "album", .alias = "album" }, case[0]));
}

test "what a session holds for a spatial operator is the text of GeoJSON and of numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const field: schema.ObjectField = .{ .scalar_type = "geography", .nullable = true };
    const point = "{\"type\":\"Point\",\"coordinates\":[1,2]}";
    for ([_][]const u8{
        "{\"distance\":5,\"from\":" ++ point ++ ",\"use_spheroid\":false}",
        "{\"distance\":\"5\",\"from\":\"{\\\"type\\\":\\\"Point\\\",\\\"coordinates\\\":[1,2]}\",\"use_spheroid\":\"f\"}",
    }) |text| {
        const given = try std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{});
        const arguments = try distanceArguments(allocator, field, .{ .scalar = given });
        try std.testing.expectEqualStrings(point, arguments[0].geo.inner.text);
        try std.testing.expectEqualStrings("5", arguments[1].text);
        try std.testing.expectEqualStrings("f", arguments[2].text);
    }
    for ([_][]const u8{ "{\"distance\":true,\"from\":" ++ point ++ "}", "{\"distance\":5,\"from\":null}", "{\"distance\":5,\"from\":[1,2]}" }) |text| {
        const given = try std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{});
        try std.testing.expectError(Error.UnsupportedComparisonValue, distanceArguments(allocator, field, .{ .scalar = given }));
    }
}

test "translates exists(unrelated: ...) with no join conjuncts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });
    try schema_model.collections.put(allocator, "promotion", .{ .db_schema = "public", .db_table = "promotion", .object_type = "promotion" });

    var query = ndc_ir.Query{ .collection = "album" };
    query.predicate = .{ .exists = .{
        .in_collection = .{ .unrelated = .{ .collection = "promotion" } },
        .predicate = null,
    } };

    const rsq = try translate(allocator, &query, &schema_model);

    const exists_select = rsq.select.where.?.exists;
    try std.testing.expectEqualStrings("promotion", exists_select.from.table);
    try std.testing.expect(exists_select.where == null);
}

test "translates aggregates that only reference already-selected display columns (no reprojection needed)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });

    var query = ndc_ir.Query{ .collection = "album" };
    try query.fields.put(allocator, "AlbumId", .{ .column = .{ .column = "AlbumId" } });
    try query.aggregates.put(allocator, "count", .star_count);
    try query.aggregates.put(allocator, "max_id", .{ .single_column = .{ .column = "AlbumId", .function = .max } });

    const rsq = try translate(allocator, &query, &schema_model);

    try std.testing.expectEqual(@as(usize, 1), rsq.select.items.len); // AlbumId reused, not duplicated
    try std.testing.expect(rsq.row_field_aliases == null); // no extra column added
    try std.testing.expectEqual(@as(usize, 2), rsq.aggregates.len);
    try std.testing.expectEqual(ast.AggregateExpr.star_count, rsq.aggregates[0].expr);
    try std.testing.expectEqualStrings("AlbumId", rsq.aggregates[1].expr.single_column.column_alias);
    try std.testing.expectEqual(ast.AggregateFunction.max, rsq.aggregates[1].expr.single_column.function);
}

test "translates an aggregate referencing a column not otherwise selected, triggering reprojection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });

    var query = ndc_ir.Query{ .collection = "album" };
    try query.fields.put(allocator, "Title", .{ .column = .{ .column = "Title" } });
    try query.aggregates.put(allocator, "max_id", .{ .single_column = .{ .column = "AlbumId", .function = .max } });

    const rsq = try translate(allocator, &query, &schema_model);

    // AlbumId was added to items to support the aggregate, alongside the
    // originally-requested Title.
    try std.testing.expectEqual(@as(usize, 2), rsq.select.items.len);
    try std.testing.expectEqualStrings("Title", rsq.select.items[0].column.alias);
    try std.testing.expectEqualStrings("AlbumId", rsq.select.items[1].column.alias);

    // row_field_aliases is set to exactly the original display aliases (Title only).
    try std.testing.expect(rsq.row_field_aliases != null);
    try std.testing.expectEqual(@as(usize, 1), rsq.row_field_aliases.?.len);
    try std.testing.expectEqualStrings("Title", rsq.row_field_aliases.?[0]);
}

test "a pure-aggregate query (no display fields) sets row_field_aliases to an empty, non-null slice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });

    var query = ndc_ir.Query{ .collection = "album" };
    try query.aggregates.put(allocator, "count", .{ .column_count = .{ .column = "AlbumId", .distinct = false } });

    const rsq = try translate(allocator, &query, &schema_model);

    try std.testing.expectEqual(@as(usize, 1), rsq.select.items.len); // just the aggregate-support column
    try std.testing.expect(rsq.row_field_aliases != null);
    try std.testing.expectEqual(@as(usize, 0), rsq.row_field_aliases.?.len);
    try std.testing.expect(!rsq.aggregates[0].expr.column_count.distinct);
}

test "rejects a query against an unknown collection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = schema.SchemaModel{};
    const query = ndc_ir.Query{ .collection = "nonexistent" };

    try std.testing.expectError(Error.UnknownCollection, translate(allocator, &query, &schema_model));
}

test "an aggregate counts the column, not the part of it a node shows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });
    var query = ndc_ir.Query{ .collection = "album" };
    try query.fields.put(allocator, "city", .{ .column = .{ .column = "Data", .path = &.{"city"} } });
    try query.aggregates.put(allocator, "count", .{ .column_count = .{ .column = "Data", .distinct = false } });

    const rsq = try translate(allocator, &query, &schema_model);
    try std.testing.expectEqualStrings("Data", rsq.aggregates[0].expr.column_count.column_alias);
}
