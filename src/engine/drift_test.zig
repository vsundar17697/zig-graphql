//! What a catalog change may do to an explicit project: nothing, or a refusal
//! to start. It must never widen or repoint a grant.

const std = @import("std");
const schema = @import("schema");
const graphql_schema = @import("graphql_schema");
const engine = @import("root.zig");

const base: schema.IntrospectionRows = .{
    .tables = &.{
        .{ .schema_name = "public", .table_name = "todo" },
        .{ .schema_name = "public", .table_name = "account" },
        .{ .schema_name = "public", .table_name = "audit" },
    },
    .columns = &.{
        .{ .table_name = "todo", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "todo", .column_name = "user_id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "account", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "audit", .column_name = "id", .pg_type = "integer", .nullable = false },
    },
    .primary_keys = &.{ .{ .table_name = "todo", .column_name = "id" }, .{ .table_name = "account", .column_name = "id" } },
    .foreign_keys = &.{.{ .constraint_name = "todo_user_fk", .table_name = "todo", .column_name = "user_id", .foreign_table_name = "account", .foreign_column_name = "id" }},
};

/// `user` is granted and also decides which rows are visible.
const project =
    \\{"version":1,"tables":["todo","account","audit"],"roles":[{"name":"user","select":[
    \\ {"collection":"todo","columns":["id"],"relationships":["user"],
    \\  "predicate":{"user":{"id":{"_eq":{"session":"x-hasura-user-id"}}}}},
    \\ {"collection":"account","columns":["id"]}]}]}
;

fn sdl(arena: std.mem.Allocator, rows: schema.IntrospectionRows, metadata: []const u8) ![]const u8 {
    const compiled = try engine.compileProject(arena, .{ .rows = rows, .metadata = try schema.metadata.parse(arena, metadata) }, null);
    return graphql_schema.renderSdl(arena, &compiled.roles.get("user").?.type_system);
}

/// A second constraint on `todo.user_id`, sorting before the first.
fn withSecondKey(arena: std.mem.Allocator, name: []const u8) !schema.IntrospectionRows {
    var rows = base;
    rows.foreign_keys = try std.mem.concat(arena, schema.ForeignKeyRow, &.{
        &.{.{ .constraint_name = name, .table_name = "todo", .column_name = "user_id", .foreign_table_name = "audit", .foreign_column_name = "id" }},
        base.foreign_keys,
    });
    return rows;
}

test "changes outside a grant leave the role's schema unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try sdl(arena, base, project);

    var rows = base;
    rows.tables = try std.mem.concat(arena, schema.TableRow, &.{ base.tables, &.{.{ .schema_name = "public", .table_name = "secret" }} });
    rows.columns = try std.mem.concat(arena, schema.ColumnRow, &.{
        base.columns,
        &.{
            .{ .table_name = "todo", .column_name = "internal_note", .pg_type = "text", .nullable = true },
            .{ .table_name = "secret", .column_name = "todo_id", .pg_type = "integer", .nullable = false },
            // Untracked, so even a type the engine cannot read is ignored.
            .{ .table_name = "secret", .column_name = "shape", .pg_type = "raster", .nullable = true },
        },
    });
    rows.foreign_keys = try std.mem.concat(arena, schema.ForeignKeyRow, &.{ base.foreign_keys, &.{
        .{ .constraint_name = "secret_todo_fk", .table_name = "secret", .column_name = "todo_id", .foreign_table_name = "todo", .foreign_column_name = "id" },
    } });
    try std.testing.expectEqualStrings(before, try sdl(arena, rows, project));
}

test "a second foreign key on a column never repoints a relationship" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "a_audit_fk", "z_audit_fk" }) |name| {
        const rows = try withSecondKey(arena, name);
        // Neither key may claim the short name, so the grant stops resolving.
        try std.testing.expectError(error.InvalidGrant, sdl(arena, rows, project));
        const model = try schema.buildSchemaModel(arena, rows);
        const relationships = model.relationships.get("todo").?;
        try std.testing.expect(!relationships.contains("user"));
        try std.testing.expectEqualStrings("account", relationships.get("account_by_user_id").?.target_collection);
        try std.testing.expectEqualStrings("audit", relationships.get("audit_by_user_id").?.target_collection);
    }
    // Declaring the relationship pins it.
    const pinned = try std.mem.replaceOwned(u8, arena, project, "\"roles\"",
        \\"relationships":[{"source":"todo","name":"user","target":"account","kind":"object","columns":[{"source":"user_id","target":"id"}]}],"roles"
    );
    try std.testing.expectEqualStrings(try sdl(arena, base, project), try sdl(arena, try withSecondKey(arena, "a_audit_fk"), pinned));
}

test "names that would shadow each other are refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Bulk update of table `todo_by_pk` and update by key of `todo` share a root.
    var rows = base;
    rows.tables = try std.mem.concat(arena, schema.TableRow, &.{ base.tables, &.{.{ .schema_name = "public", .table_name = "todo_by_pk" }} });
    rows.columns = try std.mem.concat(arena, schema.ColumnRow, &.{ base.columns, &.{.{ .table_name = "todo_by_pk", .column_name = "id", .pg_type = "integer", .nullable = false }} });
    const writes = try schema.metadata.parse(arena,
        \\{"version":1,"tables":["todo","account","todo_by_pk"],"roles":[{"name":"user","select":[
        \\ {"collection":"todo","columns":["id","user_id"],"update_columns":["user_id"],"predicate":{}},
        \\ {"collection":"todo_by_pk","columns":["id"],"update_columns":["id"],"predicate":{}}]}]}
    );
    try std.testing.expectError(error.DuplicateGraphQLFieldName, engine.compileProject(arena, .{ .rows = rows, .metadata = writes }, null));

    const alias = try schema.metadata.parse(arena, "{\"version\":1,\"tables\":[\"todo\",\"account\"],\"collection_names\":{\"todo\":\"account\"}}");
    try std.testing.expectError(error.DuplicateCollectionName, engine.compileProject(arena, .{ .rows = base, .metadata = alias }, null));
}

test "a declared relationship must join comparable columns" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rows = base;
    rows.columns = try std.mem.concat(arena, schema.ColumnRow, &.{ base.columns, &.{
        .{ .table_name = "audit", .column_name = "label", .pg_type = "text", .nullable = false },
        .{ .table_name = "audit", .column_name = "big", .pg_type = "bigint", .nullable = false },
    } });
    const template =
        \\{"version":1,"tables":["todo","account","audit"],"relationships":[
        \\ {"source":"todo","name":"trail","target":"audit","kind":"array","columns":[{"source":"id","target":"COLUMN"}]}]}
    ;
    const text = try schema.metadata.parse(arena, try std.mem.replaceOwned(u8, arena, template, "COLUMN", "label"));
    try std.testing.expectError(error.IncompatibleRelationshipColumns, engine.compileProject(arena, .{ .rows = rows, .metadata = text }, null));
    // Integer widths join.
    const wide = try schema.metadata.parse(arena, try std.mem.replaceOwned(u8, arena, template, "COLUMN", "big"));
    _ = try engine.compileProject(arena, .{ .rows = rows, .metadata = wide }, null);
}

test "a catalog that no longer matches the project stops the start" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The granted column was dropped.
    var rows = base;
    rows.columns = base.columns[1..];
    try std.testing.expectError(error.InvalidGrant, sdl(arena, rows, project));
    // A tracked table was dropped.
    rows = base;
    rows.tables = base.tables[0..2];
    try std.testing.expectError(error.UnknownTrackedTable, sdl(arena, rows, project));
    // A tracked table gained a type the engine cannot read.
    rows = base;
    rows.columns = try std.mem.concat(arena, schema.ColumnRow, &.{ base.columns, &.{.{ .table_name = "todo", .column_name = "shape", .pg_type = "raster", .nullable = true }} });
    try std.testing.expectError(error.UnknownPgType, sdl(arena, rows, project));
    // There is no wildcard: `*` is a column that does not exist.
    const wildcard = try std.mem.replaceOwned(u8, arena, project, "\"columns\":[\"id\"],\"relationships\"", "\"columns\":[\"*\"],\"relationships\"");
    try std.testing.expectError(error.InvalidGrant, sdl(arena, base, wildcard));
}

test "a refusal names the entry of the metadata and what is wrong with it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, anyerror, []const u8, []const u8 }{
        .{ "\"tables\":[]", error.NoTrackedTables, "$.tables", "no table is listed" },
        .{ "\"tables\":[\"todo\"],\"tabels\":1", error.UnknownField, "$.tabels", "there is no such key" },
        .{ "\"tables\":[\"todo\"],\"roles\":[{\"name\":\"a\",\"select\":[{\"collection\":\"todo\",\"columns\":[\"id\"],\"row_filter\":{}}]}]", error.UnknownField, "$.roles[0].select[0].row_filter", "it was removed: write {\"column\": {\"_eq\": value}} in 'predicate' instead, or nothing if it is empty" },
        .{ "\"tables\":[\"todo\"],\"roles\":[{\"name\":\"a\",\"select\":[]},{\"name\":\"b\",\"select\":[{\"collection\":\"todo\",\"columns\":[\"id\"],\"filter\":{}}]}]", error.UnknownField, "$.roles[1].select[0].filter", "there is no such key" },
        .{ "\"tables\":[\"todo\"],\"tables\":[]", error.DuplicateField, "$.tables", "the key is given twice" },
        .{ "\"tables\":[\"todo\",true]", error.UnexpectedToken, "$.tables[1]", "this cannot be read: UnexpectedToken" },
        .{ "\"tables\":[\"todo\"],\"roles\":[{\"select\":[]}]", error.MissingField, "$.roles[0]", "this cannot be read: MissingField" },
        .{ "\"tables\":[?]", error.SyntaxError, "$", "this is not JSON, by line 1, column 24" },
        .{ "\"tables\":[\"todo\",\"absent\"]", error.UnknownTrackedTable, "$.tables[1]", "the database has no table 'absent'" },
        .{ "\"tables\":[\"todo\",\"todo\"]", error.DuplicateTrackedTable, "$.tables[1]", "table 'todo' is listed twice" },
        .{ "\"tables\":[\"todo\",\"audit\"],\"collection_names\":{\"todo\":\"audit\"}", error.DuplicateCollectionName, "$.tables", "'audit' is the name of two tables, public.audit for one" },
        .{ "\"tables\":[\"todo\"],\"column_names\":{\"todo\":{\"nope\":\"x\"}}", error.UnknownRenamedColumn, "$.column_names.todo.nope", "table 'todo' has no column 'nope'" },
        .{ "\"tables\":[\"todo\"],\"column_names\":{\"todo\":{\"id\":\"user_id\"}}", error.DuplicateColumnName, "$.column_names.todo", "'user_id' is the name of two columns" },
        .{ "\"tables\":[\"todo\"],\"enum_tables\":[\"todo\"]", error.InvalidEnumTable, "$.enum_tables[0]", "" },
        .{ "\"tables\":[\"todo\"],\"functions\":[{\"name\":\"find\"}]", error.UnknownTrackedFunction, "$.functions[0]", "'find': the database has no such function" },
        .{ "\"tables\":[\"todo\"],\"root_fields\":{\"todo\":{\"selct\":\"x\"}}", error.UnknownRootOperation, "$.root_fields.todo", "'selct' is no root field's key, such as `select` or `insert_one`" },
        .{ "\"tables\":[\"todo\",\"audit\"],\"relationships\":[{\"name\":\"log\",\"source\":\"todo\",\"target\":\"audit\",\"kind\":\"array\",\"columns\":[{\"source\":\"id\",\"target\":\"todo_id\"}]}]", error.UnknownRelationshipColumn, "$.relationships[0]", "relationship 'log' of 'todo': it joins a column that its table does not have" },
        .{ "\"tables\":[\"todo\",\"audit\"],\"global_ids\":[{\"table\":\"todo\",\"type\":\"Todo\"},{\"table\":\"audit\",\"type\":\"Audit\"}]", error.UnidentifiableTable, "$.global_ids[1]", "'audit': the table is not tracked, or has no primary key" },
        .{ "\"tables\":[\"todo\"],\"pages\":[\"nope\"]", error.UnknownTrackedTable, "$.pages", "" },
    }) |case| {
        var why: engine.Refusal = .{};
        const json = try std.fmt.allocPrint(a, "{{\"version\":1,{s}}}", .{case[0]});
        const failed = if (schema.metadata.parseReasoned(a, json, .{ .arena = a, .into = &why })) |metadata|
            if (engine.compileProject(a, .{ .rows = base, .metadata = metadata }, &why)) |_| error.Accepted else |err| err
        else |err|
            err;
        errdefer std.debug.print("{s}: {t}, {f}\n", .{ case[0], failed, why });
        try std.testing.expectEqualStrings(case[2], why.path);
        if (case[3].len != 0) {
            try std.testing.expectEqualStrings(case[3], why.message);
            try std.testing.expectEqual(case[1], failed);
        }
    }
}
