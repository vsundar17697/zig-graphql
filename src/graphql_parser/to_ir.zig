const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const ast = @import("graphql").ast;
const request = @import("graphql").request;

pub const Error = request.Error || error{
    UnknownCollection,
    UnknownRelationship,
    UnknownOperator,
    UnknownAggregateField,
    InvalidOrderDirection,
    InvalidDistinctOrder,
    InvalidPrimaryKeyArgument,
    InvalidArgumentType,
    UnsupportedComparisonValue,
    NotAQueryDocument,
    NotAMutationDocument,
    UnsupportedReturningField,
    ExpectedSingleRootField,
    ExpectedOneCursorColumn,
};

fn expectInt(value: ast.Value) Error!i64 {
    return switch (value) {
        .int => |i| i,
        else => Error.InvalidArgumentType,
    };
}

fn expectObject(value: ast.Value) Error![]const ast.ObjectField {
    return switch (value) {
        .object => |o| o,
        else => Error.InvalidArgumentType,
    };
}

fn expectList(value: ast.Value) Error![]const ast.Value {
    return switch (value) {
        .list => |l| l,
        else => Error.InvalidArgumentType,
    };
}

fn expectBool(value: ast.Value) Error!bool {
    return switch (value) {
        .boolean => |b| b,
        else => Error.InvalidArgumentType,
    };
}

pub fn toJsonValue(allocator: std.mem.Allocator, value: ast.Value) Error!std.json.Value {
    return switch (value) {
        .int => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .decimal => |text| .{ .number_string = text },
        .string => |s| .{ .string = s },
        .boolean => |b| .{ .bool = b },
        .null_ => .null,
        .enum_ => |e| .{ .string = e },
        .list => |items| blk: {
            var arr = std.json.Array.init(allocator);
            for (items) |item| try arr.append(try toJsonValue(allocator, item));
            break :blk .{ .array = arr };
        },
        .object => |fields| blk: {
            var obj: std.json.ObjectMap = .empty;
            for (fields) |f| {
                const entry = try obj.getOrPut(allocator, f.name);
                if (entry.found_existing) return Error.InvalidArgumentType;
                entry.value_ptr.* = try toJsonValue(allocator, f.value);
            }
            break :blk .{ .object = obj };
        },
        .variable => unreachable, // Request resolution substitutes variables.
    };
}

fn lowerComparison(allocator: std.mem.Allocator, target: ndc_ir.ComparisonTarget, op_field: ast.ObjectField) Error!ndc_ir.Expression {
    if (std.mem.eql(u8, op_field.name, "_is_null")) {
        const want_null = try expectBool(op_field.value);
        const base = ndc_ir.Expression{ .unary_op = .{ .column = target, .operator = .is_null } };
        if (want_null) return base;
        const boxed = try allocator.create(ndc_ir.Expression);
        boxed.* = base;
        return .{ .not_ = boxed };
    }

    const op = ndc_ir.binaryOperatorFromName(op_field.name) orelse return Error.UnknownOperator;
    const scalar = try toJsonValue(allocator, op_field.value);
    return .{ .binary_op = .{ .column = target, .operator = op, .value = .{ .scalar = scalar } } };
}

/// Lowers a `where`-shaped GraphQL object (`{Col: {_op: val}, _and: [...], ...}`)
/// into a single Expression, ANDing together every clause the object contains
/// (multiple operators on one column, or multiple columns, all combine with AND).
///
/// `collection` is whatever collection the fields in `fields` are relative to
/// -- the query's own collection at the top level, or a relationship's target
/// collection once recursing into a relationship-keyed clause (`{albums: {...}}`).
/// The query relationship map is local to its collection. Deeper filters
/// resolve relationships against the schema of their current collection.
fn lowerWhereObject(allocator: std.mem.Allocator, query: *ndc_ir.Query, schema_model: *const schema.SchemaModel, collection: []const u8, fields: []const ast.ObjectField, reject_empty_column_filters: bool) Error!ndc_ir.Expression {
    var clauses: std.ArrayListUnmanaged(ndc_ir.Expression) = .empty;

    for (fields) |field| {
        if (std.mem.eql(u8, field.name, "_and")) {
            const list = try expectList(field.value);
            const exprs = try allocator.alloc(ndc_ir.Expression, list.len);
            for (list, exprs) |item, *out| out.* = try lowerWhereObject(allocator, query, schema_model, collection, try expectObject(item), reject_empty_column_filters);
            try clauses.append(allocator, .{ .and_ = exprs });
        } else if (std.mem.eql(u8, field.name, "_or")) {
            const list = try expectList(field.value);
            const exprs = try allocator.alloc(ndc_ir.Expression, list.len);
            for (list, exprs) |item, *out| out.* = try lowerWhereObject(allocator, query, schema_model, collection, try expectObject(item), reject_empty_column_filters);
            try clauses.append(allocator, .{ .or_ = exprs });
        } else if (std.mem.eql(u8, field.name, "_not")) {
            const boxed = try allocator.create(ndc_ir.Expression);
            boxed.* = try lowerWhereObject(allocator, query, schema_model, collection, try expectObject(field.value), reject_empty_column_filters);
            try clauses.append(allocator, .{ .not_ = boxed });
        } else if (relationshipNamed(schema_model, collection, field.name)) |rel| {
            // Relationship-keyed clause: {albums: {Title: {_eq: "X"}}} -> exists(related: "albums", ...).
            // Checked before treating `field.name` as a column -- a schema where a
            // relationship and a column share a name would resolve to the
            // relationship, a documented precedence rather than an error.
            const boxed = try allocator.create(ndc_ir.Expression);
            boxed.* = try lowerWhereObject(allocator, query, schema_model, rel.target_collection, try expectObject(field.value), reject_empty_column_filters);
            try clauses.append(allocator, .{ .exists = .{
                .in_collection = .{ .related = .{ .relationship = field.name } },
                .predicate = boxed,
            } });
            if (std.mem.eql(u8, query.collection, collection)) try query.relationships.put(allocator, field.name, rel);
        } else if (aggregatedRelationship(schema_model, collection, field.name)) |name| {
            const rel = relationshipNamed(schema_model, collection, name).?;
            for (try expectObject(field.value)) |operation| {
                try clauses.append(allocator, try lowerAggregateFilter(allocator, query, schema_model, rel.target_collection, name, operation, reject_empty_column_filters));
            }
            if (std.mem.eql(u8, query.collection, collection)) try query.relationships.put(allocator, name, rel);
        } else if (extensionMeasure(schema_model, collection, field.name)) |found| {
            const given = try expectObject(field.value);
            const target = try measuredTarget(allocator, field.name, found, given);
            var compared = false;
            for (given) |part| {
                if (part.name[0] != '_') continue;
                compared = true;
                try clauses.append(allocator, try lowerComparison(allocator, target, part));
            }
            // A distance beside nothing would be a filter that keeps every row.
            if (!compared) return Error.InvalidArgumentType;
        } else if (extensionFilter(schema_model, collection, field.name)) |column| {
            try clauses.append(allocator, .{ .unary_op = .{
                .column = .{ .name = column, .measured = .{ .name = field.name, .value = try toJsonValue(allocator, field.value) } },
                .operator = .holds,
            } });
        } else {
            const comparisons = try expectObject(field.value);
            if (reject_empty_column_filters and comparisons.len == 0) return Error.InvalidArgumentType;
            for (comparisons) |op_field| {
                if (!std.mem.eql(u8, op_field.name, "_cast")) {
                    try clauses.append(allocator, try lowerComparison(allocator, .{ .name = field.name }, op_field));
                    continue;
                }
                for (try expectObject(op_field.value)) |cast| {
                    const spatial = std.mem.eql(u8, cast.name, "geometry") or std.mem.eql(u8, cast.name, "geography");
                    if (!spatial and !std.mem.eql(u8, cast.name, "String")) return Error.UnknownOperator;
                    for (try expectObject(cast.value)) |inner|
                        try clauses.append(allocator, try lowerComparison(allocator, if (spatial)
                            .{ .name = field.name, .cast_to = cast.name }
                        else
                            .{ .name = field.name, .as_text = true }, inner));
                }
            }
        }
    }

    if (clauses.items.len == 1) return clauses.items[0];
    return .{ .and_ = try clauses.toOwnedSlice(allocator) };
}

fn columnsOf(model: *const schema.SchemaModel, collection: []const u8) ?*const schema.ObjectType {
    return model.object_types.getPtr((model.collections.get(collection) orelse return null).object_type);
}

/// The column that a filter of an extension, `<column>_<filter>`, is on.
fn extensionFilter(model: *const schema.SchemaModel, collection: []const u8, key: []const u8) ?[]const u8 {
    const object = columnsOf(model, collection) orelse return null;
    if (object.fields.contains(key)) return null;
    return (schema.extension.filterNamed(object, key) orelse return null).column;
}

fn extensionMeasure(model: *const schema.SchemaModel, collection: []const u8, key: []const u8) ?schema.extension.Found {
    const object = columnsOf(model, collection) orelse return null;
    if (object.fields.contains(key)) return null;
    return schema.extension.measureNamed(object, key);
}

/// `{to: …, by: …}`, whatever else the object says.
fn measuredTarget(allocator: std.mem.Allocator, name: []const u8, found: schema.extension.Found, given: []const ast.ObjectField) Error!ndc_ir.ComparisonTarget {
    var measured: ndc_ir.Measured = .{ .name = name };
    for (given) |part| {
        if (std.mem.eql(u8, part.name, "by")) {
            measured.method = try methodName(part.value);
        } else if (std.mem.eql(u8, part.name, found.measure.argument)) {
            measured.value = try toJsonValue(allocator, part.value);
        } else if (part.name[0] != '_' and !std.mem.eql(u8, part.name, "direction")) return Error.InvalidArgumentType;
    }
    if (measured.value == .null and found.measure.argument.len != 0) return Error.InvalidArgumentType;
    return .{ .name = found.column, .measured = measured };
}

fn methodName(value: ?ast.Value) Error![]const u8 {
    return switch (value orelse return "") {
        .null_ => "",
        .enum_, .string => |name| name,
        else => Error.InvalidArgumentType,
    };
}

/// The array relationship a filter key `<name>_aggregate` summarizes.
fn aggregatedRelationship(schema_model: *const schema.SchemaModel, collection: []const u8, key: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, key, aggregate_suffix)) return null;
    const name = key[0 .. key.len - aggregate_suffix.len];
    const rel = relationshipNamed(schema_model, collection, name) orelse return null;
    return if (rel.relationship_type == .array) name else null;
}

fn lowerAggregateFilter(
    allocator: std.mem.Allocator,
    query: *ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
    target: []const u8,
    relationship: []const u8,
    operation: ast.ObjectField,
    reject_empty_column_filters: bool,
) Error!ndc_ir.Expression {
    var out: ndc_ir.AggregateExists = .{
        .relationship = relationship,
        .function = std.meta.stringToEnum(@FieldType(ndc_ir.AggregateExists, "function"), operation.name) orelse return Error.UnknownAggregateField,
        .condition = try allocator.create(ndc_ir.Expression),
    };
    var comparisons: std.ArrayListUnmanaged(ndc_ir.Expression) = .empty;
    var compared = false;
    for (try expectObject(operation.value)) |argument| {
        if (argument.value == .null_) continue;
        if (std.mem.eql(u8, argument.name, "predicate")) {
            compared = true;
            for (try expectObject(argument.value)) |comparison|
                try comparisons.append(allocator, try lowerComparison(allocator, .{ .name = ndc_ir.aggregate_value }, comparison));
        } else if (std.mem.eql(u8, argument.name, "filter")) {
            const filter = try allocator.create(ndc_ir.Expression);
            filter.* = try lowerWhereObject(allocator, query, schema_model, target, try expectObject(argument.value), reject_empty_column_filters);
            out.filter = filter;
        } else if (std.mem.eql(u8, argument.name, "distinct")) {
            out.distinct = try expectBool(argument.value);
        } else if (std.mem.eql(u8, argument.name, "arguments")) {
            out.columns = try lowerDistinctOn(allocator, argument.value);
        } else return Error.InvalidArgumentType;
    }
    if (!compared or (out.function != .count and out.columns.len != 1)) return Error.InvalidArgumentType;
    out.condition.* = .{ .and_ = try comparisons.toOwnedSlice(allocator) };
    return .{ .aggregate = out };
}

fn relationshipNamed(schema_model: *const schema.SchemaModel, collection: []const u8, name: []const u8) ?ndc_ir.Relationship {
    const collection_relationships = schema_model.relationships.get(collection) orelse return null;
    return collection_relationships.get(name);
}

fn lowerOrderBy(allocator: std.mem.Allocator, value: ast.Value, model: *const schema.SchemaModel, collection: []const u8) Error![]ndc_ir.OrderByElement {
    var elements: std.ArrayListUnmanaged(ndc_ir.OrderByElement) = .empty;
    errdefer elements.deinit(allocator);
    // The GraphQL argument is a list. A single input object is coerced into
    // a one-element list, as in Hasura queries and GraphQL list coercion.
    switch (value) {
        .null_ => {},
        .object => |fields| try appendOrderFields(allocator, &elements, fields, model, collection, &.{}),
        .list => |items| for (items) |item| {
            try appendOrderFields(allocator, &elements, try expectObject(item), model, collection, &.{});
        },
        else => return Error.InvalidArgumentType,
    }
    return elements.toOwnedSlice(allocator);
}

fn lowerDistinctOn(allocator: std.mem.Allocator, value: ast.Value) Error![]const []const u8 {
    if (value == .null_) return &.{};
    const values = if (value == .list) value.list else &.{value};
    const columns = try allocator.alloc([]const u8, values.len);
    errdefer allocator.free(columns);
    for (values, columns) |item, *column| {
        column.* = switch (item) {
            .enum_, .string => |name| name,
            else => return Error.InvalidArgumentType,
        };
    }
    return columns;
}

fn appendOrderFields(
    allocator: std.mem.Allocator,
    elements: *std.ArrayListUnmanaged(ndc_ir.OrderByElement),
    fields: []const ast.ObjectField,
    model: *const schema.SchemaModel,
    collection: []const u8,
    path: []const []const u8,
) Error!void {
    if (path.len >= 64) return Error.InvalidArgumentType;
    for (fields) |field| {
        if (field.value == .object) {
            if (relationshipNamed(model, collection, field.name)) |rel| {
                if (rel.relationship_type == .object) {
                    const child_path = try appendOrderPath(allocator, path, field.name);
                    try appendOrderFields(allocator, elements, field.value.object, model, rel.target_collection, child_path);
                    continue;
                }
            }
            if (extensionMeasure(model, collection, field.name)) |found| {
                var element: ndc_ir.OrderByElement = .{
                    .target = .{ .name = found.column, .path = path },
                    .direction = if (found.measure.highest_first) .desc_nulls_last else .asc,
                };
                element.target.measured = (try measuredTarget(allocator, field.name, found, field.value.object)).measured;
                for (field.value.object) |part| {
                    if (part.name[0] == '_') return Error.InvalidArgumentType;
                    if (std.mem.eql(u8, part.name, "direction")) element.direction = (try orderDirection(part.value)) orelse element.direction;
                }
                try elements.append(allocator, element);
                continue;
            }
            const suffix = "_aggregate";
            if (!std.mem.endsWith(u8, field.name, suffix)) return Error.UnknownRelationship;
            const name = field.name[0 .. field.name.len - suffix.len];
            const rel = relationshipNamed(model, collection, name) orelse return Error.UnknownRelationship;
            if (rel.relationship_type != .array) return Error.InvalidArgumentType;
            const child_path = try appendOrderPath(allocator, path, name);
            try appendAggregateOrderFields(allocator, elements, field.value.object, child_path);
            continue;
        }
        const direction = (try orderDirection(field.value)) orelse continue;
        try elements.append(allocator, .{ .target = .{ .name = field.name, .path = path }, .direction = direction });
    }
}

fn appendOrderPath(allocator: std.mem.Allocator, path: []const []const u8, name: []const u8) Error![]const []const u8 {
    const child_path = try allocator.alloc([]const u8, path.len + 1);
    @memcpy(child_path[0..path.len], path);
    child_path[path.len] = name;
    return child_path;
}

fn orderDirection(value: ast.Value) Error!?ndc_ir.OrderDirection {
    const name = switch (value) {
        .null_ => return null,
        .enum_, .string => |name| name,
        else => return Error.InvalidArgumentType,
    };
    return std.meta.stringToEnum(ndc_ir.OrderDirection, name) orelse Error.InvalidOrderDirection;
}

fn appendAggregateOrderFields(allocator: std.mem.Allocator, elements: *std.ArrayListUnmanaged(ndc_ir.OrderByElement), fields: []const ast.ObjectField, path: []const []const u8) Error!void {
    for (fields) |field| {
        if (field.value == .null_) continue;
        const function = std.meta.stringToEnum(ndc_ir.OrderAggregate, field.name) orelse return Error.UnknownAggregateField;
        if (function == .column_count) return Error.UnknownAggregateField;
        if (function == .count) {
            try elements.append(allocator, .{
                .target = .{ .name = "", .path = path },
                .direction = (try orderDirection(field.value)).?,
                .aggregate = function,
            });
        } else {
            for (try expectObject(field.value)) |column| {
                const direction = (try orderDirection(column.value)) orelse continue;
                try elements.append(allocator, .{
                    .target = .{ .name = column.name, .path = path },
                    .direction = direction,
                    .aggregate = function,
                });
            }
        }
    }
}

/// Lowers one GraphQL field (and recursively, its selection set) into an
/// ndc_ir.Query rooted at `collection`. Used for both the document's root
/// field and, recursively, every relationship field's nested selection.
fn lowerField(allocator: std.mem.Allocator, field: ast.Field, collection: []const u8, schema_model: *const schema.SchemaModel) Error!ndc_ir.Query {
    if (!schema_model.collections.contains(collection)) return Error.UnknownCollection;

    var query = ndc_ir.Query{ .collection = collection, .include_empty_rows = true };

    for (field.arguments) |arg| {
        if (arg.value == .null_) continue;
        if (std.mem.eql(u8, arg.name, "where")) {
            query.predicate = try lowerWhereObject(allocator, &query, schema_model, collection, try expectObject(arg.value), false);
        } else if (std.mem.eql(u8, arg.name, "order_by")) {
            query.order_by = try lowerOrderBy(allocator, arg.value, schema_model, collection);
        } else if (std.mem.eql(u8, arg.name, "distinct_on")) {
            query.distinct_on = try lowerDistinctOn(allocator, arg.value);
        } else if (std.mem.eql(u8, arg.name, "limit")) {
            query.limit = std.math.cast(u32, try expectInt(arg.value)) orelse return Error.InvalidArgumentType;
        } else if (std.mem.eql(u8, arg.name, "offset")) {
            query.offset = std.math.cast(u32, try expectInt(arg.value)) orelse return Error.InvalidArgumentType;
        }
    }

    if (!query.distinctOrderMatches()) return Error.InvalidDistinctOrder;

    for (field.selection_set) |sub_field| {
        // `__typename` is a synthetic GraphQL field, not a real column --
        // sql_gen never learns about it (see docs/decisions/0014-graphql-post-endpoint.md);
        // the `/graphql` envelope injects its value into the decoded JSON
        // after execution, using the same collection/relationship walk this
        // function does.
        if (std.mem.eql(u8, sub_field.name, "__typename")) continue;

        if (schema_model.collections.get(collection).?.computedField(sub_field.name)) |computed| if (!computed.isColumn()) {
            try query.fields.put(allocator, sub_field.responseKey(), .{ .computed = try lowerComputed(allocator, sub_field, computed, schema_model) });
            continue;
        };
        if (!sub_field.hasSelection()) {
            if (extensionMeasure(schema_model, collection, sub_field.name)) |found| {
                const given: ast.Value = findArgument(sub_field.arguments, found.measure.argument) orelse .null_;
                if (given == .null_ and found.measure.argument.len != 0) return Error.InvalidArgumentType;
                try query.fields.put(allocator, sub_field.responseKey(), .{ .column = .{ .column = found.column, .measured = .{
                    .name = sub_field.name,
                    .method = try methodName(findArgument(sub_field.arguments, "by")),
                    .value = try toJsonValue(allocator, given),
                } } });
                continue;
            }
            try query.fields.put(allocator, sub_field.responseKey(), try columnField(allocator, sub_field));
            continue;
        }

        var name = sub_field.name;
        const nested = try allocator.create(ndc_ir.Query);
        const rel = relationshipNamed(schema_model, collection, name) orelse aggregate: {
            // `<relationship>_aggregate` summarizes an array relationship.
            if (!std.mem.endsWith(u8, name, aggregate_suffix)) return Error.UnknownRelationship;
            name = name[0 .. name.len - aggregate_suffix.len];
            const found = relationshipNamed(schema_model, collection, name) orelse return Error.UnknownRelationship;
            if (found.relationship_type != .array) return Error.UnknownRelationship;
            nested.* = try lowerAggregateField(allocator, sub_field, found.target_collection, schema_model);
            break :aggregate found;
        };
        if (name.len == sub_field.name.len) nested.* = try lowerField(allocator, sub_field, rel.target_collection, schema_model);

        try query.fields.put(allocator, sub_field.responseKey(), .{ .relationship = .{
            .relationship = name,
            .query = nested,
        } });
        // Relative to `collection` (not a single flat namespace across the whole
        // tree like the wire-level NDC QueryRequest) -- see graphql_parser/root.zig.
        try query.relationships.put(allocator, name, rel);
    }

    return query;
}

fn columnField(allocator: std.mem.Allocator, field: ast.Field) Error!ndc_ir.Field {
    var column: @FieldType(ndc_ir.Field, "column") = .{ .column = field.name, .join_key = field.join_key };
    if (findArgument(field.arguments, "path")) |path| if (path != .null_) {
        if (path != .string) return Error.InvalidArgumentType;
        column.path = try jsonPath(allocator, path.string);
    };
    if (findArgument(field.arguments, "centre")) |centre| if (centre != .null_) {
        column.shape.centre = try expectBool(centre);
    };
    if (findArgument(field.arguments, "simplify")) |tolerance| {
        const value: ?f64 = switch (tolerance) {
            .null_ => null,
            .int => |n| @floatFromInt(n),
            .float => |n| n,
            .decimal => |text| std.fmt.parseFloat(f64, text) catch return Error.InvalidArgumentType,
            else => return Error.InvalidArgumentType,
        };
        if (value) |number| if (!std.math.isFinite(number) or number < 0) return Error.InvalidArgumentType;
        column.shape.simplify = value;
    }
    if (findArgument(field.arguments, "digits")) |digits| if (digits != .null_) {
        column.shape.digits = std.math.cast(u4, try expectInt(digits)) orelse return Error.InvalidArgumentType;
    };
    return .{ .column = column };
}

/// v2's `path` argument: `$.a[0]`, `a.b`, or `["a key"]`.
fn jsonPath(allocator: std.mem.Allocator, text: []const u8) Error![]const []const u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    var rest = text;
    if (std.mem.startsWith(u8, rest, "$")) rest = rest[1..];
    var first = rest.len == text.len;
    while (rest.len != 0) : (first = false) {
        if (rest[0] == '[') {
            const close = std.mem.indexOfScalar(u8, rest, ']') orelse return Error.InvalidArgumentType;
            var part = rest[1..close];
            if (part.len >= 2 and (part[0] == '"' or part[0] == '\'') and part[part.len - 1] == part[0]) {
                part = part[1 .. part.len - 1];
            } else _ = std.fmt.parseInt(i64, part, 10) catch return Error.InvalidArgumentType;
            try parts.append(allocator, part);
            rest = rest[close + 1 ..];
            continue;
        }
        if (rest[0] == '.') {
            rest = rest[1..];
        } else if (!first) return Error.InvalidArgumentType;
        const end = std.mem.indexOfAny(u8, rest, ".[") orelse rest.len;
        if (end == 0) return Error.InvalidArgumentType;
        try parts.append(allocator, rest[0..end]);
        rest = rest[end..];
    }
    if (parts.items.len > 64) return Error.InvalidArgumentType;
    return parts.toOwnedSlice(allocator);
}

fn findArgument(args: []const ast.Argument, name: []const u8) ?ast.Value {
    for (args) |a| {
        if (std.mem.eql(u8, a.name, name)) return a.value;
    }
    return null;
}

fn expectColumnArgument(args: []const ast.Argument) Error![]const u8 {
    const value = findArgument(args, "column") orelse return Error.InvalidArgumentType;
    return switch (value) {
        .string => |s| s,
        else => Error.InvalidArgumentType,
    };
}

/// Short positional SQL aliases keep separate nodes selections independent
/// and stay within PostgreSQL's identifier length limit.
pub fn aggregateNodeKey(allocator: std.mem.Allocator, node: usize, child: usize) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(allocator, "n{d}_{d}", .{ node, child });
}

fn lowerAggregateField(allocator: std.mem.Allocator, field: ast.Field, collection: []const u8, schema_model: *const schema.SchemaModel) Error!ndc_ir.Query {
    var arguments_only = field;
    arguments_only.selection_set = &.{};
    var query = try lowerField(allocator, arguments_only, collection, schema_model);
    query.requires_aggregate_permission = true;
    query.include_empty_rows = false;
    const object = schema_model.object_types.get(schema_model.collections.get(collection).?.object_type);

    for (field.selection_set, 0..) |sub_field, i| {
        if (std.mem.eql(u8, sub_field.name, "nodes")) {
            if (!sub_field.hasSelection()) return Error.UnknownAggregateField;
            query.include_empty_rows = true;
            const nodes = try lowerField(allocator, sub_field, collection, schema_model);
            var joined = nodes.relationships.iterator();
            while (joined.next()) |entry| try query.relationships.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
            for (sub_field.selection_set, 0..) |child, j| {
                const projection = nodes.fields.get(child.responseKey()) orelse continue;
                try query.fields.put(allocator, try aggregateNodeKey(allocator, i, j), projection);
            }
        } else if (std.mem.eql(u8, sub_field.name, "aggregate")) {
            if (!sub_field.hasSelection()) return Error.UnknownAggregateField;
            const prefix = try std.fmt.allocPrint(allocator, "{s}.", .{sub_field.responseKey()});
            for (sub_field.selection_set) |summary| try lowerAggregateSelection(allocator, &query, summary, prefix, object);
        } else {
            try lowerAggregateSelection(allocator, &query, sub_field, "", object);
        }
    }
    return query;
}

fn lowerCount(allocator: std.mem.Allocator, args: []const ast.Argument, object: ?schema.ObjectType) Error!ndc_ir.Aggregate {
    const distinct = if (findArgument(args, "distinct")) |value|
        if (value == .null_) false else try expectBool(value)
    else
        false;

    if (findArgument(args, "columns")) |value| {
        if (findArgument(args, "column") != null) return Error.InvalidArgumentType;
        const fields = (object orelse return Error.InvalidArgumentType).fields;
        const values = if (value == .list) value.list else &.{value};
        if (values.len == 0) return Error.InvalidArgumentType;
        const columns = try allocator.alloc([]const u8, values.len);
        errdefer allocator.free(columns);
        for (values, columns) |item, *column| {
            column.* = switch (item) {
                .enum_ => |name| name,
                .string => |name| name, // JSON variables represent enums as strings.
                else => return Error.InvalidArgumentType,
            };
            if (!fields.contains(column.*)) return Error.InvalidArgumentType;
        }
        if (columns.len == 1) {
            const column = columns[0];
            allocator.free(columns);
            return .{ .column_count = .{ .column = column, .distinct = distinct } };
        }
        return .{ .composite_count = .{ .columns = columns, .distinct = distinct } };
    }

    if (findArgument(args, "column") != null) {
        return .{ .column_count = .{ .column = try expectColumnArgument(args), .distinct = distinct } };
    }
    return .star_count;
}

fn lowerAggregateSelection(allocator: std.mem.Allocator, query: *ndc_ir.Query, sub_field: ast.Field, prefix: []const u8, object: ?schema.ObjectType) Error!void {
    if (std.mem.eql(u8, sub_field.name, "__typename")) return;
    if (std.mem.eql(u8, sub_field.name, "count")) {
        const key = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, sub_field.responseKey() });
        try query.aggregates.put(allocator, key, try lowerCount(allocator, sub_field.arguments, object));
        return;
    }

    if (std.meta.stringToEnum(ndc_ir.AggregateFunction, sub_field.name)) |f| {
        if (!sub_field.hasSelection()) return Error.UnknownAggregateField;
        for (sub_field.selection_set) |column_field| {
            if (std.mem.eql(u8, column_field.name, "__typename")) continue;
            if (column_field.hasSelection()) return Error.UnknownAggregateField;
            const alias = try std.fmt.allocPrint(allocator, "{s}{s}.{s}", .{ prefix, sub_field.responseKey(), column_field.responseKey() });
            try query.aggregates.put(allocator, alias, .{ .single_column = .{ .column = column_field.name, .function = f } });
        }
        return;
    }

    return Error.UnknownAggregateField;
}

fn lowerPrimaryKeyField(
    allocator: std.mem.Allocator,
    root: ast.Field,
    name: []const u8,
    schema_model: *const schema.SchemaModel,
) Error!ndc_ir.Query {
    const collection = schema_model.collections.get(name).?;
    const object = schema_model.object_types.get(collection.object_type).?;
    if (root.arguments.len != collection.primary_key.len) return Error.InvalidPrimaryKeyArgument;

    // Lower the normal selection, but PK arguments are key predicates only.
    var selection = root;
    selection.arguments = &.{};
    var query = try lowerField(allocator, selection, name, schema_model);
    const clauses = try allocator.alloc(ndc_ir.Expression, collection.primary_key.len);
    errdefer allocator.free(clauses);
    for (collection.primary_key, clauses) |column, *clause| {
        const value = findArgument(root.arguments, column) orelse return Error.InvalidPrimaryKeyArgument;
        const scalar = object.fields.get(column).?.scalar_type;
        const number = schema.isNumberScalar(scalar);
        const valid = switch (value) {
            .int => |n| if (std.mem.eql(u8, scalar, "Int"))
                std.math.cast(i32, n) != null
            else
                number,
            .float, .decimal => number and !schema.isIntegerScalar(scalar),
            .boolean => std.mem.eql(u8, scalar, "Boolean"),
            // PostgreSQL parses the text of every type that is not a JSON number.
            .string => |text| if (std.mem.eql(u8, scalar, "uuid"))
                schema.isUuid(text)
            else if (std.mem.eql(u8, scalar, "numeric") or std.mem.eql(u8, scalar, "money"))
                true
            else
                !number and !std.mem.eql(u8, scalar, "Boolean"),
            else => false,
        };
        if (!valid) return Error.InvalidPrimaryKeyArgument;
        clause.* = .{ .binary_op = .{
            .column = .{ .name = column },
            .operator = .eq,
            .value = .{ .scalar = try toJsonValue(allocator, value) },
        } };
    }
    query.predicate = .{ .and_ = clauses };
    query.limit = 1;
    return query;
}

const aggregate_suffix = "_aggregate";

/// Lowers one already-resolved root field (fragment-free, directive-free,
/// variable-free -- see `request.zig`) into an `ndc_ir.Query`. `operation` is
/// what it is a root of: a query, or a subscription that reads as one.
pub fn lowerRootField(allocator: std.mem.Allocator, operation: ast.OperationType, root: ast.Field, schema_model: *const schema.SchemaModel) Error!ndc_ir.Query {
    // A logical model is no root of its own.
    if (schema_model.collections.get(root.name)) |collection| if (collection.logical) return Error.UnknownCollection;
    if (schema_model.functionRoot(root.name)) |found| return lowerFunctionField(allocator, root, found, schema_model);
    if (schema.primaryKeyCollection(schema_model, root.name)) |name| {
        if (schema_model.collections.get(name)) |found| if (!offered(found, operation).by_pk) return Error.UnknownCollection;
        return lowerPrimaryKeyField(allocator, root, name, schema_model);
    }
    if (operation == .subscription) if (streamed(schema_model, root.name)) |collection| return lowerStreamField(allocator, root, collection, schema_model);
    if (schema.aggregateCollection(schema_model, root.name)) |collection| {
        if (schema_model.collections.get(collection)) |found| if (!offered(found, operation).aggregate) return Error.UnknownCollection;
        return lowerAggregateField(allocator, root, collection, schema_model);
    }
    if (schema_model.collections.get(root.name)) |found| if (!offered(found, operation).select) return Error.UnknownCollection;
    return lowerField(allocator, root, root.name, schema_model);
}

fn offered(collection: schema.Collection, operation: ast.OperationType) schema.Roots {
    return if (operation == .subscription) collection.live_roots else collection.roots;
}

/// The collection whose rows a subscription's root field streams, if it does.
pub fn streamed(schema_model: *const schema.SchemaModel, name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, schema.stream_suffix) or schema_model.collections.contains(name) or schema_model.functionRoot(name) != null) return null;
    const collection = name[0 .. name.len - schema.stream_suffix.len];
    const found = schema_model.collections.get(collection) orelse return null;
    return if (found.logical or !found.live_roots.stream) null else collection;
}

/// Where a stream has got to.
pub const Cursor = struct { column: []const u8, after: ast.Value, descending: bool };

/// The one column a stream is read along, from its `cursor` argument.
pub fn streamCursor(root: ast.Field) Error!Cursor {
    var found: ?Cursor = null;
    for (root.arguments) |argument| {
        if (!std.mem.eql(u8, argument.name, "cursor")) continue;
        const entries = if (argument.value == .list) argument.value.list else &.{argument.value};
        for (entries) |entry| {
            if (entry == .null_) continue;
            var values: []const ast.ObjectField = &.{};
            var descending = false;
            for (try expectObject(entry)) |field| {
                if (std.mem.eql(u8, field.name, "initial_value")) values = try expectObject(field.value);
                if (std.mem.eql(u8, field.name, "ordering")) descending = field.value == .enum_ and std.mem.eql(u8, field.value.enum_, "DESC");
            }
            for (values) |value| {
                if (found != null or value.value == .null_) return Error.ExpectedOneCursorColumn;
                found = .{ .column = value.name, .after = value.value, .descending = descending };
            }
        }
    }
    return found orelse Error.ExpectedOneCursorColumn;
}

/// The `cursor` argument that names it.
pub fn cursorArgument(allocator: std.mem.Allocator, cursor: Cursor) Error!ast.Argument {
    return .{ .name = "cursor", .value = .{ .object = try allocator.dupe(ast.ObjectField, &.{
        .{ .name = "initial_value", .value = try oneField(allocator, cursor.column, cursor.after) },
        .{ .name = "ordering", .value = .{ .enum_ = if (cursor.descending) "DESC" else "ASC" } },
    }) } };
}

/// The rows past the cursor in its order. Those that share the last one's value
/// come with it: the next read starts past them all.
fn lowerStreamField(allocator: std.mem.Allocator, root: ast.Field, collection: []const u8, schema_model: *const schema.SchemaModel) Error!ndc_ir.Query {
    const cursor = try streamCursor(root);
    var conditions: std.ArrayListUnmanaged(ast.Value) = .empty;
    var arguments: std.ArrayListUnmanaged(ast.Argument) = .empty;
    for (root.arguments) |argument| {
        if (std.mem.eql(u8, argument.name, "where") and argument.value != .null_) try conditions.append(allocator, argument.value);
        if (std.mem.eql(u8, argument.name, "batch_size")) try arguments.append(allocator, .{ .name = "limit", .value = argument.value });
    }
    if (arguments.items.len != 1 or arguments.items[0].value == .null_) return Error.InvalidArgumentType;
    const past = try oneField(allocator, if (cursor.descending) "_lt" else "_gt", cursor.after);
    try conditions.append(allocator, try oneField(allocator, cursor.column, past));
    try arguments.append(allocator, .{ .name = "where", .value = try oneField(allocator, "_and", .{ .list = conditions.items }) });
    try arguments.append(allocator, .{ .name = "order_by", .value = try oneField(allocator, cursor.column, .{ .enum_ = if (cursor.descending) "desc" else "asc" }) });
    var field = root;
    field.arguments = arguments.items;
    var query = try lowerField(allocator, field, collection, schema_model);
    query.with_ties = true;
    return query;
}

fn oneField(allocator: std.mem.Allocator, name: []const u8, value: ast.Value) Error!ast.Value {
    return .{ .object = try allocator.dupe(ast.ObjectField, &.{.{ .name = name, .value = value }}) };
}

/// A function root: the returned collection's selection and arguments, read
/// from the call that `args` describes.
fn lowerFunctionField(allocator: std.mem.Allocator, root: ast.Field, found: schema.SchemaModel.FunctionRoot, schema_model: *const schema.SchemaModel) Error!ndc_ir.Query {
    const function = found.function;
    var others: std.ArrayListUnmanaged(ast.Argument) = .empty;
    var supplied: []const ast.ObjectField = &.{};
    for (root.arguments) |argument| {
        if (!std.mem.eql(u8, argument.name, "args")) {
            try others.append(allocator, argument);
        } else if (argument.value == .object) {
            supplied = argument.value.object;
        } else return Error.InvalidArgumentType;
    }
    var field = root;
    field.arguments = others.items;
    var query = if (found.aggregate)
        try lowerAggregateField(allocator, field, function.collection, schema_model)
    else
        try lowerField(allocator, field, function.collection, schema_model);

    var arguments = try functionArguments(allocator, supplied, function.arguments);
    if (function.template != null) {
        // Every placeholder needs a value, in the declared order.
        const all = try allocator.alloc(ndc_ir.FunctionCall.Argument, function.arguments.len);
        for (function.arguments, all) |declared, *out| {
            out.* = for (arguments) |given| {
                if (!std.mem.eql(u8, given.name, declared.name)) continue;
                if (given.value == .null and !declared.has_default) return Error.InvalidArgumentType;
                break given;
            } else .{ .name = declared.name, .value = .null, .scalar_type = declared.scalar_type };
        }
        arguments = all;
    }
    query.function = .{
        .schema = function.db_schema,
        .name = function.db_name,
        .arguments = arguments,
        .session_argument = function.session_argument,
        .template = function.template,
    };
    return query;
}

/// The call `args` describes, checked against what the function declares.
fn functionArguments(allocator: std.mem.Allocator, supplied: []const ast.ObjectField, declared_arguments: []const schema.Function.Argument) Error![]const ndc_ir.FunctionCall.Argument {
    var arguments: std.ArrayListUnmanaged(ndc_ir.FunctionCall.Argument) = .empty;
    for (supplied) |entry| {
        const declared = for (declared_arguments) |argument| {
            if (std.mem.eql(u8, argument.name, entry.name)) break argument;
        } else return Error.InvalidArgumentType;
        try arguments.append(allocator, .{
            .name = declared.name,
            .value = try toJsonValue(allocator, entry.value),
            .scalar_type = declared.scalar_type,
        });
    }
    for (declared_arguments) |argument| {
        if (argument.has_default) continue;
        for (arguments.items) |given| {
            if (std.mem.eql(u8, given.name, argument.name)) break;
        } else return Error.InvalidArgumentType;
    }
    return arguments.items;
}

fn lowerComputed(allocator: std.mem.Allocator, field: ast.Field, computed: schema.ComputedField, schema_model: *const schema.SchemaModel) Error!ndc_ir.ComputedSelection {
    var others: std.ArrayListUnmanaged(ast.Argument) = .empty;
    var supplied: []const ast.ObjectField = &.{};
    for (field.arguments) |argument| {
        if (!std.mem.eql(u8, argument.name, "args")) {
            try others.append(allocator, argument);
        } else if (argument.value == .object) {
            supplied = argument.value.object;
        } else return Error.InvalidArgumentType;
    }
    var query: ?*ndc_ir.Query = null;
    if (computed.rows) |target| {
        var rest = field;
        rest.arguments = others.items;
        query = try allocator.create(ndc_ir.Query);
        query.?.* = try lowerField(allocator, rest, target, schema_model);
    } else if (others.items.len != 0 or field.hasSelection()) return Error.InvalidArgumentType;
    return .{
        .call = .{
            .schema = computed.db_schema,
            .name = computed.db_name,
            .arguments = try functionArguments(allocator, supplied, computed.arguments),
        },
        .scalar_type = computed.scalar_type,
        .query = query,
    };
}

pub const RootQuery = struct {
    response_key: []const u8,
    query: ndc_ir.Query,
};

/// Lowers every root field of a query document independently -- one
/// `ndc_ir.Query` per field, keyed by its GraphQL response key. `operation_name`/
/// `variables` thread through to `request.resolveOperation` for the
/// `POST /graphql` case (see docs/decisions/0014-graphql-post-endpoint.md);
/// `null`/`null` selects the document's sole operation with no substitution,
/// which is all `lower()` below (and every existing NDC-producer caller)
/// needs. A query document may have more than one root field (`{ albums
/// {...} artists {...} }`) -- `lower()` keeps the older single-root
/// contract every existing caller (the NDC-native producers, which have no
/// concept of "multiple root fields" at the wire level) relies on; this is
/// the entry point for callers, like the future GraphQL envelope, that need
/// to run all of them.
pub fn lowerAll(
    allocator: std.mem.Allocator,
    document: ast.Document,
    operation_name: ?[]const u8,
    variables: ?std.json.Value,
    schema_model: *const schema.SchemaModel,
) Error![]const RootQuery {
    const resolved = try request.resolveOperation(allocator, &document, operation_name, variables);
    if (resolved.operation_type != .query) return Error.NotAQueryDocument;

    const out = try allocator.alloc(RootQuery, resolved.root_fields.len);
    for (resolved.root_fields, out) |root, *dst| {
        dst.* = .{ .response_key = root.responseKey(), .query = try lowerRootField(allocator, .query, root, schema_model) };
    }
    return out;
}

pub fn lower(allocator: std.mem.Allocator, document: ast.Document, schema_model: *const schema.SchemaModel) Error!ndc_ir.Query {
    const all = try lowerAll(allocator, document, null, null, schema_model);
    if (all.len != 1) return Error.ExpectedSingleRootField;
    return all[0].query;
}

/// A mutation field's selection set is its RETURNING selection -- flat,
/// column-only in milestone 3 (relationship fields inside `returning` are
/// deferred, see docs/archive/roadmap.md).
fn lowerMutationReturning(allocator: std.mem.Allocator, selection_set: []const ast.Field) Error!ndc_ir.FieldSelection {
    var fields: ndc_ir.FieldSelection = .{};
    for (selection_set) |sub_field| {
        if (std.mem.eql(u8, sub_field.name, "__typename")) continue;
        if (sub_field.hasSelection()) return Error.UnsupportedReturningField;
        try fields.put(allocator, sub_field.responseKey(), try columnField(allocator, sub_field));
    }
    return fields;
}

fn isInsertField(field: ast.Field) bool {
    return std.mem.startsWith(u8, field.name, "insert_");
}

pub fn usesMutationResponse(field: ast.Field) bool {
    return isInsertField(field) or
        ((std.mem.startsWith(u8, field.name, "update_") or std.mem.startsWith(u8, field.name, "delete_")) and
            if (findArgument(field.arguments, "where")) |where| where == .object else false);
}

fn lowerMutationResponseReturning(allocator: std.mem.Allocator, selections: []const ast.Field) Error!?ndc_ir.FieldSelection {
    var fields: ndc_ir.FieldSelection = .{};
    var has_returning = false;
    for (selections) |field| {
        if (field.arguments.len != 0) return Error.UnsupportedReturningField;
        if (std.mem.eql(u8, field.name, "returning") and field.hasSelection()) {
            has_returning = true;
            // Select each physical column once. The GraphQL envelope applies
            // aliases independently for every returning selection.
            for (field.selection_set) |column| {
                if (std.mem.eql(u8, column.name, "__typename")) continue;
                if (column.hasSelection() or column.arguments.len != 0) return Error.UnsupportedReturningField;
                // One the caller also selects is still checked.
                const entry = try fields.getOrPut(allocator, column.name);
                const key_alone = column.join_key and (!entry.found_existing or entry.value_ptr.column.join_key);
                entry.value_ptr.* = .{ .column = .{ .column = column.name, .join_key = key_alone } };
            }
        } else if (field.hasSelection() or
            (!std.mem.eql(u8, field.name, "affected_rows") and !std.mem.eql(u8, field.name, "__typename")))
        {
            return Error.UnsupportedReturningField;
        }
    }
    return if (has_returning) fields else null;
}

fn lowerWritePredicate(allocator: std.mem.Allocator, value: ast.Value, model: ?*const schema.SchemaModel, name: []const u8) Error!ndc_ir.Expression {
    const blank = schema.SchemaModel{};
    const collection = if (model) |bound|
        (schema.resolveProcedure(bound, name) catch return Error.UnknownCollection).collection
    else
        "";
    var query: ndc_ir.Query = .{ .collection = collection };
    return lowerWhereObject(allocator, &query, model orelse &blank, collection, try expectObject(value), true);
}

fn lowerConflictPredicate(allocator: std.mem.Allocator, field: ast.Field, model: ?*const schema.SchemaModel) Error!?ndc_ir.Expression {
    if (!isInsertField(field)) return null;
    const conflict = findArgument(field.arguments, "on_conflict") orelse return null;
    if (conflict == .null_) return null;
    for (try expectObject(conflict)) |entry| {
        if (std.mem.eql(u8, entry.name, "where") and entry.value != .null_) {
            return try lowerWritePredicate(allocator, entry.value, model, field.name);
        }
    }
    return null;
}

/// The read of one `returning` selection over rows of `collection`.
pub fn lowerReturning(allocator: std.mem.Allocator, selection_set: []const ast.Field, collection: []const u8, model: *const schema.SchemaModel) Error!ndc_ir.Query {
    var query = try lowerField(allocator, .{ .name = collection, .selection_set = selection_set }, collection, model);
    query.over_written_rows = true;
    return query;
}

/// Lowers one mutation root. A schema is needed to resolve relationship filters.
pub fn lowerMutationField(allocator: std.mem.Allocator, field: ast.Field) Error!ndc_ir.MutationOperation {
    return lowerMutationFieldWithSchema(allocator, field, null);
}

pub fn lowerMutationFieldWithSchema(allocator: std.mem.Allocator, field: ast.Field, model: ?*const schema.SchemaModel) Error!ndc_ir.MutationOperation {
    const object = findArgument(field.arguments, "object");
    const single_insert = isInsertField(field) and std.mem.endsWith(u8, field.name, "_one") and object != null;
    if (single_insert) {
        if (object.? != .object or findArgument(field.arguments, "objects") != null)
            return Error.InvalidArgumentType;
    } else if (isInsertField(field) and (findArgument(field.arguments, "objects") == null or object != null)) {
        return Error.InvalidArgumentType;
    }
    var canonical = field;
    if (single_insert) canonical.name = field.name[0 .. field.name.len - "_one".len];
    var arguments: ndc_ir.ArgumentMap = .{};
    for (field.arguments) |arg| {
        const name = if (single_insert and std.mem.eql(u8, arg.name, "object")) "objects" else arg.name;
        const entry = try arguments.getOrPut(allocator, name);
        if (entry.found_existing) return Error.InvalidArgumentType;
        entry.value_ptr.* = try toJsonValue(allocator, arg.value);
    }

    const predicate = if (usesMutationResponse(field) and !isInsertField(field))
        try lowerWritePredicate(allocator, findArgument(field.arguments, "where").?, model, field.name)
    else
        null;
    const conflict_predicate = try lowerConflictPredicate(allocator, canonical, model);

    const fields: ?ndc_ir.FieldSelection = if (!single_insert and usesMutationResponse(field))
        try lowerMutationResponseReturning(allocator, field.selection_set)
    else if (field.hasSelection())
        try lowerMutationReturning(allocator, field.selection_set)
    else
        null;

    return .{
        .name = canonical.name,
        .arguments = arguments,
        .fields = fields,
        .predicate = predicate,
        .conflict_predicate = conflict_predicate,
    };
}

/// Lowers a `mutation { ... }` document into an `ndc_ir.MutationRequest` --
/// one `MutationOperation` per root field, preserving document order (NDC's
/// `operations[]` runs in the order given, see
/// docs/decisions/0011-mutation-transactions.md). `operation_name`/`variables`
/// mirror `lowerAll`'s -- see its doc comment.
pub fn lowerMutationAll(
    allocator: std.mem.Allocator,
    document: ast.Document,
    operation_name: ?[]const u8,
    variables: ?std.json.Value,
) Error!ndc_ir.MutationRequest {
    return lowerMutationAllWithSchema(allocator, document, operation_name, variables, null);
}

pub fn lowerMutationAllWithSchema(
    allocator: std.mem.Allocator,
    document: ast.Document,
    operation_name: ?[]const u8,
    variables: ?std.json.Value,
    model: ?*const schema.SchemaModel,
) Error!ndc_ir.MutationRequest {
    const resolved = try request.resolveOperation(allocator, &document, operation_name, variables);
    if (resolved.operation_type != .mutation) return Error.NotAMutationDocument;

    const operations = try allocator.alloc(ndc_ir.MutationOperation, resolved.root_fields.len);
    for (resolved.root_fields, operations) |field, *out| out.* = try lowerMutationFieldWithSchema(allocator, field, model);
    return .{ .operations = operations };
}

pub fn lowerMutation(allocator: std.mem.Allocator, document: ast.Document) Error!ndc_ir.MutationRequest {
    return lowerMutationAll(allocator, document, null, null);
}

fn testSchema(allocator: std.mem.Allocator) !schema.SchemaModel {
    var model = schema.SchemaModel{};
    try model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });
    try model.collections.put(allocator, "artist", .{ .db_schema = "public", .db_table = "artist", .object_type = "artist" });

    var rel = ndc_ir.Relationship{ .target_collection = "artist", .relationship_type = .object };
    try rel.column_mapping.put(allocator, "artist_id", "artist_id");
    var album_rels = ndc_ir.RelationshipMap{};
    try album_rels.put(allocator, "artist", rel);
    try model.relationships.put(allocator, "album", album_rels);

    return model;
}

const parser = @import("graphql").parser;

test "lowers a scalar-only selection into a Query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator, "{ album { AlbumId Title } }");
    const query = try lower(allocator, doc, &schema_model);

    try std.testing.expectEqualStrings("album", query.collection);
    try std.testing.expectEqual(@as(usize, 2), query.fields.count());
}

test "lowers where with _and/_not into a nested Expression tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator,
        \\{ album(where: {_and: [{AlbumId: {_gt: 1}}, {_not: {Title: {_is_null: true}}}]}) { AlbumId } }
    );
    const query = try lower(allocator, doc, &schema_model);

    const and_exprs = query.predicate.?.and_;
    try std.testing.expectEqual(@as(usize, 2), and_exprs.len);
    try std.testing.expectEqual(ndc_ir.BinaryOperator.gt, and_exprs[0].binary_op.operator);
    try std.testing.expectEqual(ndc_ir.UnaryOperator.is_null, and_exprs[1].not_.unary_op.operator);
}

test "_is_null: false lowers to NOT (IS NULL)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator, "{ album(where: {Title: {_is_null: false}}) { AlbumId } }");
    const query = try lower(allocator, doc, &schema_model);

    try std.testing.expectEqual(ndc_ir.UnaryOperator.is_null, query.predicate.?.not_.unary_op.operator);
}

test "lowers order_by, limit and offset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator, "{ album(order_by: [{Title: asc}], limit: 10, offset: 5) { AlbumId } }");
    const query = try lower(allocator, doc, &schema_model);

    try std.testing.expectEqual(@as(usize, 1), query.order_by.len);
    try std.testing.expectEqual(ndc_ir.OrderDirection.asc, query.order_by[0].direction);
    try std.testing.expectEqual(@as(?u32, 10), query.limit);
    try std.testing.expectEqual(@as(?u32, 5), query.offset);
}

test "lowers a nested relationship field and registers it in query.relationships" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator, "{ album { AlbumId artist { Name } } }");
    const query = try lower(allocator, doc, &schema_model);

    const artist_field = query.fields.get("artist").?;
    try std.testing.expectEqualStrings("artist", artist_field.relationship.query.collection);
    try std.testing.expect(query.relationships.contains("artist"));
}

test "lowers a relationship-keyed where clause into exists(related: ...)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator, "{ album(where: {artist: {Name: {_eq: \"AC/DC\"}}}) { AlbumId } }");
    const query = try lower(allocator, doc, &schema_model);

    const exists_expr = query.predicate.?.exists;
    try std.testing.expectEqualStrings("artist", exists_expr.in_collection.related.relationship);
    const inner = exists_expr.predicate.?.binary_op;
    try std.testing.expectEqualStrings("Name", inner.column.name);
    try std.testing.expectEqualStrings("AC/DC", inner.value.scalar.string);

    // The relationship referenced only in `where` (no matching selection here)
    // still gets registered, mirroring NDC's wire-level collection_relationships.
    try std.testing.expect(query.relationships.contains("artist"));
}

test "lowers an album_aggregate root field into a flat aggregate selection, nested max/min/sum/avg syntax" {
    // See docs/decisions/0013-graphql-type-system.md's Gate 2: max/min/sum/avg
    // are nested (`max { AlbumId }`) rather than milestone 2's
    // `max(column: "AlbumId")`, since a field whose return type depends on an
    // argument's value isn't SDL-typeable. `count` stays a leaf -- its return
    // type (Int) never varies by column.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator,
        \\{ album_aggregate(where: {artist_id: {_eq: 1}}) { total: count max { highest: AlbumId } unique_artists: count(column: "artist_id", distinct: true) } }
    );
    const query = try lower(allocator, doc, &schema_model);

    try std.testing.expectEqualStrings("album", query.collection);
    try std.testing.expectEqual(ndc_ir.BinaryOperator.eq, query.predicate.?.binary_op.operator);
    try std.testing.expectEqual(@as(usize, 3), query.aggregates.count());

    try std.testing.expectEqual(ndc_ir.Aggregate.star_count, query.aggregates.get("total").?);

    // Flat key is "<function>.<column response key>" -- see lowerAggregateField's doc comment.
    const highest = query.aggregates.get("max.highest").?.single_column;
    try std.testing.expectEqualStrings("AlbumId", highest.column);
    try std.testing.expectEqual(ndc_ir.AggregateFunction.max, highest.function);

    const unique_artists = query.aggregates.get("unique_artists").?.column_count;
    try std.testing.expectEqualStrings("artist_id", unique_artists.column);
    try std.testing.expect(unique_artists.distinct);
}

test "an aggregate function with no column selection is an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator, "{ album_aggregate { max } }");
    try std.testing.expectError(Error.UnknownAggregateField, lower(allocator, doc, &schema_model));
}

test "multiple columns under one aggregate function each become their own flat entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator, "{ album_aggregate { max { AlbumId ArtistId } } }");
    const query = try lower(allocator, doc, &schema_model);

    try std.testing.expectEqual(@as(usize, 2), query.aggregates.count());
    try std.testing.expectEqualStrings("AlbumId", query.aggregates.get("max.AlbumId").?.single_column.column);
    try std.testing.expectEqualStrings("ArtistId", query.aggregates.get("max.ArtistId").?.single_column.column);
}

test "rejects an unknown collection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator, "{ nonexistent { AlbumId } }");
    try std.testing.expectError(Error.UnknownCollection, lower(allocator, doc, &schema_model));
}

test "lower rejects a mutation document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const doc = try parser.parse(allocator, "mutation { insert_album(objects: {title: \"X\"}) { returning { album_id } } }");
    try std.testing.expectError(Error.NotAQueryDocument, lower(allocator, doc, &schema_model));
}

test "lowerMutation lowers a single insert operation with a returning selection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator,
        \\mutation { insert_album(objects: {title: "Highway to Hell", artist_id: 1}) { returning { album_id title } } }
    );
    const mutation_request = try lowerMutation(allocator, doc);

    try std.testing.expectEqual(@as(usize, 1), mutation_request.operations.len);
    const op = mutation_request.operations[0];
    try std.testing.expectEqualStrings("insert_album", op.name);

    const object = op.arguments.get("objects").?.object;
    try std.testing.expectEqualStrings("Highway to Hell", object.get("title").?.string);
    try std.testing.expectEqual(@as(i64, 1), object.get("artist_id").?.integer);

    try std.testing.expect(op.fields != null);
    try std.testing.expectEqual(@as(usize, 2), op.fields.?.count());
}

test "lowerMutation lowers multiple root fields into multiple operations, in document order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator,
        \\mutation {
        \\  insert_album(objects: {title: "A", artist_id: 1}) { returning { album_id } }
        \\  delete_album_by_pk(pk_columns: {album_id: 1}) { album_id }
        \\}
    );
    const mutation_request = try lowerMutation(allocator, doc);

    try std.testing.expectEqual(@as(usize, 2), mutation_request.operations.len);
    try std.testing.expectEqualStrings("insert_album", mutation_request.operations[0].name);
    try std.testing.expectEqualStrings("delete_album_by_pk", mutation_request.operations[1].name);
}

test "lowerMutation with no returning selection leaves fields null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator, "mutation { delete_album_by_pk(pk_columns: {album_id: 1}) }");
    const mutation_request = try lowerMutation(allocator, doc);

    try std.testing.expect(mutation_request.operations[0].fields == null);
}

test "lowerMutation rejects a query document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const doc = try parser.parse(allocator, "{ album { AlbumId } }");
    try std.testing.expectError(Error.NotAMutationDocument, lowerMutation(allocator, doc));
}

test "coerces singleton order_by, preserves list precedence, and handles nulls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try testSchema(a);

    const single = try parser.parse(a, "{ album(order_by: {Title: desc_nulls_last}) { Title } }");
    const query = try lower(a, single, &model);
    try std.testing.expectEqual(@as(usize, 1), query.order_by.len);
    try std.testing.expectEqual(ndc_ir.OrderDirection.desc_nulls_last, query.order_by[0].direction);

    const list = try parser.parse(a, "{ album(order_by: [{Title: null}, {ArtistId: asc_nulls_first}, {AlbumId: desc}]) { Title } }");
    const ordered = try lower(a, list, &model);
    try std.testing.expectEqual(@as(usize, 2), ordered.order_by.len);
    try std.testing.expectEqualStrings("ArtistId", ordered.order_by[0].target.name);
    try std.testing.expectEqualStrings("AlbumId", ordered.order_by[1].target.name);

    const null_order = try parser.parse(a, "{ album(order_by: null) { Title } }");
    try std.testing.expectEqual(@as(usize, 0), (try lower(a, null_order, &model)).order_by.len);

    const invalid = try parser.parse(a, "{ album(order_by: {Title: sideways}) { Title } }");
    try std.testing.expectError(error.InvalidOrderDirection, lower(a, invalid, &model));
}

test "primary-key roots require all typed key components" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try schema.buildSchemaModel(a, .{
        .tables = &.{.{ .schema_name = "public", .table_name = "entry" }},
        .columns = &.{
            .{ .table_name = "entry", .column_name = "group_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "entry", .column_name = "code", .pg_type = "text", .nullable = false },
        },
        .primary_keys = &.{
            .{ .table_name = "entry", .column_name = "group_id" },
            .{ .table_name = "entry", .column_name = "code" },
        },
    });

    const doc = try parser.parse(a, "{ entry_by_pk(code: \"x\", group_id: 7) { code } }");
    const query = try lower(a, doc, &model);
    try std.testing.expectEqual(@as(?u32, 1), query.limit);
    const predicates = query.predicate.?.and_;
    try std.testing.expectEqual(@as(usize, 2), predicates.len);
    try std.testing.expectEqualStrings("group_id", predicates[0].binary_op.column.name);
    try std.testing.expectEqual(@as(i64, 7), predicates[0].binary_op.value.scalar.integer);
    try std.testing.expectEqualStrings("x", predicates[1].binary_op.value.scalar.string);

    for ([_][]const u8{
        "{ entry_by_pk(code: \"x\") { code } }",
        "{ entry_by_pk(code: \"x\", group_id: null) { code } }",
        "{ entry_by_pk(code: \"x\", group_id: \"7\") { code } }",
        "{ entry_by_pk(code: \"x\", group_id: 2147483648) { code } }",
        "{ entry_by_pk(code: \"x\", code: \"y\") { code } }",
        "{ entry_by_pk(code: \"x\", group_id: 7, limit: 1) { code } }",
    }) |source| {
        try std.testing.expectError(Error.InvalidPrimaryKeyArgument, lower(a, try parser.parse(a, source), &model));
    }
}

test "a stream reads past its cursor, ties and all" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var object: schema.ObjectType = .{};
    try object.fields.put(arena, "id", .{ .scalar_type = "Int", .nullable = false });
    var model: schema.SchemaModel = .{};
    try model.object_types.put(arena, "event", object);
    try model.collections.put(arena, "event", .{ .db_schema = "public", .db_table = "event", .object_type = "event" });

    const start = try oneField(arena, "id", .{ .int = 7 });
    const cursor = try cursorArgument(arena, .{ .column = "id", .after = start.object[0].value, .descending = true });
    var arguments = [_]ast.Argument{ .{ .name = "batch_size", .value = .{ .int = 2 } }, cursor };
    const field: ast.Field = .{ .name = "event_stream", .arguments = &arguments, .selection_set = &.{.{ .name = "id" }} };
    const query = try lowerRootField(arena, .subscription, field, &model);
    try std.testing.expect(query.with_ties and query.limit == 2);
    try std.testing.expectEqualStrings("event", query.collection);
    try std.testing.expectEqual(.desc, query.order_by[0].direction);
    // Only a subscription streams, and only along one column.
    try std.testing.expectError(Error.UnknownCollection, lowerRootField(arena, .query, field, &model));
    var twice = [_]ast.Argument{ arguments[0], cursor, cursor };
    var wrong = field;
    wrong.arguments = &twice;
    try std.testing.expectError(Error.ExpectedOneCursorColumn, lowerRootField(arena, .subscription, wrong, &model));
}
