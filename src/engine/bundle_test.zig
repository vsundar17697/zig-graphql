const std = @import("std");
const schema = @import("schema");
const engine = @import("root.zig");
const bundle = @import("bundle.zig");

const rows: schema.IntrospectionRows = .{
    .tables = &.{ .{ .schema_name = "public", .table_name = "todo" }, .{ .schema_name = "public", .table_name = "account" } },
    .columns = &.{
        .{ .table_name = "todo", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "todo", .column_name = "user_id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "todo", .column_name = "title", .pg_type = "text", .nullable = false },
        .{ .table_name = "account", .column_name = "id", .pg_type = "integer", .nullable = false },
    },
    .primary_keys = &.{ .{ .table_name = "todo", .column_name = "id" }, .{ .table_name = "account", .column_name = "id" } },
    .foreign_keys = &.{.{ .constraint_name = "todo_user_fk", .table_name = "todo", .column_name = "user_id", .foreign_table_name = "account", .foreign_column_name = "id" }},
};

const project =
    \\{"version":1,"tables":["todo","account"],"roles":[
    \\ {"name":"user","select":[
    \\  {"collection":"todo","columns":["id","title"],"relationships":["user"],"update_columns":["title"],
    \\   "predicate":{"_and":[{"user":{"id":{"_eq":{"session":"x-hasura-user-id"}}}},{"title":{"_neq":""}}]}},
    \\  {"collection":"account","columns":["id"]}]},
    \\ {"name":"auditor","select":[{"collection":"account","columns":["id"]}]}]}
;

/// The same project with every set and every object written the other way round.
const reordered =
    \\{"roles":[
    \\ {"select":[{"columns":["id"],"collection":"account"}],"name":"auditor"},
    \\ {"select":[
    \\  {"columns":["id"],"collection":"account"},
    \\  {"predicate":{"_and":[{"user":{"id":{"_eq":{"session":"x-hasura-user-id"}}}},{"title":{"_neq":""}}]},
    \\   "update_columns":["title"],"relationships":["user"],"columns":["title","id"],"collection":"todo"}],
    \\  "name":"user"}],
    \\ "tables":["account","todo"],"version":1}
;

fn manifest(arena: std.mem.Allocator, catalog: schema.IntrospectionRows, metadata: []const u8) !bundle.Manifest {
    const compiled = try arena.create(engine.Project);
    compiled.* = try engine.compileProject(arena, .{ .rows = catalog, .metadata = try schema.metadata.parse(arena, metadata) }, null);
    return bundle.manifest(arena, compiled, catalog);
}

fn reversed(arena: std.mem.Allocator, comptime Row: type, list: []const Row) ![]const Row {
    const out = try arena.dupe(Row, list);
    std.mem.reverse(Row, out);
    return out;
}

test "order of maps, sets and catalog rows does not change the bundle" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try manifest(arena, rows, project);

    var shuffled = rows;
    shuffled.tables = try reversed(arena, schema.TableRow, rows.tables);
    shuffled.primary_keys = try reversed(arena, schema.PrimaryKeyRow, rows.primary_keys);
    // An untracked table is not part of the project.
    shuffled.tables = try std.mem.concat(arena, schema.TableRow, &.{ shuffled.tables, &.{.{ .schema_name = "public", .table_name = "untracked" }} });
    const second = try manifest(arena, shuffled, reordered);
    try std.testing.expectEqualDeep(first, second);
    // Pinned so that every host, not just two runs on one, must agree. Change
    // it only with `bundle.format` or `bundle.compiler`.
    try std.testing.expectEqualStrings(golden, &first.bundle);
}

const golden = "be78afafafabb03393e82f98f68f3390e6a267996b1280cdfc75800a9610dd12";

test "a change of meaning changes exactly the digests it touches" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try manifest(arena, rows, project);

    // One role's rule.
    const narrowed = try manifest(arena, rows, try std.mem.replaceOwned(u8, arena, project, "\"_neq\":\"\"", "\"_neq\":\"draft\""));
    try std.testing.expectEqualStrings("auditor", narrowed.roles[0].name);
    try std.testing.expectEqualDeep(base.roles[0], narrowed.roles[0]);
    try std.testing.expectEqualStrings(&base.roles[1].sdl, &narrowed.roles[1].sdl);
    try std.testing.expect(!std.mem.eql(u8, &base.roles[1].policy, &narrowed.roles[1].policy));
    try std.testing.expect(!std.mem.eql(u8, &base.bundle, &narrowed.bundle));

    // The join a rule follows, with nothing else changed.
    var moved = rows;
    moved.foreign_keys = &.{.{ .constraint_name = "todo_user_fk", .table_name = "todo", .column_name = "id", .foreign_table_name = "account", .foreign_column_name = "id" }};
    const declared = try std.mem.replaceOwned(u8, arena, project, "\"roles\"",
        \\"relationships":[{"source":"todo","name":"user","target":"account","kind":"object","columns":[{"source":"user_id","target":"id"}]}],"roles"
    );
    const rejoined = try std.mem.replaceOwned(u8, arena, declared, "\"source\":\"user_id\"", "\"source\":\"id\"");
    var keyless = rows;
    keyless.foreign_keys = &.{};
    const before = try manifest(arena, keyless, declared);
    const after = try manifest(arena, keyless, rejoined);
    try std.testing.expectEqualStrings(&before.roles[1].sdl, &after.roles[1].sdl);
    try std.testing.expect(!std.mem.eql(u8, &before.roles[1].policy, &after.roles[1].policy));

    // As does one that a rule follows from a row it looks for elsewhere.
    const alone = "\"name\":\"auditor\",\"select\":[{\"collection\":\"account\",";
    const looking = alone ++ "\"predicate\":{\"_exists\":{\"_table\":\"todo\",\"_where\":{\"user\":{\"id\":{\"_eq\":1}}}}},";
    const seen = try manifest(arena, keyless, try std.mem.replaceOwned(u8, arena, declared, alone, looking));
    const reseen = try manifest(arena, keyless, try std.mem.replaceOwned(u8, arena, rejoined, alone, looking));
    try std.testing.expectEqualDeep(before.roles[0], after.roles[0]);
    try std.testing.expect(!std.mem.eql(u8, &seen.roles[0].policy, &reseen.roles[0].policy));

    // A join no role uses still changes what the operator reads.
    const trail =
        \\{"version":1,"tables":["todo","account"],"relationships":[{"source":"account","name":"trail","target":"todo","kind":"array","columns":[{"source":"id","target":"user_id"}]}]}
    ;
    const unused = try manifest(arena, keyless, trail);
    const redirected = try manifest(arena, keyless, try std.mem.replaceOwned(u8, arena, trail, "\"target\":\"user_id\"", "\"target\":\"id\""));
    try std.testing.expect(!std.mem.eql(u8, &unused.bundle, &redirected.bundle));

    // A new column: the catalog moves, the role's view does not.
    var wider = rows;
    wider.columns = try std.mem.concat(arena, schema.ColumnRow, &.{ rows.columns, &.{.{ .table_name = "todo", .column_name = "secret", .pg_type = "text", .nullable = true }} });
    const grown = try manifest(arena, wider, project);
    try std.testing.expect(!std.mem.eql(u8, &base.catalog, &grown.catalog));
    try std.testing.expect(!std.mem.eql(u8, &base.admin, &grown.admin));
    try std.testing.expectEqualDeep(base.roles[1].sdl, grown.roles[1].sdl);
    try std.testing.expectEqualDeep(base.roles[1].policy, grown.roles[1].policy);
}

test "a tracked function's signature is part of the catalog digest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tracked = try std.mem.replaceOwned(u8, arena, project, "\"roles\"", "\"functions\":[{\"name\":\"find\"}],\"roles\"");

    var declared = rows;
    declared.functions = &.{.{ .function_name = "find", .return_table = "todo", .arguments = 1, .position = 1, .argument_name = "q", .argument_type = "text" }};
    var retyped = rows;
    retyped.functions = &.{.{ .function_name = "find", .return_table = "todo", .arguments = 1, .position = 1, .argument_name = "q", .argument_type = "integer" }};

    const before = try manifest(arena, declared, tracked);
    const after = try manifest(arena, retyped, tracked);
    try std.testing.expect(!std.mem.eql(u8, &before.catalog, &after.catalog));
    try std.testing.expect(!std.mem.eql(u8, &before.bundle, &after.bundle));
}
