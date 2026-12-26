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
    UnsupportedTextPattern,
} || std.mem.Allocator.Error;

fn toSqlValue(value: std.json.Value) Error!ast.Value {
    return switch (value) {
        .null => .null_,
        .bool => |b| .{ .boolean = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .string, .number_string => |s| .{ .text = s },
        .array, .object => Error.UnsupportedComparisonValue,
    };
}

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
    const json = schema.isJsonScalar(field.scalar_type);
    if (schema.isGeoScalar(field.scalar_type)) {
        // GeoJSON, which no array of them has here.
        if (field.array or value != .object) return Error.UnsupportedComparisonValue;
        return geoValue(allocator, field.scalar_type, .{ .text = (try jsonbValue(allocator, value)).text });
    }
    if (!field.array) {
        if (json) return jsonbValue(allocator, value);
        // A list for a type that is not built in is its text, as a `vector` is written.
        if (value == .array and schema.isEnumScalar(field.scalar_type)) return jsonbValue(allocator, value);
        return toSqlValue(value);
    }
    if (value != .array) return Error.UnsupportedComparisonValue;
    const elements = try allocator.alloc(?[]const u8, value.array.items.len);
    for (value.array.items, elements) |item, *element| {
        element.* = switch (item) {
            .null => null,
            else => if (json) try std.json.Stringify.valueAlloc(allocator, item, .{}) else switch (item) {
                .string, .number_string => |text| text,
                .bool => |flag| if (flag) "t" else "f",
                .integer => |number| try std.fmt.allocPrint(allocator, "{d}", .{number}),
                .float => |number| try std.fmt.allocPrint(allocator, "{d}", .{number}),
                else => return Error.UnsupportedComparisonValue,
            },
        };
    }
    return .{ .text = try pg_array.encodeLiteral(allocator, elements) };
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

/// Serialize a JSONB bind parameter. PostgreSQL infers its type from the
/// assigned or compared column. GraphQL null maps to SQL NULL.
pub fn jsonbValue(allocator: std.mem.Allocator, value: std.json.Value) Error!ast.Value {
    if (value == .null) return .null_;
    return .{ .text = try std.json.Stringify.valueAlloc(allocator, value, .{}) };
}

fn toBinaryOp(op: ndc_ir.BinaryOperator) ast.BinaryOp {
    return switch (op) {
        .eq => .eq,
        .neq => .neq,
        .gt => .gt,
        .gte => .gte,
        .lt => .lt,
        .lte => .lte,
        .like => .like,
        .nlike => .nlike,
        .ilike => .ilike,
        .nilike => .nilike,
        .regex => .regex,
        .nregex => .nregex,
        .iregex => .iregex,
        .niregex => .niregex,
        .similar => .similar,
        .nsimilar => .nsimilar,
        .contains => .contains,
        .contained_in => .contained_in,
        .has_key => .has_key,
        .has_keys_any => .has_keys_any,
        .has_keys_all => .has_keys_all,
        .jsonb_path_exists => .jsonb_path_exists,
        .jsonb_path_match => .jsonb_path_match,
        .ancestor => .ancestor,
        .ancestor_any => .ancestor_any,
        .descendant => .descendant,
        .descendant_any => .descendant_any,
        .matches => .matches,
        .matches_any => .matches_any,
        .matches_fulltext => .matches_fulltext,
        .st_contains => .st_contains,
        .st_crosses => .st_crosses,
        .st_equals => .st_equals,
        .st_intersects => .st_intersects,
        .st_overlaps => .st_overlaps,
        .st_touches => .st_touches,
        .st_within => .st_within,
        .st_d_within => .st_d_within,
        .st_3d_d_within => .st_3d_d_within,
        .st_3d_intersects => .st_3d_intersects,
        .in, .nin => unreachable, // Lowered as membership expressions.
    };
}

fn nestedAlias(collection: []const u8, outer_alias: []const u8) []const u8 {
    if (!std.mem.eql(u8, collection, outer_alias)) return collection;
    return if (std.mem.eql(u8, outer_alias, "pg_gql_nested")) "pg_gql_nested_2" else "pg_gql_nested";
}

/// Appends the FK-equality conjuncts joining `source_alias` (the collection
/// already being queried) to `target_alias` (the collection a relationship or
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
    source_collection: []const u8,
    source_alias: []const u8,
    target_alias: []const u8,
) Error!void {
    const source = schema_model.collections.get(source_collection) orelse return Error.UnknownCollection;
    const target = schema_model.collections.get(rel.target_collection) orelse return Error.UnknownCollection;
    var mapping_it = rel.column_mapping.iterator();
    while (mapping_it.next()) |mapping| {
        try out.append(allocator, .{ .binary = .{
            .column = .{ .table_alias = target_alias, .column = try target.joinColumn(allocator, mapping.value_ptr.*) },
            .op = .eq,
            .rhs = .{ .column = .{ .table_alias = source_alias, .column = try source.joinColumn(allocator, mapping.key_ptr.*) } },
        } });
    }
}

/// A predicate over `collection` read as `alias`.
pub fn condition(
    allocator: std.mem.Allocator,
    query: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
    collection: []const u8,
    alias: []const u8,
    expr: ndc_ir.Expression,
) Error!ast.SqlExpr {
    return translateExpr(allocator, query, schema_model, collection, alias, expr);
}

/// `query`/`schema_model` are threaded through purely to resolve relationship
/// names inside `exists(related: ...)`; `current_collection` is the collection
/// `alias` refers to, which only equals `query.collection` at the top of the
/// tree -- see `resolveRelationship`'s doc comment for why that distinction
/// matters once `exists` changes collection context partway through a tree.
pub fn translateExpr(
    allocator: std.mem.Allocator,
    query: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
    current_collection: []const u8,
    alias: []const u8,
    expr: ndc_ir.Expression,
) Error!ast.SqlExpr {
    switch (expr) {
        .and_ => |list| {
            const out = try allocator.alloc(ast.SqlExpr, list.len);
            for (list, 0..) |child, i| out[i] = try translateExpr(allocator, query, schema_model, current_collection, alias, child);
            return .{ .and_ = out };
        },
        .or_ => |list| {
            const out = try allocator.alloc(ast.SqlExpr, list.len);
            for (list, 0..) |child, i| out[i] = try translateExpr(allocator, query, schema_model, current_collection, alias, child);
            return .{ .or_ = out };
        },
        .not_ => |child| {
            const inner = try allocator.create(ast.SqlExpr);
            inner.* = try translateExpr(allocator, query, schema_model, current_collection, alias, child.*);
            return .{ .not_ = inner };
        },
        .ruled => |both| {
            const out = try allocator.alloc(ast.SqlExpr, 2);
            for ([_]*const ndc_ir.Expression{ both.rule, both.asked }, out) |child, *translated|
                translated.* = try translateExpr(allocator, query, schema_model, current_collection, alias, child.*);
            return .{ .ruled = .{ .rule = &out[0], .asked = &out[1] } };
        },
        .binary_op => |b| {
            if (b.column.measured) |given| {
                switch (b.operator) {
                    .eq, .gt, .gte, .lt, .lte => {},
                    else => return Error.UnsupportedComparisonValue,
                }
                if (b.value != .scalar) return Error.UnsupportedComparisonValue;
                return .{ .compared = .{
                    .measured = try measuredColumn(allocator, schema_model, current_collection, .{ .table_alias = alias, .column = b.column.name }, given),
                    .op = toBinaryOp(b.operator),
                    .value = try columnValue(allocator, .{ .scalar_type = "Float", .nullable = true }, b.value.scalar),
                } };
            }
            var column = ast.ColumnRef{ .table_alias = alias, .column = b.column.name, .as_text = b.column.as_text, .as_type = b.column.cast_to };
            const stored: schema.ObjectField = blk: {
                const unknown: schema.ObjectField = .{ .scalar_type = "", .nullable = true };
                const collection = schema_model.collections.get(current_collection) orelse break :blk unknown;
                const object = schema_model.object_types.get(collection.object_type) orelse break :blk unknown;
                break :blk object.fields.get(b.column.name) orelse unknown;
            };
            const stored_type = stored.scalar_type;
            column.cast = stored.cast;
            if (b.column.as_text and !std.mem.eql(u8, stored_type, "jsonb")) return Error.UnsupportedComparisonValue;
            if (b.column.cast_to.len != 0 and (!schema.isGeoScalar(stored_type) or std.mem.eql(u8, stored_type, b.column.cast_to) or stored.array))
                return Error.UnsupportedComparisonValue;
            const scalar_type: []const u8 = if (b.column.as_text) "String" else if (b.column.cast_to.len != 0) b.column.cast_to else stored_type;
            const jsonb = schema.isJsonScalar(scalar_type);
            const jsonb_operator = std.mem.indexOfScalar(ndc_ir.BinaryOperator, &ndc_ir.BinaryOperator.jsonb_operators, b.operator) != null;
            const containment = b.operator == .contains or b.operator == .contained_in;
            if (jsonb_operator and !jsonb and !(stored.array and containment)) return Error.UnsupportedComparisonValue;
            if (std.mem.indexOfScalar(ndc_ir.BinaryOperator, &ndc_ir.BinaryOperator.ltree_operators, b.operator) != null) {
                if (stored.array or !std.mem.eql(u8, scalar_type, "ltree")) return Error.UnsupportedComparisonValue;
                const list = b.operator == .ancestor_any or b.operator == .descendant_any or b.operator == .matches_any;
                const operand: ast.Value = switch (b.value) {
                    .scalar => |s| try columnValue(allocator, .{ .scalar_type = "String", .nullable = false, .array = list }, s),
                    .variable => return Error.UnsupportedComparisonValue,
                };
                return .{ .binary = .{ .column = column, .op = toBinaryOp(b.operator), .rhs = .{ .value = operand } } };
            }
            if (b.operator == .has_key or b.operator == .has_keys_any or b.operator == .has_keys_all) {
                if (b.value == .variable) {
                    return .{ .binary = .{
                        .column = column,
                        .op = toBinaryOp(b.operator),
                        .rhs = .{ .value = .{ .typed_variable_ref = .{
                            .name = b.value.variable,
                            .encoding = if (b.operator == .has_key) .text else .text_array,
                        } } },
                    } };
                }
                const value = b.value.scalar;
                const rhs: ast.BinaryRhs = if (b.operator == .has_key) blk: {
                    if (value != .string) return Error.UnsupportedComparisonValue;
                    break :blk .{ .value = .{ .text = value.string } };
                } else blk: {
                    if (value != .array) return Error.UnsupportedComparisonValue;
                    const keys = try allocator.alloc(ast.Value, value.array.items.len);
                    for (value.array.items, keys) |item, *key| {
                        if (item != .string) return Error.UnsupportedComparisonValue;
                        key.* = .{ .text = item.string };
                    }
                    break :blk .{ .text_array = keys };
                };
                return .{ .binary = .{ .column = column, .op = toBinaryOp(b.operator), .rhs = rhs } };
            }
            if (b.operator == .jsonb_path_exists or b.operator == .jsonb_path_match) {
                const path: ast.Value = switch (b.value) {
                    .scalar => |s| if (s == .string) .{ .text = s.string } else return Error.UnsupportedComparisonValue,
                    .variable => |name| .{ .typed_variable_ref = .{ .name = name, .encoding = .text } },
                };
                return .{ .binary = .{ .column = column, .op = toBinaryOp(b.operator), .rhs = .{ .value = path } } };
            }
            if (std.mem.indexOfScalar(ndc_ir.BinaryOperator, &ndc_ir.BinaryOperator.spatial_operators, b.operator) != null) {
                if (stored.array or !schema.isGeoScalar(scalar_type)) return Error.UnsupportedComparisonValue;
                const geography = std.mem.eql(u8, scalar_type, "geography");
                const target: schema.ObjectField = .{ .scalar_type = scalar_type, .nullable = true };
                const distance = b.operator == .st_d_within or b.operator == .st_3d_d_within;
                if (geography and b.operator != .st_intersects and b.operator != .st_d_within) return Error.UnsupportedComparisonValue;
                const operand = switch (b.value) {
                    .scalar => |s| s,
                    .variable => |name| {
                        // A variable holds the whole operand, which only a plain one can use as it is.
                        if (distance) return Error.UnsupportedComparisonValue;
                        const arguments = try allocator.alloc(ast.Value, 1);
                        arguments[0] = try geoValue(allocator, scalar_type, .{ .typed_variable_ref = .{ .name = name, .encoding = .jsonb } });
                        return .{ .binary = .{ .column = column, .op = toBinaryOp(b.operator), .rhs = .{ .arguments = arguments } } };
                    },
                };
                if (!distance) {
                    const arguments = try allocator.alloc(ast.Value, 1);
                    arguments[0] = try columnValue(allocator, target, operand);
                    return .{ .binary = .{ .column = column, .op = toBinaryOp(b.operator), .rhs = .{ .arguments = arguments } } };
                }
                if (operand != .object) return Error.UnsupportedComparisonValue;
                const from = operand.object.get("from") orelse return Error.UnsupportedComparisonValue;
                const far = operand.object.get("distance") orelse return Error.UnsupportedComparisonValue;
                const meters: f64 = switch (far) {
                    .integer => |n| @floatFromInt(n),
                    .float => |n| n,
                    .number_string => |text| std.fmt.parseFloat(f64, text) catch return Error.UnsupportedComparisonValue,
                    else => return Error.UnsupportedComparisonValue,
                };
                const spheroid = if (operand.object.get("use_spheroid")) |flag| (if (flag == .bool) flag.bool else return Error.UnsupportedComparisonValue) else true;
                const arguments = try allocator.alloc(ast.Value, if (geography) 3 else 2);
                arguments[0] = try columnValue(allocator, target, from);
                arguments[1] = .{ .float = meters };
                if (geography) arguments[2] = .{ .boolean = spheroid };
                return .{ .binary = .{ .column = column, .op = toBinaryOp(b.operator), .rhs = .{ .arguments = arguments } } };
            }
            if (stored.array) {
                const operand = switch (b.value) {
                    .scalar => |s| s,
                    .variable => return Error.UnsupportedComparisonValue,
                };
                if (b.operator == .in or b.operator == .nin) {
                    if (operand != .array) return Error.UnsupportedComparisonValue;
                    const values = try allocator.alloc(ast.Value, operand.array.items.len);
                    for (operand.array.items, values) |item, *value| value.* = try columnValue(allocator, stored, item);
                    return .{ .in_ = .{ .column = column, .values = values, .negated = b.operator == .nin } };
                }
                if (std.mem.indexOfScalar(ndc_ir.BinaryOperator, &ndc_ir.BinaryOperator.text_patterns, b.operator) != null)
                    return Error.UnsupportedTextPattern;
                return .{ .binary = .{ .column = column, .op = toBinaryOp(b.operator), .rhs = .{ .value = try columnValue(allocator, stored, operand) } } };
            }
            if (b.operator == .in or b.operator == .nin) {
                const negated = b.operator == .nin;
                // A literal list lowers to `IN ($1, $2, ...)`; a variable's
                // element count isn't known at render time, so it lowers to
                // `= ANY($N)` with the whole array bound as one parameter
                // (the docs/decisions/0009-query-variables.md deferral,
                // lifted once libpq landed -- see executor/pg_array.zig).
                const scalar = switch (b.value) {
                    .scalar => |s| s,
                    .variable => |name| return .{ .any_ = .{
                        .column = column,
                        .param = if (jsonb)
                            .{ .typed_variable_ref = .{ .name = name, .encoding = .jsonb_array } }
                        else
                            .{ .array_variable_ref = name },
                        .negated = negated,
                    } },
                };
                const array = switch (scalar) {
                    .array => |a| a,
                    else => return Error.UnsupportedComparisonValue,
                };
                const values = try allocator.alloc(ast.Value, array.items.len);
                for (array.items, 0..) |item, i| values[i] = try columnValue(allocator, .{ .scalar_type = scalar_type, .nullable = true }, item);
                return .{ .in_ = .{ .column = column, .values = values, .negated = negated } };
            }
            if (std.mem.indexOfScalar(ndc_ir.BinaryOperator, &ndc_ir.BinaryOperator.text_patterns, b.operator) != null) {
                if (!schema.isTextScalar(scalar_type)) return Error.UnsupportedTextPattern;
                if (b.value == .scalar and b.value.scalar != .string) return Error.UnsupportedComparisonValue;
            }
            const value: ast.Value = switch (b.value) {
                .scalar => |s| try columnValue(allocator, .{ .scalar_type = scalar_type, .nullable = true }, s),
                .variable => |name| if (jsonb)
                    .{ .typed_variable_ref = .{ .name = name, .encoding = .jsonb } }
                else if (schema.isGeoScalar(scalar_type))
                    try geoValue(allocator, scalar_type, .{ .typed_variable_ref = .{ .name = name, .encoding = .jsonb } })
                else
                    .{ .variable_ref = name },
            };
            return .{ .binary = .{
                .column = column,
                .op = toBinaryOp(b.operator),
                .rhs = .{ .value = value },
            } };
        },
        .unary_op => |u| {
            if (u.operator == .holds) {
                const given = u.column.measured orelse return Error.UnsupportedComparisonValue;
                const field = try columnNamed(schema_model, current_collection, u.column.name);
                for (field.filters) |filter| if (std.mem.eql(u8, filter.name, given.name))
                    return .{ .holds = try measure(allocator, .{ .table_alias = alias, .column = u.column.name }, filter, given.value) };
                return Error.UnsupportedComparisonValue;
            }
            if (u.column.measured) |given| return .{ .compared = .{
                .measured = try measuredColumn(allocator, schema_model, current_collection, .{ .table_alias = alias, .column = u.column.name }, given),
                .value = null,
            } };
            return .{ .is_null = .{ .table_alias = alias, .column = u.column.name } };
        },
        .exists => |e| {
            var conjuncts: std.ArrayListUnmanaged(ast.SqlExpr) = .empty;
            const target_name = switch (e.in_collection) {
                .related => |r| blk: {
                    const rel = resolveRelationship(query, schema_model, current_collection, r.relationship) orelse return Error.UnknownRelationship;
                    try appendJoinConjuncts(allocator, schema_model, &conjuncts, rel, current_collection, alias, nestedAlias(rel.target_collection, alias));
                    break :blk rel.target_collection;
                },
                .unrelated => |u| u.collection,
            };
            const target_alias = nestedAlias(target_name, alias);
            const target_collection = schema_model.collections.get(target_name) orelse return Error.UnknownCollection;

            if (e.predicate) |pred| {
                const translated = try translateExpr(allocator, query, schema_model, target_name, target_alias, pred.*);
                try conjuncts.append(allocator, translated);
            }

            const sub_select = try allocator.create(ast.Select);
            sub_select.* = .{
                .items = &.{},
                .from = .{ .schema = target_collection.db_schema, .table = target_collection.db_table, .alias = target_alias, .columns = target_collection.columns, .computed = target_collection.computed, .mask = target_collection.mask },
                .where = if (conjuncts.items.len > 0) .{ .and_ = try conjuncts.toOwnedSlice(allocator) } else null,
            };
            return .{ .exists = sub_select };
        },
        .aggregate => |a| {
            const rel = resolveRelationship(query, schema_model, current_collection, a.relationship) orelse return Error.UnknownRelationship;
            const target_alias = nestedAlias(rel.target_collection, alias);
            const target = schema_model.collections.get(rel.target_collection) orelse return Error.UnknownCollection;
            const object = schema_model.object_types.get(target.object_type) orelse return Error.UnknownCollection;
            var conjuncts: std.ArrayListUnmanaged(ast.SqlExpr) = .empty;
            try appendJoinConjuncts(allocator, schema_model, &conjuncts, rel, current_collection, alias, target_alias);
            if (a.filter) |filter|
                try conjuncts.append(allocator, try translateExpr(allocator, query, schema_model, rel.target_collection, target_alias, filter.*));

            const arguments = try allocator.alloc(ast.ColumnRef, a.columns.len);
            for (a.columns, arguments) |column, *argument| {
                if (!object.fields.contains(column)) return Error.InvalidAggregateColumn;
                argument.* = .{ .table_alias = target_alias, .column = column };
            }
            const sub_select = try allocator.create(ast.Select);
            sub_select.* = .{
                .items = &.{},
                .from = .{ .schema = target.db_schema, .table = target.db_table, .alias = target_alias, .columns = target.columns, .computed = target.computed, .mask = target.mask },
                .where = .{ .and_ = try conjuncts.toOwnedSlice(allocator) },
            };
            const aggregate = try allocator.create(ast.AggregateExists);
            aggregate.* = .{
                .function = @tagName(a.function),
                .distinct = a.distinct,
                .arguments = arguments,
                .select = sub_select,
                .condition = try translateExpr(allocator, query, schema_model, rel.target_collection, ast.aggregate_alias, a.condition.*),
            };
            return .{ .aggregate_exists = aggregate };
        },
    }
}

fn translateOrderBy(allocator: std.mem.Allocator, alias: []const u8, query: *const ndc_ir.Query, model: *const schema.SchemaModel) Error![]const ast.OrderByItem {
    const out = try allocator.alloc(ast.OrderByItem, query.order_by.len);
    for (query.order_by, 0..) |element, i| {
        if (element.target.path.len >= 64 or
            (element.path_predicates.len != 0 and element.path_predicates.len != element.target.path.len) or
            (element.aggregate != null and element.target.path.len == 0) or
            (element.aggregate_limit != null and element.aggregate == null) or
            (element.distinct and element.aggregate != .column_count))
            return Error.InvalidOrderPath;
        out[i] = .{
            .value = try translateOrderValue(allocator, query, model, element, query.collection, alias, 0),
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
    current: []const u8,
    alias: []const u8,
    depth: usize,
) Error!ast.OrderValue {
    if (depth == element.target.path.len) {
        const column: ast.ColumnRef = .{ .table_alias = alias, .column = element.target.name };
        if (element.target.measured) |given| {
            if (element.aggregate != null) return Error.InvalidOrderPath;
            return .{ .measured = try measuredColumn(allocator, model, current, column, given) };
        }
        if (element.aggregate == .count) return .{ .aggregate = .{ .function = .count, .column = null } };
        if (depth > 0) {
            const collection = model.collections.get(current) orelse return Error.UnknownCollection;
            const object = model.object_types.get(collection.object_type) orelse return Error.InvalidOrderColumn;
            const info = object.fields.get(element.target.name) orelse return Error.InvalidOrderColumn;
            if (element.aggregate) |function| {
                if (!info.supportsAggregateOrder(function)) return Error.InvalidOrderColumn;
                return .{ .aggregate = .{ .function = function, .column = column, .distinct = element.distinct } };
            }
        }
        return .{ .column = column };
    }

    const name = element.target.path[depth];
    const rel = resolveRelationship(query, model, current, name) orelse return Error.UnknownRelationship;
    const is_aggregate_target = element.aggregate != null and depth + 1 == element.target.path.len;
    const expected: @TypeOf(rel.relationship_type) = if (is_aggregate_target) .array else .object;
    if (rel.relationship_type != expected or rel.column_mapping.count() == 0)
        return Error.InvalidOrderPath;
    const target = model.collections.get(rel.target_collection) orelse return Error.UnknownCollection;
    const target_alias = nestedAlias(rel.target_collection, alias);
    var conjuncts: std.ArrayListUnmanaged(ast.SqlExpr) = .empty;
    try appendJoinConjuncts(allocator, model, &conjuncts, rel, current, alias, target_alias);
    if (element.path_predicates.len != 0) {
        if (element.path_predicates[depth]) |predicate| {
            try conjuncts.append(allocator, try translateExpr(allocator, query, model, rel.target_collection, target_alias, predicate));
        }
    }
    const related = try allocator.create(ast.RelatedOrder);
    related.* = .{
        .from = .{ .schema = target.db_schema, .table = target.db_table, .alias = target_alias, .columns = target.columns, .computed = target.computed, .mask = target.mask },
        .where = .{ .and_ = try conjuncts.toOwnedSlice(allocator) },
        .value = try translateOrderValue(allocator, query, model, element, rel.target_collection, target_alias, depth + 1),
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
    table_alias: []const u8,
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
        .column = .{ .table_alias = table_alias, .column = column_name },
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
    const rows = try translateRows(allocator, query, schema_model);
    if (!query.over_written_rows) return rows;
    var select = try allocator.create(ast.Select);
    select.* = rows.select.*;
    select.from.written = true;
    const out = try allocator.create(ast.RowSetQuery);
    out.* = rows.*;
    out.select = select;
    return out;
}

fn translateRows(allocator: std.mem.Allocator, query: *const ndc_ir.Query, schema_model: *const schema.SchemaModel) Error!*const ast.RowSetQuery {
    return translateWithAlias(allocator, query, schema_model, query.collection);
}

fn translateWithAlias(allocator: std.mem.Allocator, query: *const ndc_ir.Query, schema_model: *const schema.SchemaModel, alias: []const u8) Error!*const ast.RowSetQuery {
    const collection = schema_model.collections.get(query.collection) orelse return Error.UnknownCollection;

    const object = schema_model.object_types.get(collection.object_type) orelse schema.ObjectType{};
    var items = try std.ArrayListUnmanaged(ast.SelectItem).initCapacity(allocator, query.fields.count());
    var field_it = query.fields.iterator();
    while (field_it.next()) |entry| {
        const field_alias = entry.key_ptr.*;
        switch (entry.value_ptr.*) {
            .column => |c| {
                if (c.measured) |given| {
                    const column: ast.ColumnRef = .{ .table_alias = alias, .column = c.column };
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
                    .column = .{ .table_alias = alias, .column = c.column },
                    .alias = field_alias,
                    .stringify = if (object.fields.get(c.column)) |field| field.isExactDecimal() else false,
                    .geojson = if (object.fields.get(c.column)) |field| (schema.isGeoScalar(field.scalar_type) and !field.array) else false,
                    .shape = c.shape,
                    .array = if (object.fields.get(c.column)) |field| field.array else false,
                } });
            },
            .relationship => |r| {
                const rel = resolveRelationship(query, schema_model, query.collection, r.relationship) orelse return Error.UnknownRelationship;

                const target_alias = nestedAlias(r.query.collection, alias);
                const nested_rsq = try translateWithAlias(allocator, r.query, schema_model, target_alias);

                // Fold the FK join condition into the nested select's WHERE, ANDed
                // with whatever predicate the nested query already carries.
                var join_conjuncts: std.ArrayListUnmanaged(ast.SqlExpr) = .empty;
                try appendJoinConjuncts(allocator, schema_model, &join_conjuncts, rel, query.collection, alias, target_alias);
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
                const row: ast.ColumnRef = .{ .table_alias = alias, .column = ast.row_column };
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
                const target_alias = nestedAlias(nested.collection, alias);
                const nested_rsq = try translateWithAlias(allocator, nested, schema_model, target_alias);
                const select = try allocator.create(ast.Select);
                select.* = nested_rsq.select.*;
                const target = schema_model.collections.get(nested.collection).?;
                select.from = .{
                    .schema = computed.call.schema,
                    .table = computed.call.name,
                    .alias = target_alias,
                    .columns = target.columns,
                    .computed = target.computed,
                    .mask = target.mask,
                    .function = try functionArguments(allocator, computed.call),
                    .function_row = row,
                };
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
                const col_alias = try ensureColumnAvailable(&items, allocator, alias, cc.column, &added_extra_column);
                try aggregate_items.append(allocator, .{ .alias = agg_alias, .expr = .{ .column_count = .{ .column_alias = col_alias, .distinct = cc.distinct } } });
            },
            .composite_count => |cc| {
                if (cc.columns.len < 2) return Error.InvalidCompositeCount;
                const aliases = try allocator.alloc([]const u8, cc.columns.len);
                for (cc.columns, aliases) |column, *column_alias| {
                    column_alias.* = try ensureColumnAvailable(&items, allocator, alias, column, &added_extra_column);
                }
                try aggregate_items.append(allocator, .{ .alias = agg_alias, .expr = .{ .composite_count = .{ .column_aliases = aliases, .distinct = cc.distinct } } });
            },
            .single_column => |sc| {
                const scalar = if (schema_model.object_types.contains(collection.object_type)) blk: {
                    const field = object.fields.get(sc.column) orelse return Error.InvalidAggregateColumn;
                    break :blk field.aggregateResultScalar(sc.function) orelse return Error.InvalidAggregateColumn;
                } else "";
                const col_alias = try ensureColumnAvailable(&items, allocator, alias, sc.column, &added_extra_column);
                try aggregate_items.append(allocator, .{
                    .alias = agg_alias,
                    .stringify = std.mem.eql(u8, scalar, "numeric"),
                    .array = if (object.fields.get(sc.column)) |field| field.aggregateResultIsArray(sc.function) else false,
                    .expr = .{ .single_column = .{ .column_alias = col_alias, .function = sc.function } },
                });
            },
        }
    }

    const where = if (query.predicate) |predicate| try translateExpr(allocator, query, schema_model, query.collection, alias, predicate) else null;
    const order_by = try translateOrderBy(allocator, alias, query, schema_model);
    if (!query.distinctOrderMatches()) return Error.InvalidDistinctOrder;
    const distinct_on = try allocator.alloc(ast.ColumnRef, query.distinct_on.len);
    if (distinct_on.len > 0) {
        for (query.distinct_on, distinct_on) |column, *ref| {
            if (!object.fields.contains(column)) return Error.InvalidDistinctColumn;
            ref.* = .{ .table_alias = alias, .column = column };
        }
    }

    if (collection.logical and query.function == null) return Error.UnknownCollection;
    const select = try allocator.create(ast.Select);
    select.* = .{
        .items = try items.toOwnedSlice(allocator),
        .from = if (query.function) |call|
            .{ .schema = call.schema, .table = call.name, .alias = alias, .columns = collection.columns, .computed = collection.computed, .function = try functionArguments(allocator, call), .template = call.template, .mask = collection.mask }
        else
            .{ .schema = collection.db_schema, .table = collection.db_table, .alias = alias, .columns = collection.columns, .computed = collection.computed, .mask = collection.mask },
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
    try std.testing.expectEqual(ast.BinaryOp.eq, rsq.select.where.?.binary.op);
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
    try std.testing.expectEqualStrings("artist", join_expr.column.table_alias);
    try std.testing.expectEqualStrings("artist_id", join_expr.rhs.column.column);
    try std.testing.expectEqualStrings("album", join_expr.rhs.column.table_alias);

    const name_expr = exists_select.where.?.and_[1].binary;
    try std.testing.expectEqualStrings("name", name_expr.column.column);
    try std.testing.expectEqualStrings("AC/DC", name_expr.rhs.value.text);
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
