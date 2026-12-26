//! The type system of a database: tables, columns and procedures as GraphQL
//! types.
const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const graphql_types = @import("graphql_types");

pub const Error = graphql_types.Error || schema.ProcedureError;

const TypeRef = graphql_types.TypeRef;
const FieldArgument = graphql_types.FieldArgument;
const ObjectField = graphql_types.ObjectField;
const InputField = graphql_types.InputField;
const TypeSystem = graphql_types.TypeSystem;

fn named(name: []const u8) TypeRef {
    return .{ .named = name };
}

fn nonNull(allocator: std.mem.Allocator, inner: TypeRef) Error!TypeRef {
    const boxed = try allocator.create(TypeRef);
    boxed.* = inner;
    return .{ .non_null = boxed };
}

fn listOf(allocator: std.mem.Allocator, inner: TypeRef) Error!TypeRef {
    const boxed = try allocator.create(TypeRef);
    boxed.* = inner;
    return .{ .list = boxed };
}

/// GraphQL requires names to match `/[_A-Za-z][_0-9A-Za-z]*/`. A Postgres
/// identifier that doesn't (e.g. one containing a space or starting with a
/// digit) is excluded from the GraphQL surface only -- it keeps working on
/// the NDC surface unchanged. See docs/decisions/0013.
fn isGraphQLSafeName(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = name[0];
    if (!(std.ascii.isAlphabetic(first) or first == '_')) return false;
    for (name[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

fn sortedKeys(allocator: std.mem.Allocator, comptime MapType: type, map: MapType) Error![]const []const u8 {
    var keys: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = map.keyIterator();
    while (it.next()) |k| try keys.append(allocator, k.*);
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return keys.toOwnedSlice(allocator);
}

fn concatName(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Error![]const u8 {
    return std.fmt.allocPrint(allocator, fmt, args);
}

/// Registers `<Scalar>_comparison_exp` for `scalar_name` if not already
/// present -- shared across every column of that scalar type, across every
/// collection, so it's only built once no matter how many columns use it.
/// The type a column of this field is read and written as.
fn columnType(allocator: std.mem.Allocator, field: schema.ObjectField) Error!TypeRef {
    const scalar = named(field.scalar_type);
    return if (field.array) listOf(allocator, try nonNull(allocator, scalar)) else scalar;
}

fn comparisonTypeName(allocator: std.mem.Allocator, field: schema.ObjectField) Error![]const u8 {
    return if (field.array)
        concatName(allocator, "{s}_array_comparison_exp", .{field.scalar_type})
    else
        concatName(allocator, "{s}_comparison_exp", .{field.scalar_type});
}

fn ensureArrayComparisonExpType(allocator: std.mem.Allocator, ts: *TypeSystem, field: schema.ObjectField) Error!void {
    const type_name = try comparisonTypeName(allocator, field);
    if (ts.types.contains(type_name)) return;
    const value = try columnType(allocator, field);
    const values = try listOf(allocator, try nonNull(allocator, value));
    const fields = try allocator.alloc(InputField, 11);
    for ([_][]const u8{ "_eq", "_neq", "_gt", "_gte", "_lt", "_lte", "_contains", "_contained_in" }, fields[0..8]) |name, *out| {
        out.* = .{ .name = name, .type = value, .null_elements = true };
    }
    fields[8] = .{ .name = "_in", .type = values, .null_elements = true };
    fields[9] = .{ .name = "_nin", .type = values, .null_elements = true };
    fields[10] = .{ .name = "_is_null", .type = named("Boolean") };
    try ts.register(allocator, type_name, .{ .input_object = .{ .name = type_name, .fields = fields } });
}

fn ensureComparisonExpType(allocator: std.mem.Allocator, ts: *TypeSystem, scalar_name: []const u8) Error!void {
    const type_name = try concatName(allocator, "{s}_comparison_exp", .{scalar_name});
    if (ts.types.contains(type_name)) return;

    const scalar_ref = named(scalar_name);
    const list_ref = try listOf(allocator, try nonNull(allocator, scalar_ref));
    const extra_operators: []const ndc_ir.BinaryOperator = if (schema.isTextScalar(scalar_name))
        &ndc_ir.BinaryOperator.text_patterns
    else if (std.mem.eql(u8, scalar_name, "jsonb"))
        &ndc_ir.BinaryOperator.jsonb_operators
    else if (std.mem.eql(u8, scalar_name, "ltree"))
        &ndc_ir.BinaryOperator.ltree_operators
    else if (std.mem.eql(u8, scalar_name, "geometry"))
        &ndc_ir.BinaryOperator.geometry_operators
    else if (std.mem.eql(u8, scalar_name, "geography"))
        &ndc_ir.BinaryOperator.geography_operators
    else
        &.{};
    // Enum values have no order that a client may rely on.
    if (ts.get(scalar_name)) |definition| if (definition == .enum_) {
        const equality = try allocator.dupe(InputField, &.{
            .{ .name = "_eq", .type = scalar_ref },
            .{ .name = "_neq", .type = scalar_ref },
            .{ .name = "_in", .type = list_ref },
            .{ .name = "_nin", .type = list_ref },
            .{ .name = "_is_null", .type = named("Boolean") },
        });
        return ts.register(allocator, type_name, .{ .input_object = .{ .name = type_name, .fields = equality } });
    };
    const casts = std.mem.eql(u8, scalar_name, "jsonb") or schema.isGeoScalar(scalar_name);
    const fields = try allocator.alloc(InputField, 9 + extra_operators.len + @intFromBool(casts));
    fields[0] = .{ .name = "_eq", .type = scalar_ref };
    fields[1] = .{ .name = "_neq", .type = scalar_ref };
    fields[2] = .{ .name = "_gt", .type = scalar_ref };
    fields[3] = .{ .name = "_gte", .type = scalar_ref };
    fields[4] = .{ .name = "_lt", .type = scalar_ref };
    fields[5] = .{ .name = "_lte", .type = scalar_ref };
    fields[6] = .{ .name = "_in", .type = list_ref };
    fields[7] = .{ .name = "_nin", .type = list_ref };
    fields[8] = .{ .name = "_is_null", .type = named("Boolean") };
    for (extra_operators, fields[9..][0..extra_operators.len]) |op, *field| {
        const operand = switch (op) {
            .has_key, .jsonb_path_exists, .jsonb_path_match => named("String"),
            .has_keys_any, .has_keys_all, .matches_any => try listOf(allocator, try nonNull(allocator, named("String"))),
            .ancestor_any, .descendant_any => list_ref,
            .matches => try operandScalar(allocator, ts, "lquery"),
            .matches_fulltext => try operandScalar(allocator, ts, "ltxtquery"),
            .st_d_within, .st_3d_d_within => try distanceInput(allocator, ts, scalar_name),
            else => scalar_ref,
        };
        field.* = .{ .name = try std.fmt.allocPrint(allocator, "_{s}", .{@tagName(op)}), .type = operand };
    }
    if (casts and schema.isGeoScalar(scalar_name)) {
        // One into the other, as v2's `_cast` on a spatial column.
        const other: []const u8 = if (std.mem.eql(u8, scalar_name, "geometry")) "geography" else "geometry";
        const cast_name = try concatName(allocator, "{s}_cast_exp", .{scalar_name});
        fields[fields.len - 1] = .{ .name = "_cast", .type = named(cast_name) };
        try ts.register(allocator, type_name, .{ .input_object = .{ .name = type_name, .fields = fields } });
        _ = try operandScalar(allocator, ts, other);
        const other_exp = try concatName(allocator, "{s}_comparison_exp", .{other});
        if (!ts.types.contains(other_exp)) try ensureComparisonExpType(allocator, ts, other);
        try ts.register(allocator, cast_name, .{ .input_object = .{ .name = cast_name, .fields = try allocator.dupe(InputField, &.{.{ .name = other, .type = named(other_exp) }}) } });
        return;
    }
    if (casts) {
        try ensureComparisonExpType(allocator, ts, "String");
        try ts.register(allocator, "jsonb_cast_exp", .{ .input_object = .{ .name = "jsonb_cast_exp", .fields = try allocator.dupe(InputField, &.{.{ .name = "String", .type = named("String_comparison_exp") }}) } });
        fields[fields.len - 1] = .{ .name = "_cast", .type = named("jsonb_cast_exp") };
    }
    try ts.register(allocator, type_name, .{ .input_object = .{ .name = type_name, .fields = fields } });
}

/// The arguments of a measure, as a field takes them and, with a direction, as
/// `order_by` does.
fn measureInputs(allocator: std.mem.Allocator, ts: *TypeSystem, measure: schema.extension.Measure) Error![]const InputField {
    var inputs: std.ArrayListUnmanaged(InputField) = .empty;
    if (measure.argument.len != 0)
        try inputs.append(allocator, .{ .name = measure.argument, .type = try nonNull(allocator, try operandScalar(allocator, ts, measure.methods[0].scalar)) });
    if (measure.methods.len > 1) {
        const name = try concatName(allocator, "{s}_by", .{measure.type});
        if (!ts.types.contains(name)) {
            const values = try allocator.alloc([]const u8, measure.methods.len);
            for (measure.methods, values) |method, *value| value.* = method.name;
            try ts.register(allocator, name, .{ .enum_ = .{ .name = name, .values = values } });
        }
        try inputs.append(allocator, .{ .name = "by", .type = named(name), .default_value = measure.methods[0].name });
    }
    return inputs.items;
}

fn measureOrder(allocator: std.mem.Allocator, ts: *TypeSystem, measure: schema.extension.Measure) Error!TypeRef {
    const name = try concatName(allocator, "{s}_order_by", .{measure.type});
    if (!ts.types.contains(name)) {
        const inputs = try std.mem.concat(allocator, InputField, &.{ try measureInputs(allocator, ts, measure), &.{
            .{ .name = "direction", .type = named("order_by"), .default_value = if (measure.highest_first) "desc_nulls_last" else "asc" },
        } });
        try ts.register(allocator, name, .{ .input_object = .{ .name = name, .fields = inputs } });
    }
    return named(name);
}

fn measureFilter(allocator: std.mem.Allocator, ts: *TypeSystem, measure: schema.extension.Measure) Error!TypeRef {
    const name = try concatName(allocator, "{s}_bool_exp", .{measure.type});
    if (!ts.types.contains(name)) {
        const number = try operandScalar(allocator, ts, "Float");
        const inputs = try std.mem.concat(allocator, InputField, &.{ try measureInputs(allocator, ts, measure), &.{
            .{ .name = "_gt", .type = number },
            .{ .name = "_gte", .type = number },
            .{ .name = "_lt", .type = number },
            .{ .name = "_lte", .type = number },
        } });
        try ts.register(allocator, name, .{ .input_object = .{ .name = name, .fields = inputs } });
    }
    return named(name);
}

/// What `_st_d_within` takes: a distance and the value it is from, and for a
/// `geography` whether to measure on the spheroid.
fn distanceInput(allocator: std.mem.Allocator, ts: *TypeSystem, scalar_name: []const u8) Error!TypeRef {
    const geography = std.mem.eql(u8, scalar_name, "geography");
    const name: []const u8 = if (geography) "st_d_within_geography_input" else "st_d_within_input";
    if (!ts.types.contains(name)) {
        const spheroid: []const InputField = &.{.{ .name = "use_spheroid", .type = named("Boolean"), .default_value = "true" }};
        const fields = try allocator.alloc(InputField, 2 + @as(usize, @intFromBool(geography)));
        fields[0] = .{ .name = "distance", .type = try nonNull(allocator, named("Float")) };
        fields[1] = .{ .name = "from", .type = try nonNull(allocator, try operandScalar(allocator, ts, scalar_name)) };
        if (geography) fields[2] = spheroid[0];
        try ts.register(allocator, name, .{ .input_object = .{ .name = name, .fields = fields } });
    }
    return named(name);
}

fn operandScalar(allocator: std.mem.Allocator, ts: *TypeSystem, name: []const u8) Error!TypeRef {
    if (!ts.types.contains(name)) try ts.register(allocator, name, .{ .scalar = name });
    return named(name);
}

fn isBooleanConnective(name: []const u8) bool {
    return std.mem.eql(u8, name, "_and") or std.mem.eql(u8, name, "_or") or std.mem.eql(u8, name, "_not");
}

fn buildBoolExp(allocator: std.mem.Allocator, ts: *TypeSystem, model: *const schema.SchemaModel, collection_name: []const u8, object_type: schema.ObjectType, scoped: ?[]const []const u8) Error!void {
    const type_name = try concatName(allocator, "{s}_bool_exp", .{collection_name});
    var fields: std.ArrayListUnmanaged(InputField) = .empty;

    const relationships = model.relationships.get(collection_name);
    var col_it = object_type.fields.iterator();
    while (col_it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!isGraphQLSafeName(name)) continue;
        if (relationships) |rels| {
            if (rels.contains(name)) continue; // Mirrors relationship precedence during lowering.
        }
        if (isBooleanConnective(name)) continue;
        const comparison_type_name = try comparisonTypeName(allocator, entry.value_ptr.*);
        try fields.append(allocator, .{ .name = entry.key_ptr.*, .type = named(comparison_type_name) });
        for (entry.value_ptr.filters) |filter|
            try fields.append(allocator, .{ .name = filter.name, .type = try operandScalar(allocator, ts, filter.scalar) });
        for (entry.value_ptr.measures) |measure|
            try fields.append(allocator, .{ .name = measure.field, .type = try measureFilter(allocator, ts, measure) });
    }

    if (relationships) |rels| {
        for (try sortedKeys(allocator, @TypeOf(rels), rels)) |name| {
            const target = rels.get(name).?.target_collection;
            if (!isGraphQLSafeName(name) or isBooleanConnective(name) or !model.collections.contains(target)) continue;
            const target_type = try concatName(allocator, "{s}_bool_exp", .{target});
            try fields.append(allocator, .{ .name = name, .type = named(target_type) });
            const summary = try concatName(allocator, "{s}_aggregate", .{name});
            if (rels.get(name).?.relationship_type == .array and aggregatesAllowed(scoped, target) and
                !object_type.fields.contains(summary) and !rels.contains(summary))
            {
                try fields.append(allocator, .{ .name = summary, .type = named(try concatName(allocator, "{s}_aggregate_bool_exp", .{target})) });
            }
        }
    }

    const self_ref = named(type_name);
    const self_list = try listOf(allocator, try nonNull(allocator, self_ref));
    try fields.append(allocator, .{ .name = "_and", .type = self_list });
    try fields.append(allocator, .{ .name = "_or", .type = self_list });
    try fields.append(allocator, .{ .name = "_not", .type = self_ref });

    try ts.register(allocator, type_name, .{ .input_object = .{ .name = type_name, .fields = try fields.toOwnedSlice(allocator) } });
}

/// `<t>_aggregate_bool_exp`: compares an aggregate over related rows of `t`.
fn buildAggregateBoolExp(allocator: std.mem.Allocator, ts: *TypeSystem, collection_name: []const u8, object_type: schema.ObjectType) Error!void {
    const type_name = try concatName(allocator, "{s}_aggregate_bool_exp", .{collection_name});
    const columns = named(try concatName(allocator, "{s}_select_column", .{collection_name}));
    const filter = named(try concatName(allocator, "{s}_bool_exp", .{collection_name}));
    var booleans: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = object_type.fields.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.value_ptr.scalar_type, "Boolean") and !entry.value_ptr.array and isGraphQLSafeName(entry.key_ptr.*))
            try booleans.append(allocator, entry.key_ptr.*);
    }

    var operations: std.ArrayListUnmanaged(InputField) = .empty;
    for ([_][]const u8{ "bool_and", "bool_or", "count" }) |function| {
        const counts = std.mem.eql(u8, function, "count");
        if (!counts and booleans.items.len == 0) continue;
        try ensureComparisonExpType(allocator, ts, if (counts) "Int" else "Boolean");
        const operation = try concatName(allocator, "{s}_{s}", .{ type_name, function });
        const arguments = if (counts) try listOf(allocator, try nonNull(allocator, columns)) else argument: {
            const chosen = try concatName(allocator, "{s}_select_column_{s}_arguments_columns", .{ collection_name, operation });
            try ts.register(allocator, chosen, .{ .enum_ = .{ .name = chosen, .values = booleans.items } });
            break :argument try nonNull(allocator, named(chosen));
        };
        try ts.register(allocator, operation, .{ .input_object = .{ .name = operation, .fields = try allocator.dupe(InputField, &.{
            .{ .name = "arguments", .type = arguments },
            .{ .name = "distinct", .type = named("Boolean") },
            .{ .name = "filter", .type = filter },
            .{ .name = "predicate", .type = try nonNull(allocator, named(if (counts) "Int_comparison_exp" else "Boolean_comparison_exp")) },
        }) } });
        try operations.append(allocator, .{ .name = function, .type = named(operation) });
    }
    try ts.register(allocator, type_name, .{ .input_object = .{ .name = type_name, .fields = operations.items } });
}

fn buildOrderBy(allocator: std.mem.Allocator, ts: *TypeSystem, model: *const schema.SchemaModel, collection_name: []const u8, object_type: schema.ObjectType, scoped: ?[]const []const u8) Error!void {
    const type_name = try concatName(allocator, "{s}_order_by", .{collection_name});
    var fields: std.ArrayListUnmanaged(InputField) = .empty;

    const relationships = model.relationships.get(collection_name);
    var col_it = object_type.fields.iterator();
    while (col_it.next()) |entry| {
        if (!isGraphQLSafeName(entry.key_ptr.*)) continue;
        if (relationships) |rels| {
            if (rels.get(entry.key_ptr.*)) |rel| {
                if (rel.relationship_type == .object) continue;
            }
        }
        try fields.append(allocator, .{ .name = entry.key_ptr.*, .type = named("order_by") });
        for (entry.value_ptr.measures) |measure| try fields.append(allocator, .{ .name = measure.field, .type = try measureOrder(allocator, ts, measure) });
    }

    if (relationships) |rels| {
        for (try sortedKeys(allocator, @TypeOf(rels), rels)) |name| {
            const rel = rels.get(name).?;
            if (!isGraphQLSafeName(name) or !model.collections.contains(rel.target_collection)) continue;
            if (rel.relationship_type == .object) {
                const target_type = try concatName(allocator, "{s}_order_by", .{rel.target_collection});
                try fields.append(allocator, .{ .name = name, .type = named(target_type) });
            } else if (aggregatesAllowed(scoped, rel.target_collection)) {
                const field_name = try concatName(allocator, "{s}_aggregate", .{name});
                if (object_type.fields.contains(field_name)) continue;
                if (rels.get(field_name)) |other| {
                    if (other.relationship_type == .object) continue;
                }
                const target_type = try concatName(allocator, "{s}_aggregate_order_by", .{rel.target_collection});
                try fields.append(allocator, .{ .name = field_name, .type = named(target_type) });
            }
        }
    }

    try ts.register(allocator, type_name, .{ .input_object = .{ .name = type_name, .fields = try fields.toOwnedSlice(allocator) } });
}

fn buildAggregateOrderBy(allocator: std.mem.Allocator, ts: *TypeSystem, collection: []const u8, object: schema.ObjectType) Error!void {
    var fields: std.ArrayListUnmanaged(InputField) = .empty;
    try fields.append(allocator, .{ .name = "count", .type = named("order_by") });
    for (std.meta.tags(ndc_ir.OrderAggregate)) |function| {
        if (function == .count or function == .column_count) continue;
        var columns: std.ArrayListUnmanaged(InputField) = .empty;
        for (object.fields.keys(), object.fields.values()) |name, field| {
            if (!isGraphQLSafeName(name) or !field.supportsAggregateOrder(function)) continue;
            try columns.append(allocator, .{ .name = name, .type = named("order_by") });
        }
        if (columns.items.len == 0) continue;
        const type_name = try concatName(allocator, "{s}_{s}_order_by", .{ collection, @tagName(function) });
        try ts.register(allocator, type_name, .{ .input_object = .{ .name = type_name, .fields = try columns.toOwnedSlice(allocator) } });
        try fields.append(allocator, .{ .name = @tagName(function), .type = named(type_name) });
    }
    const type_name = try concatName(allocator, "{s}_aggregate_order_by", .{collection});
    try ts.register(allocator, type_name, .{ .input_object = .{ .name = type_name, .fields = try fields.toOwnedSlice(allocator) } });
}

/// `<t>_insert_input` (optional iff nullable or has_default, is_generated
/// columns excluded entirely) and `<t>_set_input` (all optional, is_generated
/// excluded) -- see docs/decisions/0010-mutation-procedure-naming.md's
/// insertability policy, which this mirrors in SDL form.
fn buildMutationInputs(allocator: std.mem.Allocator, ts: *TypeSystem, collection_name: []const u8, object_type: schema.ObjectType) Error!void {
    var insert_fields: std.ArrayListUnmanaged(InputField) = .empty;
    var set_fields: std.ArrayListUnmanaged(InputField) = .empty;

    var col_it = object_type.fields.iterator();
    while (col_it.next()) |entry| {
        if (!isGraphQLSafeName(entry.key_ptr.*)) continue;
        const field = entry.value_ptr.*;
        if (field.is_generated) continue;

        const scalar_ref = try columnType(allocator, field);
        // As in v2, every column is optional: PostgreSQL enforces NOT NULL.
        try insert_fields.append(allocator, .{ .name = entry.key_ptr.*, .type = scalar_ref, .null_elements = field.array });
        try set_fields.append(allocator, .{ .name = entry.key_ptr.*, .type = scalar_ref, .null_elements = field.array });
    }

    const insert_name = try concatName(allocator, "{s}_insert_input", .{collection_name});
    try ts.register(allocator, insert_name, .{ .input_object = .{ .name = insert_name, .fields = try insert_fields.toOwnedSlice(allocator) } });

    const set_name = try concatName(allocator, "{s}_set_input", .{collection_name});
    try ts.register(allocator, set_name, .{ .input_object = .{ .name = set_name, .fields = try set_fields.toOwnedSlice(allocator) } });
    try buildUpdateOperatorInputs(allocator, ts, collection_name, object_type);
}

fn buildIncrementInput(allocator: std.mem.Allocator, ts: *TypeSystem, collection_name: []const u8, object: schema.ObjectType) Error!void {
    var fields: std.ArrayListUnmanaged(InputField) = .empty;
    for (object.fields.keys(), object.fields.values()) |name, field| {
        if (!isGraphQLSafeName(name) or field.incrementKind() == null) continue;
        try fields.append(allocator, .{ .name = name, .type = named(field.scalar_type) });
    }
    if (fields.items.len == 0) return;
    const name = try concatName(allocator, "{s}_inc_input", .{collection_name});
    try ts.register(allocator, name, .{ .input_object = .{ .name = name, .fields = try fields.toOwnedSlice(allocator) } });
}

fn buildUpdateOperatorInputs(allocator: std.mem.Allocator, ts: *TypeSystem, collection_name: []const u8, object: schema.ObjectType) Error!void {
    try buildIncrementInput(allocator, ts, collection_name, object);
    var columns: std.ArrayListUnmanaged([]const u8) = .empty;
    for (object.fields.keys(), object.fields.values()) |name, field| {
        if (isGraphQLSafeName(name) and !field.is_generated and std.mem.eql(u8, field.scalar_type, "jsonb") and !field.array) {
            try columns.append(allocator, name);
        }
    }
    if (columns.items.len == 0) return;
    for (std.meta.tags(ndc_ir.UpdateOperator)) |operator| {
        const value_type = switch (operator) {
            ._set, ._inc => continue,
            ._append, ._prepend => named("jsonb"),
            ._delete_key => named("String"),
            ._delete_elem => named("Int"),
            ._delete_at_path => try listOf(allocator, try nonNull(allocator, named("String"))),
        };
        const fields = try allocator.alloc(InputField, columns.items.len);
        for (columns.items, fields) |column, *field| field.* = .{ .name = column, .type = value_type };
        const name = try concatName(allocator, "{s}{s}_input", .{ collection_name, @tagName(operator) });
        try ts.register(allocator, name, .{ .input_object = .{ .name = name, .fields = fields } });
    }
}

fn updateArguments(allocator: std.mem.Allocator, ts: *const TypeSystem, collection_name: []const u8, target: FieldArgument) Error![]FieldArgument {
    var args: std.ArrayListUnmanaged(FieldArgument) = .empty;
    try args.append(allocator, target);
    for (std.meta.tags(ndc_ir.UpdateOperator)) |operator| {
        const name = try concatName(allocator, "{s}{s}_input", .{ collection_name, @tagName(operator) });
        if (ts.get(name) != null) {
            try args.append(allocator, .{ .name = @tagName(operator), .type = named(name) });
        }
    }
    return args.toOwnedSlice(allocator);
}

fn isEnumValue(name: []const u8) bool {
    return isGraphQLSafeName(name) and
        !std.mem.eql(u8, name, "true") and
        !std.mem.eql(u8, name, "false") and
        !std.mem.eql(u8, name, "null");
}

fn buildConflictInput(
    allocator: std.mem.Allocator,
    ts: *TypeSystem,
    collection_name: []const u8,
    collection: schema.Collection,
    object: schema.ObjectType,
) Error!void {
    if (collection.conflict_constraints.count() == 0) return;
    var constraints: std.ArrayListUnmanaged([]const u8) = .empty;
    for (try sortedKeys(allocator, @TypeOf(collection.conflict_constraints), collection.conflict_constraints)) |name| {
        if (isEnumValue(name)) try constraints.append(allocator, name);
    }
    if (constraints.items.len == 0) return;

    var columns: std.ArrayListUnmanaged([]const u8) = .empty;
    for (object.fields.keys(), object.fields.values()) |name, column| {
        if (!column.is_generated and isEnumValue(name)) try columns.append(allocator, name);
    }
    // As in v2: with nothing to update, a conflict can still be ignored.
    if (columns.items.len == 0) try columns.append(allocator, "_PLACEHOLDER");

    const constraint_name = try concatName(allocator, "{s}_constraint", .{collection_name});
    const column_name = try concatName(allocator, "{s}_update_column", .{collection_name});
    const input_name = try concatName(allocator, "{s}_on_conflict", .{collection_name});
    try ts.register(allocator, constraint_name, .{ .enum_ = .{
        .name = constraint_name,
        .values = try constraints.toOwnedSlice(allocator),
    } });
    try ts.register(allocator, column_name, .{ .enum_ = .{
        .name = column_name,
        .values = try columns.toOwnedSlice(allocator),
    } });
    const fields = try allocator.alloc(InputField, 3);
    fields[0] = .{ .name = "constraint", .type = try nonNull(allocator, named(constraint_name)) };
    fields[1] = .{ .name = "update_columns", .type = try nonNull(allocator, try listOf(allocator, try nonNull(allocator, named(column_name)))), .default_value = "[]" };
    fields[2] = .{ .name = "where", .type = named(try concatName(allocator, "{s}_bool_exp", .{collection_name})) };
    try ts.register(allocator, input_name, .{ .input_object = .{ .name = input_name, .fields = fields } });
}

/// `<t>_pk_columns_input` -- every declared primary-key column, always
/// required (see docs/decisions/0010: `pk_columns` must supply every PK
/// column, no more and no fewer). Only built for collections that have one.
fn buildPkColumnsInput(allocator: std.mem.Allocator, ts: *TypeSystem, collection_name: []const u8, collection: schema.Collection, object_type: schema.ObjectType) Error!void {
    if (collection.primary_key.len == 0) return;

    const fields = try allocator.alloc(InputField, collection.primary_key.len);
    for (collection.primary_key, fields) |pk_col, *dst| {
        const key_type = if (object_type.fields.get(pk_col)) |f| try columnType(allocator, f) else named("String");
        dst.* = .{ .name = pk_col, .type = try nonNull(allocator, key_type) };
    }

    const type_name = try concatName(allocator, "{s}_pk_columns_input", .{collection_name});
    try ts.register(allocator, type_name, .{ .input_object = .{ .name = type_name, .fields = fields } });
}

/// Builds the aggregate wrapper, summary, and nullable per-column result types.
fn buildAggregateTypes(allocator: std.mem.Allocator, ts: *TypeSystem, collection_name: []const u8, object_type: schema.ObjectType) Error!void {
    var aggregate_fields: std.ArrayListUnmanaged(ObjectField) = .empty;
    const count_int = try nonNull(allocator, named("Int"));
    var count_arguments: std.ArrayListUnmanaged(FieldArgument) = .empty;
    if (try selectColumnList(allocator, ts, collection_name)) |columns| {
        try count_arguments.append(allocator, .{ .name = "columns", .type = columns });
    }
    try count_arguments.append(allocator, .{ .name = "distinct", .type = named("Boolean") });
    try aggregate_fields.append(allocator, .{
        .name = "count",
        .type = count_int,
        .arguments = try count_arguments.toOwnedSlice(allocator),
    });

    for (std.enums.values(ndc_ir.AggregateFunction)) |function| {
        var fields: std.ArrayListUnmanaged(ObjectField) = .empty;
        var columns = object_type.fields.iterator();
        while (columns.next()) |column| {
            if (!isGraphQLSafeName(column.key_ptr.*)) continue;
            const scalar = column.value_ptr.aggregateResultScalar(function) orelse continue;
            const result: TypeRef = if (column.value_ptr.aggregateResultIsArray(function))
                try listOf(allocator, try nonNull(allocator, named(scalar)))
            else
                named(scalar);
            try fields.append(allocator, .{ .name = column.key_ptr.*, .type = result });
        }
        if (fields.items.len == 0) continue;
        const function_name = @tagName(function);
        const fn_type_name = try concatName(allocator, "{s}_{s}_fields", .{ collection_name, function_name });
        try ts.register(allocator, fn_type_name, .{ .object = .{
            .name = fn_type_name,
            .fields = try fields.toOwnedSlice(allocator),
        } });
        try aggregate_fields.append(allocator, .{ .name = function_name, .type = named(fn_type_name) });
    }

    const aggregate_fields_type_name = try concatName(allocator, "{s}_aggregate_fields", .{collection_name});
    const summary_fields = try aggregate_fields.toOwnedSlice(allocator);
    try ts.register(allocator, aggregate_fields_type_name, .{ .object = .{ .name = aggregate_fields_type_name, .fields = summary_fields } });

    const wrapper_name = try concatName(allocator, "{s}_aggregate", .{collection_name});
    var wrapper_fields: std.ArrayListUnmanaged(ObjectField) = .empty;
    try wrapper_fields.append(allocator, .{ .name = "aggregate", .type = named(aggregate_fields_type_name) });
    try wrapper_fields.append(allocator, .{
        .name = "nodes",
        .type = try nonNull(allocator, try listOf(allocator, try nonNull(allocator, named(collection_name)))),
    });
    try ts.register(allocator, wrapper_name, .{ .object = .{ .name = wrapper_name, .fields = try wrapper_fields.toOwnedSlice(allocator) } });
}

fn buildSelectColumnEnum(allocator: std.mem.Allocator, ts: *TypeSystem, collection_name: []const u8, object_type: schema.ObjectType) Error!void {
    var columns: std.ArrayListUnmanaged([]const u8) = .empty;
    for (object_type.fields.keys(), object_type.fields.values()) |name, field| {
        if (!field.computed and isEnumValue(name)) try columns.append(allocator, name);
    }
    if (columns.items.len == 0) return;
    const type_name = try concatName(allocator, "{s}_select_column", .{collection_name});
    try ts.register(allocator, type_name, .{ .enum_ = .{ .name = type_name, .values = try columns.toOwnedSlice(allocator) } });
}

fn selectColumnList(allocator: std.mem.Allocator, ts: *const TypeSystem, collection_name: []const u8) Error!?TypeRef {
    const type_name = try concatName(allocator, "{s}_select_column", .{collection_name});
    if (!ts.types.contains(type_name)) return null;
    return try listOf(allocator, try nonNull(allocator, named(type_name)));
}

/// What a stream of a collection's rows takes, and the types of its cursor.
fn streamArguments(allocator: std.mem.Allocator, ts: *TypeSystem, schema_model: *const schema.SchemaModel, collection_name: []const u8) Error![]const FieldArgument {
    const columns = schema_model.object_types.get(schema_model.collections.get(collection_name).?.object_type).?;
    var values: std.ArrayListUnmanaged(InputField) = .empty;
    var entries = columns.fields.iterator();
    while (entries.next()) |entry| {
        if (!isGraphQLSafeName(entry.key_ptr.*)) continue;
        try values.append(allocator, .{ .name = entry.key_ptr.*, .type = try columnType(allocator, entry.value_ptr.*) });
    }
    const value = try concatName(allocator, "{s}_stream_cursor_value_input", .{collection_name});
    const cursor = try concatName(allocator, "{s}_stream_cursor_input", .{collection_name});
    try ts.register(allocator, value, .{ .input_object = .{ .name = value, .fields = try values.toOwnedSlice(allocator) } });
    try ts.register(allocator, cursor, .{ .input_object = .{ .name = cursor, .fields = try allocator.dupe(InputField, &.{
        .{ .name = "initial_value", .type = try nonNull(allocator, named(value)) },
        .{ .name = "ordering", .type = named("cursor_ordering") },
    }) } });
    if (!ts.types.contains("cursor_ordering"))
        try ts.register(allocator, "cursor_ordering", .{ .enum_ = .{ .name = "cursor_ordering", .values = &.{ "ASC", "DESC" } } });
    return allocator.dupe(FieldArgument, &.{
        .{ .name = "batch_size", .type = try nonNull(allocator, named("Int")) },
        .{ .name = "cursor", .type = try nonNull(allocator, try listOf(allocator, named(cursor))) },
        .{ .name = "where", .type = named(try concatName(allocator, "{s}_bool_exp", .{collection_name})) },
    });
}

/// Shared arguments for root collections, aggregate roots, and array relationships.
pub fn collectionArguments(allocator: std.mem.Allocator, ts: *const TypeSystem, collection_name: []const u8) Error![]const FieldArgument {
    const distinct_on = try selectColumnList(allocator, ts, collection_name);
    const args = try allocator.alloc(FieldArgument, if (distinct_on != null) 5 else 4);
    args[0] = .{ .name = "where", .type = named(try concatName(allocator, "{s}_bool_exp", .{collection_name})) };
    args[1] = .{ .name = "order_by", .type = try listOf(allocator, try nonNull(allocator, named(try concatName(allocator, "{s}_order_by", .{collection_name})))) };
    args[2] = .{ .name = "limit", .type = named("Int") };
    args[3] = .{ .name = "offset", .type = named("Int") };
    if (distinct_on) |columns| args[4] = .{ .name = "distinct_on", .type = columns };
    return args;
}

fn buildObjectType(allocator: std.mem.Allocator, ts: *TypeSystem, schema_model: *const schema.SchemaModel, collection_name: []const u8, object_type: schema.ObjectType, scoped: ?[]const []const u8) Error!void {
    var fields: std.ArrayListUnmanaged(ObjectField) = .empty;

    var col_it = object_type.fields.iterator();
    while (col_it.next()) |entry| {
        if (!isGraphQLSafeName(entry.key_ptr.*)) continue;
        const column_ref = try columnType(allocator, entry.value_ptr.*);
        const field_type = if (entry.value_ptr.nullable) column_ref else try nonNull(allocator, column_ref);
        const arguments: []const FieldArgument = if (!entry.value_ptr.array and schema.isJsonScalar(entry.value_ptr.scalar_type))
            try allocator.dupe(FieldArgument, &.{.{ .name = "path", .type = named("String") }})
        else if (!entry.value_ptr.array and schema.isGeoScalar(entry.value_ptr.scalar_type))
            try allocator.dupe(FieldArgument, &.{
                .{ .name = "centre", .type = try operandScalar(allocator, ts, "Boolean"), .default_value = "false" },
                .{ .name = "digits", .type = try operandScalar(allocator, ts, "Int"), .default_value = "15" },
                .{ .name = "simplify", .type = try operandScalar(allocator, ts, "Float") },
            })
        else
            &.{};
        try fields.append(allocator, .{ .name = entry.key_ptr.*, .type = field_type, .arguments = arguments });
        for (entry.value_ptr.measures) |measure| {
            const inputs = try measureInputs(allocator, ts, measure);
            const taken = try allocator.alloc(FieldArgument, inputs.len);
            for (inputs, taken) |input, *argument| argument.* = .{ .name = input.name, .type = input.type, .default_value = input.default_value };
            // Null where the column is, or where a role does not see it.
            try fields.append(allocator, .{ .name = measure.field, .type = try operandScalar(allocator, ts, "Float"), .arguments = taken });
        }
    }

    if (schema_model.relationships.get(collection_name)) |rel_map| {
        const rel_names = try sortedKeys(allocator, @TypeOf(rel_map), rel_map);
        for (rel_names) |rel_name| {
            if (!isGraphQLSafeName(rel_name)) continue;
            const rel = rel_map.get(rel_name).?;
            const target_ref = named(rel.target_collection);

            switch (rel.relationship_type) {
                .array => {
                    try fields.append(allocator, .{
                        .name = rel_name,
                        .type = try nonNull(allocator, try listOf(allocator, try nonNull(allocator, target_ref))),
                        .arguments = try collectionArguments(allocator, ts, rel.target_collection),
                    });
                    const summary = try concatName(allocator, "{s}_aggregate", .{rel_name});
                    if (aggregatesAllowed(scoped, rel.target_collection) and !object_type.fields.contains(summary) and !rel_map.contains(summary)) {
                        try fields.append(allocator, .{
                            .name = summary,
                            .type = try nonNull(allocator, named(try concatName(allocator, "{s}_aggregate", .{rel.target_collection}))),
                            .arguments = try collectionArguments(allocator, ts, rel.target_collection),
                        });
                    }
                },
                .object => {
                    // Nullable unless every source (child-side) column in the
                    // mapping is itself NOT NULL -- a nullable FK column means
                    // the relationship can legitimately resolve to nothing.
                    var all_non_null = true;
                    var map_it = rel.column_mapping.iterator();
                    while (map_it.next()) |entry| {
                        const col = object_type.fields.get(entry.key_ptr.*) orelse {
                            all_non_null = false;
                            break;
                        };
                        if (col.nullable) {
                            all_non_null = false;
                            break;
                        }
                    }
                    const field_type = if (all_non_null and !rel.declared and scoped == null) try nonNull(allocator, target_ref) else target_ref;
                    try fields.append(allocator, .{ .name = rel_name, .type = field_type });
                },
            }
        }
    }

    const computed = if (schema_model.collections.get(collection_name)) |found| found.computed else &.{};
    for (computed) |field| {
        if (field.isColumn() or !isGraphQLSafeName(field.name)) continue;
        var arguments: std.ArrayListUnmanaged(FieldArgument) = .empty;
        const input_name = try std.fmt.allocPrint(allocator, "{s}_{s}_args", .{ field.name, collection_name });
        if (try argsArgument(allocator, ts, input_name, field.arguments, false)) |argument| try arguments.append(allocator, argument);
        const field_type = if (field.rows) |target| rows: {
            try arguments.appendSlice(allocator, try collectionArguments(allocator, ts, target));
            break :rows try listOf(allocator, try nonNull(allocator, named(target)));
        } else try columnType(allocator, .{ .scalar_type = field.scalar_type, .nullable = true });
        try fields.append(allocator, .{ .name = field.name, .type = field_type, .arguments = arguments.items });
    }

    try ts.register(allocator, collection_name, .{ .object = .{ .name = collection_name, .fields = try fields.toOwnedSlice(allocator) } });
}

fn buildInsertField(allocator: std.mem.Allocator, ts: *const TypeSystem, procedure_name: []const u8, collection: []const u8, single: bool) Error!ObjectField {
    const conflict_name = try concatName(allocator, "{s}_on_conflict", .{collection});
    const has_conflict = ts.get(conflict_name) != null;
    const args = try allocator.alloc(FieldArgument, if (has_conflict) 2 else 1);
    if (has_conflict) args[1] = .{ .name = "on_conflict", .type = named(conflict_name) };
    const input = named(try concatName(allocator, "{s}_insert_input", .{collection}));
    args[0] = if (single)
        .{ .name = "object", .type = try nonNull(allocator, input) }
    else
        .{ .name = "objects", .type = try nonNull(allocator, try listOf(allocator, try nonNull(allocator, input))) };
    const response = if (single) named(collection) else named(try concatName(allocator, "{s}_mutation_response", .{collection}));
    return .{ .name = procedure_name, .type = response, .arguments = args };
}

fn appendInsertOne(
    allocator: std.mem.Allocator,
    fields: *std.ArrayListUnmanaged(ObjectField),
    ts: *const TypeSystem,
    model: *const schema.SchemaModel,
    collection: []const u8,
) Error!void {
    const suffix = try concatName(allocator, "{s}_one", .{collection});
    if (model.collections.contains(suffix)) return;
    const name = try concatName(allocator, "insert_{s}", .{suffix});
    try fields.append(allocator, try buildInsertField(allocator, ts, name, collection, true));
}

fn buildProcedureField(allocator: std.mem.Allocator, ts: *const TypeSystem, procedure_name: []const u8, procedure: schema.Procedure) Error!ObjectField {
    const return_type = named(procedure.collection); // nullable: a *_by_pk mutation on a missing row returns null (see docs/decisions/0011)
    return switch (procedure.kind) {
        .insert => buildInsertField(allocator, ts, procedure_name, procedure.collection, false),
        .update_by_pk => blk: {
            const args = try updateArguments(allocator, ts, procedure.collection, .{
                .name = "pk_columns",
                .type = try nonNull(allocator, named(try concatName(allocator, "{s}_pk_columns_input", .{procedure.collection}))),
            });
            break :blk .{ .name = procedure_name, .type = return_type, .arguments = args };
        },
        .delete_by_pk => blk: {
            const pk_type_name = try concatName(allocator, "{s}_pk_columns_input", .{procedure.collection});
            var args: std.ArrayListUnmanaged(FieldArgument) = .empty;
            for (ts.get(pk_type_name).?.input_object.fields) |key| {
                if (isGraphQLSafeName(key.name)) try args.append(allocator, .{ .name = key.name, .type = key.type });
            }
            break :blk .{ .name = procedure_name, .type = return_type, .arguments = try args.toOwnedSlice(allocator) };
        },
        .update_where, .delete_where => blk: {
            const where: FieldArgument = .{
                .name = "where",
                .type = try nonNull(allocator, named(try concatName(allocator, "{s}_bool_exp", .{procedure.collection}))),
            };
            const args = if (procedure.kind == .update_where)
                try updateArguments(allocator, ts, procedure.collection, where)
            else blk_args: {
                const delete_args = try allocator.alloc(FieldArgument, 1);
                delete_args[0] = where;
                break :blk_args delete_args;
            };
            const response = named(try concatName(allocator, "{s}_mutation_response", .{procedure.collection}));
            break :blk .{ .name = procedure_name, .type = response, .arguments = args };
        },
        .update_many => blk: {
            const args = try allocator.alloc(FieldArgument, 1);
            args[0] = .{ .name = "updates", .type = try nonNull(allocator, try listOf(allocator, try nonNull(allocator, named(try concatName(allocator, "{s}_updates", .{procedure.collection}))))) };
            const response = try listOf(allocator, named(try concatName(allocator, "{s}_mutation_response", .{procedure.collection})));
            break :blk .{ .name = procedure_name, .type = response, .arguments = args };
        },
    };
}

/// `update_<t>_many` and its `<t>_updates` entries, where `update_<t>` exists.
fn appendUpdateMany(allocator: std.mem.Allocator, fields: *std.ArrayListUnmanaged(ObjectField), ts: *TypeSystem, model: *const schema.SchemaModel, collection: []const u8) Error!void {
    const suffix = try concatName(allocator, "{s}_many", .{collection});
    if (model.collections.contains(suffix)) return;
    const entry_name = try concatName(allocator, "{s}_updates", .{collection});
    const where: FieldArgument = .{ .name = "where", .type = try nonNull(allocator, named(try concatName(allocator, "{s}_bool_exp", .{collection}))) };
    const arguments = try updateArguments(allocator, ts, collection, where);
    const inputs = try allocator.alloc(InputField, arguments.len);
    for (arguments, inputs) |argument, *input| input.* = .{ .name = argument.name, .type = argument.type };
    try ts.register(allocator, entry_name, .{ .input_object = .{ .name = entry_name, .fields = inputs } });
    const name = try concatName(allocator, "update_{s}", .{suffix});
    try fields.append(allocator, try buildProcedureField(allocator, ts, name, .{ .kind = .update_many, .collection = collection }));
}

fn buildMutationResponse(allocator: std.mem.Allocator, ts: *TypeSystem, collection_name: []const u8, returning: bool) Error!void {
    const mutation_response_name = try concatName(allocator, "{s}_mutation_response", .{collection_name});
    const response_fields = try allocator.alloc(ObjectField, if (returning) 2 else 1);
    response_fields[0] = .{ .name = "affected_rows", .type = try nonNull(allocator, named("Int")) };
    if (returning) response_fields[1] = .{
        .name = "returning",
        .type = try nonNull(allocator, try listOf(allocator, try nonNull(allocator, named(collection_name)))),
    };
    try ts.register(allocator, mutation_response_name, .{ .object = .{ .name = mutation_response_name, .fields = response_fields } });
}

fn buildWritableInput(
    allocator: std.mem.Allocator,
    ts: *TypeSystem,
    name: []const u8,
    object: schema.ObjectType,
) Error!void {
    const fields = try allocator.alloc(InputField, object.fields.count());
    for (object.fields.keys(), object.fields.values(), fields) |column, field, *out| {
        const scalar = try columnType(allocator, field);
        out.* = .{
            .name = column,
            .type = scalar,
            .null_elements = field.array,
        };
    }
    try ts.register(allocator, name, .{ .input_object = .{ .name = name, .fields = fields } });
}

fn buildScopedMutationFields(
    allocator: std.mem.Allocator,
    ts: *TypeSystem,
    writes: ScopedWrites,
    schema_model: *const schema.SchemaModel,
    collection_names: []const []const u8,
) Error!void {
    var fields: std.ArrayListUnmanaged(ObjectField) = .empty;
    for (collection_names) |name| {
        const grant = writes.get(name) orelse continue;
        const collection = schema_model.collections.get(name).?;
        const visible = schema_model.object_types.get(collection.object_type).?;
        const has_visible_key = collection.hasVisiblePrimaryKey(visible);
        if (has_visible_key and (grant.update != null or grant.delete)) {
            try buildPkColumnsInput(allocator, ts, name, collection, visible);
        }
        try buildMutationResponse(allocator, ts, name, grant.readable);
        if (grant.insert) |object| {
            try buildConflictInput(allocator, ts, name, collection, grant.update orelse .{});
            try buildWritableInput(allocator, ts, try concatName(allocator, "{s}_insert_input", .{name}), object);
            const procedure_name = try concatName(allocator, "insert_{s}", .{name});
            try fields.append(allocator, try buildProcedureField(allocator, ts, procedure_name, .{ .kind = .insert, .collection = name }));
            if (grant.readable) try appendInsertOne(allocator, &fields, ts, schema_model, name);
        }
        if (grant.update) |object| {
            try buildWritableInput(allocator, ts, try concatName(allocator, "{s}_set_input", .{name}), object);
            try buildUpdateOperatorInputs(allocator, ts, name, object);
            const procedure_name = try concatName(allocator, "update_{s}", .{name});
            try fields.append(allocator, try buildProcedureField(allocator, ts, procedure_name, .{ .kind = .update_where, .collection = name }));
            try appendUpdateMany(allocator, &fields, ts, schema_model, name);
            if (has_visible_key) {
                const by_pk = try concatName(allocator, "update_{s}_by_pk", .{name});
                try fields.append(allocator, try buildProcedureField(allocator, ts, by_pk, .{ .kind = .update_by_pk, .collection = name }));
            }
        }
        if (grant.delete) {
            const procedure_name = try concatName(allocator, "delete_{s}", .{name});
            try fields.append(allocator, try buildProcedureField(allocator, ts, procedure_name, .{ .kind = .delete_where, .collection = name }));
            if (has_visible_key) {
                const by_pk = try concatName(allocator, "delete_{s}_by_pk", .{name});
                try fields.append(allocator, try buildProcedureField(allocator, ts, by_pk, .{ .kind = .delete_by_pk, .collection = name }));
            }
        }
    }
    // The role's model already holds only the functions it may call.
    try appendFunctions(allocator, &fields, ts, schema_model, true, null);
    if (fields.items.len == 0) return;
    ts.mutation_type_name = "mutation_root";
    try ts.register(allocator, "mutation_root", .{ .object = .{ .name = "mutation_root", .fields = try fields.toOwnedSlice(allocator) } });
}

fn lessText(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Adds the relationship fields of every insert input: a row may bring the
/// rows it points at, and those that point at it, where they can be inserted.
fn linkNestedInserts(allocator: std.mem.Allocator, ts: *TypeSystem, model: *const schema.SchemaModel, collection_names: []const []const u8) Error!void {
    for (collection_names) |collection| {
        const input_name = try concatName(allocator, "{s}_insert_input", .{collection});
        const input = ts.get(input_name) orelse continue;
        const relationships = model.relationships.get(collection) orelse continue;
        var fields: std.ArrayListUnmanaged(InputField) = .empty;
        try fields.appendSlice(allocator, input.input_object.fields);
        const object = model.object_types.get(model.collections.get(collection).?.object_type).?;
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        var entries = relationships.keyIterator();
        while (entries.next()) |name| try names.append(allocator, name.*);
        std.mem.sort([]const u8, names.items, {}, lessText);
        for (names.items) |name| {
            const relationship = relationships.get(name).?;
            const target = relationship.target_collection;
            const data = try concatName(allocator, "{s}_insert_input", .{target});
            if (object.fields.contains(name) or !isGraphQLSafeName(name) or ts.get(data) == null) continue;
            const array = relationship.relationship_type == .array;
            const wrapper = try concatName(allocator, "{s}_{s}_rel_insert_input", .{ target, if (array) "arr" else "obj" });
            if (ts.get(wrapper) == null) {
                var parts: std.ArrayListUnmanaged(InputField) = .empty;
                try parts.append(allocator, .{ .name = "data", .type = try nonNull(allocator, if (array) try listOf(allocator, try nonNull(allocator, named(data))) else named(data)) });
                const conflict = try concatName(allocator, "{s}_on_conflict", .{target});
                if (ts.get(conflict) != null) try parts.append(allocator, .{ .name = "on_conflict", .type = named(conflict) });
                try ts.register(allocator, wrapper, .{ .input_object = .{ .name = wrapper, .fields = parts.items } });
            }
            try fields.append(allocator, .{ .name = name, .type = named(wrapper) });
        }
        ts.types.getPtr(input_name).?.input_object.fields = fields.items;
    }
}

/// Builds the full derived GraphQL type system from `schema_model` +
/// the auto-derived procedure registry, once, for the whole server's
/// lifetime -- see the `TypeSystem` doc comment.
pub fn build(allocator: std.mem.Allocator, schema_model: *const schema.SchemaModel) Error!TypeSystem {
    return published(allocator, schema_model, try buildInternal(allocator, schema_model, null, .{}));
}

pub fn buildReadOnly(allocator: std.mem.Allocator, schema_model: *const schema.SchemaModel, aggregate_collections: []const []const u8) Error!TypeSystem {
    return published(allocator, schema_model, try buildInternal(allocator, schema_model, aggregate_collections, .{}));
}

pub const ScopedWrites = std.StringHashMapUnmanaged(struct {
    insert: ?schema.ObjectType = null,
    update: ?schema.ObjectType = null,
    delete: bool = false,
    /// False for a role that writes the collection but reads nothing from it.
    readable: bool = true,
});

fn readable(writes: ScopedWrites, collection: []const u8) bool {
    const grant = writes.get(collection) orelse return true;
    return grant.readable;
}

pub fn buildScoped(
    allocator: std.mem.Allocator,
    schema_model: *const schema.SchemaModel,
    aggregate_collections: []const []const u8,
    writes: ScopedWrites,
) Error!TypeSystem {
    return published(allocator, schema_model, try buildInternal(allocator, schema_model, aggregate_collections, writes));
}

/// Gives renamed root fields their published names.
fn published(allocator: std.mem.Allocator, schema_model: *const schema.SchemaModel, built: TypeSystem) Error!TypeSystem {
    var ts = built;
    if (schema_model.root_names.count() == 0) return ts;
    for ([_]?[]const u8{ ts.query_type_name, ts.mutation_type_name, ts.subscription_type_name }) |root| {
        const definition = ts.types.getPtr(root orelse continue) orelse continue;
        const fields = try allocator.dupe(ObjectField, definition.object.fields);
        for (fields) |*field| {
            const renamed = schema_model.root_names.get(field.name) orelse continue;
            try ts.root_names.put(allocator, renamed, field.name);
            field.name = renamed;
        }
        try graphql_types.distinct(allocator, fields);
        definition.object.fields = fields;
    }
    return ts;
}

fn renamedRef(allocator: std.mem.Allocator, ref: TypeRef, old: []const u8, new: []const u8) Error!TypeRef {
    switch (ref) {
        .named => |name| return named(if (std.mem.eql(u8, name, old)) new else name),
        .list => |inner| return listOf(allocator, try renamedRef(allocator, inner.*, old, new)),
        .non_null => |inner| return nonNull(allocator, try renamedRef(allocator, inner.*, old, new)),
    }
}

fn renameArguments(allocator: std.mem.Allocator, arguments: []const FieldArgument, old: []const u8, new: []const u8) Error![]const FieldArgument {
    const out = try allocator.dupe(FieldArgument, arguments);
    for (out) |*argument| argument.type = try renamedRef(allocator, argument.type, old, new);
    return out;
}

/// Gives a type another name, and every reference to it.
fn renameType(allocator: std.mem.Allocator, ts: *TypeSystem, old: []const u8, new: []const u8) Error!void {
    for (ts.types.values()) |*definition| switch (definition.*) {
        .object, .interface => |*object| {
            const fields = try allocator.dupe(ObjectField, object.fields);
            for (fields) |*field| {
                field.type = try renamedRef(allocator, field.type, old, new);
                field.arguments = try renameArguments(allocator, field.arguments, old, new);
            }
            object.fields = fields;
        },
        .input_object => |*input| {
            const fields = try allocator.dupe(InputField, input.fields);
            for (fields) |*field| field.type = try renamedRef(allocator, field.type, old, new);
            input.fields = fields;
        },
        else => {},
    };
    const removed = ts.types.fetchOrderedRemove(old) orelse return;
    var definition = removed.value;
    switch (definition) {
        .input_object => |*input| input.name = new,
        .enum_ => |*values| values.name = new,
        else => {},
    }
    try ts.register(allocator, new, definition);
}

/// The `args` argument of a function that takes any, registering its type.
fn argsArgument(allocator: std.mem.Allocator, ts: *TypeSystem, input_name: []const u8, declared: []const schema.Function.Argument, mark_required: bool) Error!?FieldArgument {
    if (declared.len == 0) return null;
    const inputs = try allocator.alloc(InputField, declared.len);
    var required = false;
    for (declared, inputs) |argument, *input| {
        var value_type = try operandScalar(allocator, ts, argument.scalar_type);
        // As v2: a native query's argument says when it must be given.
        if (mark_required and !argument.has_default) value_type = try nonNull(allocator, value_type);
        input.* = .{ .name = argument.name, .type = value_type };
        required = required or !argument.has_default;
    }
    try ts.register(allocator, input_name, .{ .input_object = .{ .name = input_name, .fields = inputs } });
    return .{ .name = "args", .type = if (required) try nonNull(allocator, named(input_name)) else named(input_name) };
}

/// The root fields of tracked functions: query ones, or mutation ones.
fn appendFunctions(allocator: std.mem.Allocator, fields: *std.ArrayListUnmanaged(ObjectField), ts: *TypeSystem, schema_model: *const schema.SchemaModel, mutation: bool, scoped: ?[]const []const u8) Error!void {
    for (schema_model.functions.keys(), schema_model.functions.values()) |name, function| {
        const root = function.root_fields.function orelse name;
        if (function.mutation != mutation or !isGraphQLSafeName(root)) continue;
        var arguments: std.ArrayListUnmanaged(FieldArgument) = .empty;
        const input_name = if (function.template == null)
            try concatName(allocator, "{s}_args", .{name})
        else
            try concatName(allocator, "{s}_arguments", .{name});
        if (try argsArgument(allocator, ts, input_name, function.arguments, function.template != null)) |argument|
            try arguments.append(allocator, argument);
        try arguments.appendSlice(allocator, try collectionArguments(allocator, ts, function.collection));
        const row = named(function.collection);
        try fields.append(allocator, .{
            .name = root,
            .type = if (function.returns_set) try nonNull(allocator, try listOf(allocator, try nonNull(allocator, row))) else row,
            .arguments = arguments.items,
        });
        if (mutation or function.template != null or !aggregatesAllowed(scoped, function.collection)) continue;
        try fields.append(allocator, .{
            .name = function.root_fields.function_aggregate orelse try concatName(allocator, "{s}_aggregate", .{name}),
            .type = try nonNull(allocator, named(try concatName(allocator, "{s}_aggregate", .{function.collection}))),
            .arguments = arguments.items,
        });
    }
}

fn aggregatesAllowed(scoped: ?[]const []const u8, collection: []const u8) bool {
    for (scoped orelse return true) |name| {
        if (std.mem.eql(u8, name, collection)) return true;
    }
    return false;
}

fn buildInternal(allocator: std.mem.Allocator, schema_model: *const schema.SchemaModel, scoped: ?[]const []const u8, writes: ScopedWrites) Error!TypeSystem {
    var ts = TypeSystem{};

    var scalar_it = schema_model.scalar_types.keyIterator();
    while (scalar_it.next()) |name| {
        try ts.register(allocator, name.*, if (schema_model.enum_types.get(name.*)) |values|
            .{ .enum_ = .{ .name = name.*, .values = values } }
        else
            .{ .scalar = name.* });
    }
    var listed = schema_model.scalar_types.iterator();
    while (listed.next()) |entry| if (entry.value_ptr.lists) try ts.open_scalars.put(allocator, entry.key_ptr.*, {});
    try ts.register(allocator, "order_by", .{ .enum_ = .{ .name = "order_by", .values = std.meta.fieldNames(ndc_ir.OrderDirection) } });

    const collection_names = try sortedKeys(allocator, @TypeOf(schema_model.collections), schema_model.collections);

    for (collection_names) |collection_name| {
        const collection = schema_model.collections.get(collection_name).?;
        const object = schema_model.object_types.get(collection.object_type) orelse continue;
        for (object.fields.values()) |field| {
            if (field.array) try ensureArrayComparisonExpType(allocator, &ts, field) else try ensureComparisonExpType(allocator, &ts, field.scalar_type);
        }
    }

    for (collection_names) |collection_name| {
        const collection = schema_model.collections.get(collection_name).?;
        const object = schema_model.object_types.get(collection.object_type) orelse continue;
        if (readable(writes, collection_name)) try buildSelectColumnEnum(allocator, &ts, collection_name, object);
    }

    for (collection_names) |collection_name| {
        const collection = schema_model.collections.get(collection_name).?;
        const object_type = schema_model.object_types.get(collection.object_type) orelse schema.ObjectType{};

        if (readable(writes, collection_name)) try buildObjectType(allocator, &ts, schema_model, collection_name, object_type, scoped);
        try buildBoolExp(allocator, &ts, schema_model, collection_name, object_type, scoped);
        if (aggregatesAllowed(scoped, collection_name)) try buildAggregateBoolExp(allocator, &ts, collection_name, object_type);
        try buildOrderBy(allocator, &ts, schema_model, collection_name, object_type, scoped);
        if (scoped == null and !collection.read_only) {
            try buildMutationInputs(allocator, &ts, collection_name, object_type);
            try buildConflictInput(allocator, &ts, collection_name, collection, object_type);
            try buildMutationResponse(allocator, &ts, collection_name, true);
            try buildPkColumnsInput(allocator, &ts, collection_name, collection, object_type);
        }
        if (aggregatesAllowed(scoped, collection_name)) {
            if (!schema_model.collections.get(collection_name).?.logical) {
                try buildAggregateTypes(allocator, &ts, collection_name, object_type);
                try buildAggregateOrderBy(allocator, &ts, collection_name, object_type);
            }
        }
    }

    var query_fields: std.ArrayListUnmanaged(ObjectField) = .empty;
    var live_fields: std.ArrayListUnmanaged(ObjectField) = .empty;
    for (collection_names) |collection_name| {
        const collection = schema_model.collections.get(collection_name).?;
        if (collection.logical or !readable(writes, collection_name)) continue;
        const rows: ObjectField = .{
            .name = collection_name,
            .type = try nonNull(allocator, try listOf(allocator, try nonNull(allocator, named(collection_name)))),
            .arguments = try collectionArguments(allocator, &ts, collection_name),
        };
        if (collection.roots.select) try query_fields.append(allocator, rows);
        if (collection.live_roots.select) try live_fields.append(allocator, rows);
        const stream = try concatName(allocator, "{s}" ++ schema.stream_suffix, .{collection_name});
        // A table or function of that name keeps it.
        if (collection.live_roots.stream and !schema_model.collections.contains(stream) and schema_model.functionRoot(stream) == null)
            try live_fields.append(allocator, .{ .name = stream, .type = rows.type, .arguments = try streamArguments(allocator, &ts, schema_model, collection_name) });
        if (aggregatesAllowed(scoped, collection_name)) {
            const name = try concatName(allocator, "{s}_aggregate", .{collection_name});
            const aggregate: ObjectField = .{ .name = name, .type = try nonNull(allocator, named(name)), .arguments = rows.arguments };
            if (collection.roots.aggregate) try query_fields.append(allocator, aggregate);
            if (collection.live_roots.aggregate) try live_fields.append(allocator, aggregate);
        }
        const by_pk = try concatName(allocator, "{s}" ++ schema.by_pk_suffix, .{collection_name});
        if (schema.primaryKeyCollection(schema_model, by_pk) != null) {
            const object = schema_model.object_types.get(collection.object_type).?;
            const args = try allocator.alloc(FieldArgument, collection.primary_key.len);
            for (collection.primary_key, args) |column, *arg| {
                arg.* = .{
                    .name = column,
                    .type = try nonNull(allocator, try columnType(allocator, object.fields.get(column).?)),
                };
            }
            const row: ObjectField = .{ .name = by_pk, .type = named(collection_name), .arguments = args };
            if (collection.roots.by_pk) try query_fields.append(allocator, row);
            if (collection.live_roots.by_pk) try live_fields.append(allocator, row);
        }
    }
    const tables = query_fields.items.len;
    try appendFunctions(allocator, &query_fields, &ts, schema_model, false, scoped);
    try live_fields.appendSlice(allocator, query_fields.items[tables..]);
    if (live_fields.items.len != 0) {
        ts.subscription_type_name = "subscription_root";
        try ts.register(allocator, "subscription_root", .{ .object = .{ .name = "subscription_root", .fields = try live_fields.toOwnedSlice(allocator) } });
    }
    // A query type may not be empty. v2 publishes the same placeholder.
    if (query_fields.items.len == 0 and scoped != null)
        try query_fields.append(allocator, .{ .name = "no_queries_available", .type = try nonNull(allocator, named("String")) });
    try ts.register(allocator, ts.query_type_name, .{ .object = .{ .name = ts.query_type_name, .fields = try query_fields.toOwnedSlice(allocator) } });

    for (collection_names) |collection_name| {
        if (!schema_model.collections.get(collection_name).?.logical) continue;
        try renameType(allocator, &ts, try concatName(allocator, "{s}_bool_exp", .{collection_name}), try concatName(allocator, "{s}_bool_exp_bool_exp", .{collection_name}));
        try renameType(allocator, &ts, try concatName(allocator, "{s}_select_column", .{collection_name}), try concatName(allocator, "{s}_enum_name", .{collection_name}));
    }

    if (scoped != null) {
        try buildScopedMutationFields(allocator, &ts, writes, schema_model, collection_names);
        try linkNestedInserts(allocator, &ts, schema_model, collection_names);
        return ts;
    }

    const procedure_names = try schema.listProcedureNames(allocator, schema_model);
    var writing_functions = false;
    for (schema_model.functions.values()) |function| writing_functions = writing_functions or function.mutation;
    if (procedure_names.len > 0 or writing_functions) {
        var mutation_fields: std.ArrayListUnmanaged(ObjectField) = .empty;
        for (procedure_names) |procedure_name| {
            const procedure = try schema.resolveProcedure(schema_model, procedure_name);
            try mutation_fields.append(allocator, try buildProcedureField(allocator, &ts, procedure_name, procedure));
            if (procedure.kind == .insert)
                try appendInsertOne(allocator, &mutation_fields, &ts, schema_model, procedure.collection);
        }
        for (collection_names) |collection_name| {
            if (schema_model.collections.get(collection_name).?.read_only) continue;
            for ([_][]const u8{ "update", "delete" }) |prefix| {
                const name = try concatName(allocator, "{s}_{s}", .{ prefix, collection_name });
                const procedure = try schema.resolveProcedure(schema_model, name);
                if (procedure.kind != .update_where and procedure.kind != .delete_where) continue;
                try mutation_fields.append(allocator, try buildProcedureField(allocator, &ts, name, procedure));
                if (procedure.kind == .update_where)
                    try appendUpdateMany(allocator, &mutation_fields, &ts, schema_model, collection_name);
            }
        }
        try appendFunctions(allocator, &mutation_fields, &ts, schema_model, true, scoped);
        ts.mutation_type_name = "mutation_root";
        try ts.register(allocator, "mutation_root", .{ .object = .{ .name = "mutation_root", .fields = try mutation_fields.toOwnedSlice(allocator) } });
        try linkNestedInserts(allocator, &ts, schema_model, collection_names);
    }

    return ts;
}

fn testSchema(allocator: std.mem.Allocator) !schema.SchemaModel {
    var model = try schema.buildSchemaModel(allocator, .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "artist" },
            .{ .schema_name = "public", .table_name = "album" },
        },
        .columns = &.{
            .{ .table_name = "artist", .column_name = "artist_id", .pg_type = "integer", .nullable = false, .has_default = true },
            .{ .table_name = "artist", .column_name = "name", .pg_type = "text", .nullable = false },
            .{ .table_name = "album", .column_name = "album_id", .pg_type = "integer", .nullable = false, .has_default = true },
            .{ .table_name = "album", .column_name = "title", .pg_type = "text", .nullable = false },
            .{ .table_name = "album", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
        },
        .primary_keys = &.{
            .{ .table_name = "artist", .column_name = "artist_id" },
            .{ .table_name = "album", .column_name = "album_id" },
        },
        .foreign_keys = &.{
            .{ .constraint_name = "album_artist_id_fkey", .table_name = "album", .column_name = "artist_id", .foreign_table_name = "artist", .foreign_column_name = "artist_id" },
        },
    });
    _ = &model;
    return model;
}

test "build derives an object type with column and relationship fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try build(allocator, &schema_model);

    const album = ts.get("album").?.object;
    var found_title = false;
    for (album.fields) |f| {
        if (std.mem.eql(u8, f.name, "title")) found_title = true;
    }
    try std.testing.expect(found_title);

    var found_artist = false;
    for (album.fields) |f| {
        if (std.mem.eql(u8, f.name, "artist")) {
            found_artist = true;
            try std.testing.expect(f.type == .non_null); // artist_id is NOT NULL -> non-null object relationship
        }
    }
    try std.testing.expect(found_artist);

    const artist = ts.get("artist").?.object;
    var found_reverse = false;
    for (artist.fields) |f| {
        if (std.mem.eql(u8, f.name, "album_by_artist_id")) {
            found_reverse = true;
            try std.testing.expect(f.type == .non_null);
            try std.testing.expect(f.type.non_null.* == .list);
        }
    }
    try std.testing.expect(found_reverse);
}

test "build derives bool_exp, order_by, and mutation input types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try build(allocator, &schema_model);

    try std.testing.expect(ts.get("album_bool_exp") != null);
    try std.testing.expect(ts.get("album_order_by") != null);
    try std.testing.expect(ts.get("Int_comparison_exp") != null);
    try std.testing.expect(ts.get("String_comparison_exp") != null);

    const insert_input = ts.get("album_insert_input").?.input_object;
    var album_id_optional = false;
    for (insert_input.fields) |f| {
        if (std.mem.eql(u8, f.name, "album_id")) album_id_optional = (f.type == .named); // has_default -> optional (not non_null)
    }
    try std.testing.expect(album_id_optional);

    try std.testing.expect(ts.get("album_pk_columns_input") != null);
}

test "build derives aggregate field types with one nullable field per column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try build(allocator, &schema_model);

    const aggregate_fields = ts.get("album_aggregate_fields").?.object;
    var has_count = false;
    var has_max = false;
    for (aggregate_fields.fields) |f| {
        if (std.mem.eql(u8, f.name, "count")) has_count = true;
        if (std.mem.eql(u8, f.name, "max")) has_max = true;
    }
    try std.testing.expect(has_count);
    try std.testing.expect(has_max);

    const max_fields = ts.get("album_max_fields").?.object;
    var has_title = false;
    for (max_fields.fields) |f| {
        if (std.mem.eql(u8, f.name, "title")) {
            has_title = true;
            try std.testing.expect(f.type == .named); // nullable even though title is NOT NULL on the base table
        }
    }
    try std.testing.expect(has_title);
}

test "build derives query_root and mutation_root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try build(allocator, &schema_model);

    const query_root = ts.get(ts.query_type_name).?.object;
    var has_album_field = false;
    var has_album_aggregate = false;
    for (query_root.fields) |f| {
        if (std.mem.eql(u8, f.name, "album")) has_album_field = true;
        if (std.mem.eql(u8, f.name, "album_aggregate")) has_album_aggregate = true;
    }
    try std.testing.expect(has_album_field);
    try std.testing.expect(has_album_aggregate);

    try std.testing.expect(ts.mutation_type_name != null);
    const mutation_root = ts.get(ts.mutation_type_name.?).?.object;
    var has_insert_album = false;
    for (mutation_root.fields) |f| {
        if (std.mem.eql(u8, f.name, "insert_album")) has_insert_album = true;
    }
    try std.testing.expect(has_insert_album);
}
