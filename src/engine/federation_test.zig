const std = @import("std");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");
const graphql_schema = @import("graphql_schema");
const engine = @import("root.zig");

const Metadata = schema.metadata.Metadata;

const rows: schema.IntrospectionRows = .{
    .tables = &.{ .{ .schema_name = "public", .table_name = "todo" }, .{ .schema_name = "public", .table_name = "note" } },
    .columns = &.{
        .{ .table_name = "todo", .column_name = "id", .pg_type = "integer", .nullable = false, .has_default = true },
        .{ .table_name = "todo", .column_name = "title", .pg_type = "text", .nullable = false },
        .{ .table_name = "note", .column_name = "body", .pg_type = "text", .nullable = true },
    },
    .primary_keys = &.{.{ .table_name = "todo", .column_name = "id" }},
};

fn compiled(arena: std.mem.Allocator, metadata: Metadata) !engine.Project {
    return engine.compileProject(arena, rows, null, metadata);
}

const base: Metadata = .{
    .version = 1,
    .tables = &.{ "todo", "note" },
    .entities = &.{"todo"},
    .roles = &.{
        .{ .name = "reader", .select = &.{.{ .collection = "todo", .columns = &.{ "id", "title" } }} },
        .{ .name = "keyless", .select = &.{.{ .collection = "todo", .columns = &.{"title"} }} },
    },
    .introspection_disabled = &.{"reader"},
};

test "a role has the entities whose key it reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = try compiled(a, base);
    const reader = project.roles.get("reader").?.type_system;
    try std.testing.expect(reader.get("_Entity").?.union_.members.len == 1);
    const keyless = project.roles.get("keyless").?.type_system;
    try std.testing.expect(keyless.get("_Entity") == null and keyless.get("_Any") == null);
    const text = try engine.federation.sdl(a, &project.model, &reader);
    try std.testing.expect(std.mem.indexOf(u8, text, "type todo @key(fields: \"id\") {") != null);
    for ([_][]const u8{ "_Entity", "_Any", "_Service", "_entities", "_service" }) |added|
        try std.testing.expect(std.mem.indexOf(u8, text, added) == null);
    // What it says is a schema.
    _ = try graphql_schema.readSdl(a, try engine.federation.sdl(a, &project.model, &project.roles.get("keyless").?.type_system));
}

test "`_service` is introspection, and each representation counts as a field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = try compiled(a, base);
    const role = project.roles.get("reader").?;
    const operation = struct {
        fn fields(gpa: std.mem.Allocator, types: *const graphql_schema.TypeSystem, text: []const u8) ![]const graphql_parser.Field {
            const parsed = try graphql_parser.parse(gpa, text);
            const resolved = try graphql_schema.resolveOperation(gpa, &parsed, null, null, types);
            return (try graphql_schema.validateArguments(gpa, resolved, types)).root_fields;
        }
    }.fields;
    try std.testing.expect(role.controls.check(try operation(a, &role.type_system, "{ _service { sdl } }")).? == .introspection);
    var limited = role.controls;
    limited.limits.nodes = 5;
    const two = "{ _entities(representations: [{__typename: \"todo\", id: 1}, {__typename: \"todo\", id: 2}]) " ++
        "{ ... on todo { id title } } }";
    try std.testing.expect(limited.check(try operation(a, &role.type_system, two)).? == .nodes);
    limited.limits.nodes = 6;
    try std.testing.expect(limited.check(try operation(a, &role.type_system, two)) == null);
    // Two fields and the row itself, for each row, out of one budget.
    const selection = (try operation(a, &role.type_system, two))[0].selection_set;
    var budget: usize = 31;
    try std.testing.expect(engine.federation.spend(&budget, 10, selection));
    try std.testing.expect(!engine.federation.spend(&budget, 1, selection));
    try std.testing.expect(!engine.federation.spend(&budget, std.math.maxInt(usize), selection));
}

test "what cannot be an entity stops the project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const []const u8{ &.{"note"}, &.{"absent"}, &.{ "todo", "todo" } }) |entries| {
        var metadata = base;
        metadata.entities = entries;
        try std.testing.expectError(error.UnfederatableTable, compiled(a, metadata));
    }
    var taken = base;
    taken.remote_schemas = &.{.{ .name = "r", .url = "https://r.internal/graphql", .sdl = "type Query { _service: Int }" }};
    try std.testing.expectError(error.RemoteCollision, compiled(a, taken));
    // A project with no entities has none of the fields.
    var none = base;
    none.entities = &.{};
    const project = try compiled(a, none);
    try std.testing.expect(project.types.get("_Service") == null);
    // The bundle of a federated project is made as any other's.
    _ = try engine.bundle.manifest(a, &try compiled(a, base), rows);
}
