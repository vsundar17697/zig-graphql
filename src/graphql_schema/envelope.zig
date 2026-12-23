const std = @import("std");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");

const ast = graphql_parser;

pub const Error = std.mem.Allocator.Error;

/// One root field's outcome, already unwrapped from NDC's response-array
/// shape (see docs/decisions/0005) to the single value for that field --
/// `executor.run`'s one-element array or `executor.runMutation`'s single
/// `operation_results` entry, whichever applies.
pub const FieldOutcome = union(enum) {
    /// A decoded NDC RowSet (`{"rows": [...], "aggregates": {...}}`) for a
    /// query field, or a mutation's `{"affected_rows": N, "returning": [...]}`.
    ok: std.json.Value,
    /// Already as the client is sent it: see `shape`.
    shaped: []const u8,
    err: []const u8,
};

const aggregate_suffix = "_aggregate";

/// Builds the `{"data": ..., "errors": [...]}` envelope from a query
/// document's resolved root fields and their outcomes, reshaping NDC's
/// wire-native JSON into the shape a GraphQL client expects: a collection
/// field's RowSet unwraps to a plain array (or, for an object relationship,
/// to a single object or `null`); an `_aggregate` field's flat `aggregates`
/// map re-nests into `{count, max: {...}, min: {...}, ...}` (see
/// docs/decisions/0013's Gate 2); `__typename` is injected into every row
/// that asked for it. `errors` is omitted entirely when every field
/// succeeded. See docs/decisions/0014-graphql-post-endpoint.md.
pub fn buildQueryEnvelope(
    allocator: std.mem.Allocator,
    schema_model: *const schema.SchemaModel,
    fields: []const ast.Field,
    outcomes: []const FieldOutcome,
) Error!std.json.Value {
    var data: std.json.ObjectMap = .empty;
    var errors: std.json.Array = std.json.Array.init(allocator);
    var has_error = false;

    for (fields, outcomes) |field, outcome| {
        switch (outcome) {
            .ok => |value| {
                const reshaped = try reshapeRootField(allocator, schema_model, field, value);
                try data.put(allocator, field.responseKey(), reshaped);
            },
            // The one JSON value that is written as it stands.
            .shaped => |text| try data.put(allocator, field.responseKey(), .{ .number_string = text }),
            .err => |message| {
                has_error = true;
                try data.put(allocator, field.responseKey(), .null);
                try errors.append(try errorObject(allocator, message, field.responseKey()));
            },
        }
    }

    var envelope: std.json.ObjectMap = .empty;
    try envelope.put(allocator, "data", .{ .object = data });
    if (has_error) try envelope.put(allocator, "errors", .{ .array = errors });
    return .{ .object = envelope };
}

/// A malformed-request-level error envelope (`{"errors": [...]}`, no `data`
/// key at all) -- used before any root field could even be resolved (e.g.
/// invalid GraphQL syntax).
pub fn buildRequestErrorEnvelope(allocator: std.mem.Allocator, message: []const u8) Error!std.json.Value {
    var errors = std.json.Array.init(allocator);
    try errors.append(try errorObject(allocator, message, null));
    var envelope: std.json.ObjectMap = .empty;
    try envelope.put(allocator, "errors", .{ .array = errors });
    return .{ .object = envelope };
}

fn errorObject(allocator: std.mem.Allocator, message: []const u8, path_head: ?[]const u8) Error!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(allocator, "message", .{ .string = message });
    if (path_head) |head| {
        var path = std.json.Array.init(allocator);
        try path.append(.{ .string = head });
        try obj.put(allocator, "path", .{ .array = path });
    }
    return .{ .object = obj };
}

/// The rows one returning selection read back, shaped as that selection.
pub fn returnedRows(allocator: std.mem.Allocator, schema_model: *const schema.SchemaModel, collection: []const u8, selections: []const ast.Field, row_set: std.json.Value) Error!std.json.Value {
    return reshapeRowSet(allocator, schema_model, collection, selections, row_set, true);
}

/// A primary-key mutation returns the selected object, or null for a miss.
pub fn projectMutationRow(allocator: std.mem.Allocator, field: ast.Field, result: std.json.Value, collection: []const u8) Error!std.json.Value {
    const returning = result.object.get("returning") orelse return .null;
    const rows = returning.array.items;
    if (rows.len == 0) return .null;
    return inSelectionOrder(allocator, field.selection_set, rows[0], collection);
}

/// `row` with its keys in the order selected, and `__typename` filled in.
pub fn inSelectionOrder(allocator: std.mem.Allocator, selections: []const ast.Field, row: std.json.Value, type_name: []const u8) Error!std.json.Value {
    var ordered: std.json.ObjectMap = .empty;
    for (selections) |selection| {
        const key = selection.responseKey();
        if (std.mem.eql(u8, selection.name, "__typename")) {
            try ordered.put(allocator, key, .{ .string = type_name });
        } else if (row.object.get(key)) |value| try ordered.put(allocator, key, value);
    }
    return .{ .object = ordered };
}

pub fn reshapeRootField(allocator: std.mem.Allocator, schema_model: *const schema.SchemaModel, field: ast.Field, row_set: std.json.Value) Error!std.json.Value {
    if (schema_model.functionRoot(field.name)) |found| {
        const collection = found.function.collection;
        if (found.aggregate) return reshapeAggregate(allocator, schema_model, collection, field, row_set);
        return reshapeRowSet(allocator, schema_model, collection, field.selection_set, row_set, found.function.returns_set);
    }
    if (std.mem.endsWith(u8, field.name, aggregate_suffix)) {
        const collection = field.name[0 .. field.name.len - aggregate_suffix.len];
        return reshapeAggregate(allocator, schema_model, collection, field, row_set);
    }
    if (schema.primaryKeyCollection(schema_model, field.name)) |name| {
        return reshapeRowSet(allocator, schema_model, name, field.selection_set, row_set, false);
    }
    const collection = graphql_parser.streamed(schema_model, field.name) orelse field.name;
    return reshapeRowSet(allocator, schema_model, collection, field.selection_set, row_set, true);
}

fn reshapeAggregate(allocator: std.mem.Allocator, schema_model: *const schema.SchemaModel, collection: []const u8, field: ast.Field, row_set: std.json.Value) Error!std.json.Value {
    const aggregates = if (row_set.object.get("aggregates")) |value| value.object else std.json.ObjectMap.empty;
    const rows = if (row_set.object.get("rows")) |value| value.array.items else &.{};
    var out: std.json.ObjectMap = .empty;
    for (field.selection_set, 0..) |selection, i| {
        const key = selection.responseKey();
        if (std.mem.eql(u8, selection.name, "nodes")) {
            var nodes = try std.json.Array.initCapacity(allocator, rows.len);
            const keys = try allocator.alloc([]const u8, selection.selection_set.len);
            for (keys, 0..) |*stored_key, j| stored_key.* = try graphql_parser.aggregateNodeKey(allocator, i, j);
            for (rows) |row| {
                var node: std.json.Value = .{ .object = .empty };
                for (selection.selection_set, keys) |child, stored_key| {
                    if (std.mem.eql(u8, child.name, "__typename")) continue;
                    if (row.object.get(stored_key)) |value| try node.object.put(allocator, child.responseKey(), value);
                }
                try reshapeRow(allocator, schema_model, collection, selection.selection_set, &node);
                nodes.appendAssumeCapacity(node);
            }
            try out.put(allocator, key, .{ .array = nodes });
        } else if (std.mem.eql(u8, selection.name, "aggregate")) {
            const prefix = try std.fmt.allocPrint(allocator, "{s}.", .{key});
            const type_name = try std.fmt.allocPrint(allocator, "{s}_aggregate_fields", .{collection});
            var summary: std.json.ObjectMap = .empty;
            for (selection.selection_set) |metric| {
                try reshapeAggregateSelection(allocator, &summary, aggregates, metric, prefix, type_name, collection);
            }
            try out.put(allocator, key, .{ .object = summary });
        } else {
            const wrapper = try std.fmt.allocPrint(allocator, "{s}_aggregate", .{collection});
            try reshapeAggregateSelection(allocator, &out, aggregates, selection, "", wrapper, collection);
        }
    }
    return .{ .object = out };
}

fn reshapeAggregateSelection(
    allocator: std.mem.Allocator,
    out: *std.json.ObjectMap,
    aggregates: std.json.ObjectMap,
    field: ast.Field,
    prefix: []const u8,
    type_name: []const u8,
    collection: []const u8,
) Error!void {
    const response_key = field.responseKey();
    if (std.mem.eql(u8, field.name, "__typename")) {
        try out.put(allocator, response_key, .{ .string = type_name });
    } else if (!field.hasSelection()) {
        const key = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, response_key });
        if (aggregates.get(key)) |value| try out.put(allocator, response_key, value);
    } else {
        var columns: std.json.ObjectMap = .empty;
        for (field.selection_set) |column| {
            const column_key = column.responseKey();
            if (std.mem.eql(u8, column.name, "__typename")) {
                const function_type = try std.fmt.allocPrint(allocator, "{s}_{s}_fields", .{ collection, field.name });
                try columns.put(allocator, column_key, .{ .string = function_type });
            } else {
                const key = try std.fmt.allocPrint(allocator, "{s}{s}.{s}", .{ prefix, response_key, column_key });
                if (aggregates.get(key)) |value| try columns.put(allocator, column_key, value);
            }
        }
        try out.put(allocator, response_key, .{ .object = columns });
    }
}

/// Reshapes one NDC RowSet (`{"rows": [...]}`) into the GraphQL value a
/// client expects at `collection`: an array of rows if `is_array`, else the
/// single row object or `null`. Recurses into every nested relationship
/// field's own RowSet the same way, and injects `__typename` (the
/// collection name -- object type names equal collection names in this
/// engine's type system, see docs/decisions/0013) wherever a selection asks
/// for it. Mutates the already-decoded row objects in place (they live in
/// the caller's arena regardless) rather than copying.
fn reshapeRowSet(
    allocator: std.mem.Allocator,
    schema_model: *const schema.SchemaModel,
    collection: []const u8,
    selection_set: []const ast.Field,
    row_set: std.json.Value,
    is_array: bool,
) Error!std.json.Value {
    const rows: []std.json.Value = if (row_set.object.get("rows")) |r| r.array.items else &.{};

    for (rows) |*row| {
        try reshapeRow(allocator, schema_model, collection, selection_set, row);
    }

    if (is_array) return .{ .array = if (row_set.object.get("rows")) |found| found.array else .init(allocator) };
    return if (rows.len > 0) rows[0] else .null;
}

fn reshapeRow(
    allocator: std.mem.Allocator,
    schema_model: *const schema.SchemaModel,
    collection: []const u8,
    selection_set: []const ast.Field,
    row: *std.json.Value,
) Error!void {
    // Rows mostly arrive with their keys as selected, and then only the values
    // that nest others change.
    if (inOrder(selection_set, row.object)) {
        for (selection_set, row.object.values()) |field, *value| {
            if (field.hasSelection()) value.* = try reshapeNested(allocator, schema_model, collection, field, value.*);
        }
        return;
    }
    // Rebuilt so that keys answer in the order they were selected.
    var ordered: std.json.ObjectMap = .empty;
    try ordered.ensureTotalCapacity(allocator, selection_set.len);
    for (selection_set) |field| {
        const key = field.responseKey();
        if (std.mem.eql(u8, field.name, "__typename")) {
            ordered.putAssumeCapacity(key, .{ .string = collection });
            continue;
        }
        const value = row.object.get(key) orelse continue;
        ordered.putAssumeCapacity(key, if (field.hasSelection()) try reshapeNested(allocator, schema_model, collection, field, value) else value);
    }
    row.* = .{ .object = ordered };
}

fn inOrder(selection_set: []const ast.Field, row: std.json.ObjectMap) bool {
    if (selection_set.len != row.count()) return false;
    for (selection_set, row.keys()) |field, key| {
        if (std.mem.eql(u8, field.name, "__typename") or !std.mem.eql(u8, field.responseKey(), key)) return false;
    }
    return true;
}

fn reshapeNested(
    allocator: std.mem.Allocator,
    schema_model: *const schema.SchemaModel,
    collection: []const u8,
    field: ast.Field,
    value: std.json.Value,
) Error!std.json.Value {
    const computed = if (schema_model.collections.get(collection)) |found| found.computedField(field.name) else null;
    if (computed) |entry| return reshapeRowSet(allocator, schema_model, entry.rows.?, field.selection_set, value, true);
    const relationships = schema_model.relationships.get(collection) orelse return value;
    if (relationships.get(field.name)) |rel|
        return reshapeRowSet(allocator, schema_model, rel.target_collection, field.selection_set, value, rel.relationship_type == .array);
    if (std.mem.endsWith(u8, field.name, aggregate_suffix)) {
        if (relationships.get(field.name[0 .. field.name.len - aggregate_suffix.len])) |rel|
            return reshapeAggregate(allocator, schema_model, rel.target_collection, field, value);
    }
    return value;
}

pub fn testSchema(allocator: std.mem.Allocator) !schema.SchemaModel {
    return schema.buildSchemaModel(allocator, .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "artist" },
            .{ .schema_name = "public", .table_name = "album" },
        },
        .columns = &.{
            .{ .table_name = "artist", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "artist", .column_name = "name", .pg_type = "text", .nullable = false },
            .{ .table_name = "album", .column_name = "album_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "album", .column_name = "title", .pg_type = "text", .nullable = false },
            .{ .table_name = "album", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
        },
        .foreign_keys = &.{
            .{ .constraint_name = "album_artist_id_fkey", .table_name = "album", .column_name = "artist_id", .foreign_table_name = "artist", .foreign_column_name = "artist_id" },
        },
    });
}

pub fn resolvedField(allocator: std.mem.Allocator, src: []const u8) !ast.Field {
    const document = try graphql_parser.parse(allocator, src);
    const resolved = try graphql_parser.resolveOperation(allocator, &document, null, null);
    return resolved.root_fields[0];
}

test "reshapes a collection RowSet into a plain array, injecting __typename" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const field = try resolvedField(allocator, "{ album { __typename title } }");

    const row_set = try std.json.parseFromSliceLeaky(std.json.Value, allocator, "{\"rows\": [{\"title\": \"Highway to Hell\"}]}", .{});
    const envelope = try buildQueryEnvelope(allocator, &schema_model, &.{field}, &.{.{ .ok = row_set }});

    const rows = envelope.object.get("data").?.object.get("album").?.array;
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqualStrings("album", rows.items[0].object.get("__typename").?.string);
    try std.testing.expectEqualStrings("Highway to Hell", rows.items[0].object.get("title").?.string);
    try std.testing.expect(envelope.object.get("errors") == null);
}

test "keys answer as selected, whichever order the row had" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema_model = try testSchema(a);
    for ([_][]const u8{
        \\{"rows": [{"title": "T", "artist": {"rows": [{"name": "A"}]}}]}
        ,
        \\{"rows": [{"artist": {"rows": [{"name": "A"}]}, "title": "T"}]}
        ,
    }) |text| {
        const row_set = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
        const field = try resolvedField(a, "{ album { title artist { name } } }");
        const envelope = try buildQueryEnvelope(a, &schema_model, &.{field}, &.{.{ .ok = row_set }});
        try std.testing.expectEqualStrings(
            \\{"data":{"album":[{"title":"T","artist":{"name":"A"}}]}}
        , try std.json.Stringify.valueAlloc(a, envelope, .{}));
    }
}

test "reshapes a nested object relationship RowSet to a single object, not an array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const field = try resolvedField(allocator, "{ album { title artist { name } } }");

    const row_set = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"rows": [{"title": "Highway to Hell", "artist": {"rows": [{"name": "AC/DC"}]}}]}
    , .{});
    const envelope = try buildQueryEnvelope(allocator, &schema_model, &.{field}, &.{.{ .ok = row_set }});

    const album_row = envelope.object.get("data").?.object.get("album").?.array.items[0];
    try std.testing.expectEqualStrings("AC/DC", album_row.object.get("artist").?.object.get("name").?.string);
}

test "reshapes a flat aggregates map into the nested GraphQL shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const field = try resolvedField(allocator, "{ album_aggregate { count max { album_id } } }");

    const row_set = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"aggregates": {"count": 2, "max.album_id": 5}}
    , .{});
    const envelope = try buildQueryEnvelope(allocator, &schema_model, &.{field}, &.{.{ .ok = row_set }});

    const aggregate = envelope.object.get("data").?.object.get("album_aggregate").?.object;
    try std.testing.expectEqual(@as(i64, 2), aggregate.get("count").?.integer);
    try std.testing.expectEqual(@as(i64, 5), aggregate.get("max").?.object.get("album_id").?.integer);
}

test "a field-level error nulls that field's data and adds a path-tagged error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const field = try resolvedField(allocator, "{ album { title } }");

    const envelope = try buildQueryEnvelope(allocator, &schema_model, &.{field}, &.{.{ .err = "boom" }});

    try std.testing.expect(envelope.object.get("data").?.object.get("album").? == .null);
    const errors = envelope.object.get("errors").?.array;
    try std.testing.expectEqual(@as(usize, 1), errors.items.len);
    try std.testing.expectEqualStrings("boom", errors.items[0].object.get("message").?.string);
    try std.testing.expectEqualStrings("album", errors.items[0].object.get("path").?.array.items[0].string);
}
