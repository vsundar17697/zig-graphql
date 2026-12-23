//! SDL and introspection of a type system made from a database.
const std = @import("std");
const graphql = @import("graphql");
const graphql_types = @import("graphql_types");
const type_system = @import("type_system.zig");
const schema = @import("schema");
const render = graphql_types.renderSdl;
const execute = graphql_types.executeIntrospection;

fn testSchema(allocator: std.mem.Allocator) !schema.SchemaModel {
    return schema.buildSchemaModel(allocator, .{
        .tables = &.{.{ .schema_name = "public", .table_name = "artist" }},
        .columns = &.{
            .{ .table_name = "artist", .column_name = "artist_id", .pg_type = "integer", .nullable = false, .has_default = true },
            .{ .table_name = "artist", .column_name = "name", .pg_type = "text", .nullable = false },
        },
        .primary_keys = &.{.{ .table_name = "artist", .column_name = "artist_id" }},
    });
}

test "render produces a schema block and the artist object type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try type_system.build(allocator, &schema_model);
    const text = try render(allocator, &ts);

    try std.testing.expect(std.mem.indexOf(u8, text, "schema {\n  query: query_root\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "type artist {\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  name: String!\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mutation: mutation_root") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "input artist_insert_input {\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "enum order_by {\n") != null);
}

test "render skips scalar declarations for GraphQL's own built-in scalars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try type_system.build(allocator, &schema_model);
    const text = try render(allocator, &ts);

    try std.testing.expect(std.mem.indexOf(u8, text, "scalar Int") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "scalar String") == null);
}

fn parseAndResolve(allocator: std.mem.Allocator, src: []const u8) ![]const graphql.Field {
    const document = try graphql.parse(allocator, src);
    const resolved = try graphql.resolveOperation(allocator, &document, null, null);
    return resolved.root_fields;
}

test "executes __schema { queryType { name } }" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try type_system.build(allocator, &schema_model);

    const root_fields = try parseAndResolve(allocator, "{ __schema { queryType { name } mutationType { name } } }");
    const result = try execute(allocator, &ts, root_fields);

    const schema_obj = result.object.get("__schema").?.object;
    try std.testing.expectEqualStrings("query_root", schema_obj.get("queryType").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("mutation_root", schema_obj.get("mutationType").?.object.get("name").?.string);
}

test "executes __type(name: ...) for a scalar" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try type_system.build(allocator, &schema_model);

    const root_fields = try parseAndResolve(allocator, "{ __type(name: \"String\") { kind name } }");
    const result = try execute(allocator, &ts, root_fields);

    const type_obj = result.object.get("__type").?.object;
    try std.testing.expectEqualStrings("SCALAR", type_obj.get("kind").?.string);
    try std.testing.expectEqualStrings("String", type_obj.get("name").?.string);
}

test "__type for a nonexistent type returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try type_system.build(allocator, &schema_model);

    const root_fields = try parseAndResolve(allocator, "{ __type(name: \"Nonexistent\") { kind } }");
    const result = try execute(allocator, &ts, root_fields);

    try std.testing.expect(result.object.get("__type").? == .null);
}

test "resolves arbitrarily nested ofType for a NON_NULL LIST NON_NULL wrapped type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try type_system.build(allocator, &schema_model);

    // query_root.artist is [artist!]! -- NON_NULL(LIST(NON_NULL(NAMED artist))).
    const root_fields = try parseAndResolve(allocator,
        \\{ __type(name: "query_root") { fields { name type { kind ofType { kind ofType { kind name } } } } } }
    );
    const result = try execute(allocator, &ts, root_fields);

    const fields = result.object.get("__type").?.object.get("fields").?.array;
    var artist_field: ?std.json.Value = null;
    for (fields.items) |f| {
        if (std.mem.eql(u8, f.object.get("name").?.string, "artist")) artist_field = f;
    }
    const artist_type = artist_field.?.object.get("type").?.object;
    try std.testing.expectEqualStrings("NON_NULL", artist_type.get("kind").?.string);
    const list_type = artist_type.get("ofType").?.object;
    try std.testing.expectEqualStrings("LIST", list_type.get("kind").?.string);
    const inner_non_null = list_type.get("ofType").?.object;
    try std.testing.expectEqualStrings("NON_NULL", inner_non_null.get("kind").?.string);
}

test "executes the standard introspection query's fragment-heavy shape without error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema_model = try testSchema(allocator);
    const ts = try type_system.build(allocator, &schema_model);

    const root_fields = try parseAndResolve(allocator,
        \\query IntrospectionQuery {
        \\  __schema {
        \\    queryType { name }
        \\    mutationType { name }
        \\    types { ...FullType }
        \\    directives { name locations args { ...InputValue } }
        \\  }
        \\}
        \\fragment FullType on __Type {
        \\  kind
        \\  name
        \\  fields(includeDeprecated: true) {
        \\    name
        \\    args { ...InputValue }
        \\    type { ...TypeRef }
        \\    isDeprecated
        \\    deprecationReason
        \\  }
        \\  inputFields { ...InputValue }
        \\  interfaces { ...TypeRef }
        \\  enumValues(includeDeprecated: true) { name isDeprecated deprecationReason }
        \\  possibleTypes { ...TypeRef }
        \\}
        \\fragment InputValue on __InputValue {
        \\  name
        \\  type { ...TypeRef }
        \\  defaultValue
        \\}
        \\fragment TypeRef on __Type {
        \\  kind
        \\  name
        \\  ofType {
        \\    kind
        \\    name
        \\    ofType {
        \\      kind
        \\      name
        \\      ofType {
        \\        kind
        \\        name
        \\        ofType {
        \\          kind
        \\          name
        \\          ofType {
        \\            kind
        \\            name
        \\            ofType {
        \\              kind
        \\              name
        \\            }
        \\          }
        \\        }
        \\      }
        \\    }
        \\  }
        \\}
    );
    const result = try execute(allocator, &ts, root_fields);
    try std.testing.expect(result.object.get("__schema").?.object.get("types").?.array.items.len > 0);
}
