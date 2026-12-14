//! Which actions compile, who sees them, and what an answer must look like.

const std = @import("std");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");
const graphql_schema = @import("graphql_schema");
const engine = @import("root.zig");
const actions = engine.actions;

const rows: schema.IntrospectionRows = .{
    .tables = &.{.{ .schema_name = "public", .table_name = "todo" }},
    .columns = &.{.{ .table_name = "todo", .column_name = "id", .pg_type = "integer", .nullable = false }},
    .primary_keys = &.{.{ .table_name = "todo", .column_name = "id" }},
    .foreign_keys = &.{},
};

const Type = schema.metadata.ActionType;

const custom: []const Type = &.{
    .{ .name = "In", .kind = .input, .fields = &.{.{ .name = "a", .type = "Int!" }} },
    .{ .name = "Out", .kind = .object, .fields = &.{
        .{ .name = "id", .type = "Int!" },
        .{ .name = "tags", .type = "[Kind!]" },
    } },
    .{ .name = "Kind", .kind = .@"enum", .values = &.{"A"} },
};

const sound: actions.Declaration = .{
    .name = "act",
    .operation = .mutation,
    .arguments = &.{.{ .name = "in", .type = "In!" }},
    .output = "Out",
    .url = "https://handler.invalid/act",
    .roles = &.{"writer"},
};

fn compile(arena: std.mem.Allocator, types: []const Type, declarations: []const actions.Declaration) !engine.Project {
    var metadata = try schema.metadata.parse(arena,
        \\{"version":1,"tables":["todo"],"roles":[
        \\ {"name":"writer","select":[{"collection":"todo","columns":["id"]}]},
        \\ {"name":"reader","select":[{"collection":"todo","columns":["id"]}]}],
        \\ "inherited_roles":[{"name":"both","roles":["reader","writer"]}]}
    );
    metadata.action_types = types;
    metadata.actions = declarations;
    return engine.compileProject(arena, rows, null, metadata);
}

test "a role sees only the actions it may call, and their types" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const project = try compile(arena_state.allocator(), custom, &.{sound});

    try std.testing.expectEqualStrings("mutation_root", project.types.mutation_type_name.?);
    for ([_][]const u8{ "writer", "both" }) |name| {
        const role = project.roles.get(name).?;
        try std.testing.expect(role.type_system.types.contains("In"));
        try std.testing.expect(role.type_system.types.contains("Kind"));
    }
    const reader = project.roles.get("reader").?;
    try std.testing.expect(reader.type_system.mutation_type_name == null);
    try std.testing.expect(!reader.type_system.types.contains("Out"));
}

test "a role may hold nothing but an action" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var metadata = try schema.metadata.parse(arena,
        \\{"version":1,"tables":["todo"],"roles":[{"name":"guest","select":[]}]}
    );
    try std.testing.expectError(error.EmptyRole, engine.compileProject(arena, rows, null, metadata));
    metadata.action_types = custom;
    var call = sound;
    call.operation = .query;
    call.roles = &.{"guest"};
    metadata.actions = &.{call};
    const project = try engine.compileProject(arena, rows, null, metadata);
    const guest = project.roles.get("guest").?.type_system;
    const fields = guest.get(guest.query_type_name).?.object.fields;
    try std.testing.expectEqual(@as(usize, 1), fields.len);
    try std.testing.expectEqualStrings("act", fields[0].name);
}

test "an endpoint can call an action whose input requires fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var metadata = try schema.metadata.parse(arena,
        \\{"version":1,"tables":["todo"],"roles":[{"name":"writer","select":[{"collection":"todo","columns":["id"]}]}]}
    );
    metadata.action_types = custom;
    metadata.actions = &.{sound};
    metadata.endpoints = &.{.{ .name = "act", .method = "POST", .path = "/api/v1/act", .query = "mutation($in: In!) { act(in: $in) { id } }" }};
    const project = try engine.compileProject(arena, rows, null, metadata);
    try std.testing.expectEqualStrings("writer", project.endpoints[0].roles[0]);
    const described = try engine.openapi.text(arena, &project, "writer");
    for ([_][]const u8{ "\"/api/v1/act\"", "\"a\"", "\"id\"" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, described, part) != null);
}

test "an asynchronous action is a mutation and a query of its name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var later = sound;
    later.kind = .asynchronous;
    const project = try compile(arena, custom, &.{later});
    const writer = project.roles.get("writer").?.type_system;
    const document = try graphql_parser.parse(arena, "{ act(id: \"00000000-0000-0000-0000-000000000000\") { id created_at errors output { id tags } } }");
    const coerced = try graphql_schema.resolveOperation(arena, &document, null, null, &writer);
    const field = (try graphql_schema.validateArguments(arena, coerced, &writer)).root_fields[0];

    // Pending: no output yet, though its type is the declared one.
    const pending = try actions.result(arena, &writer, project.actions.find("act").?, field.selection_set, .{ .id = "i", .created_at = "t", .output = null, .errors = null });
    try std.testing.expectEqualStrings(
        "{\"id\":\"i\",\"created_at\":\"t\",\"errors\":null,\"output\":null}",
        try std.json.Stringify.valueAlloc(arena, pending.value, .{}),
    );

    var query = later;
    query.operation = .query;
    var repeated = sound;
    repeated.idempotent = true;
    var named = later;
    named.name = "Out";
    for ([_]actions.Declaration{ query, repeated }) |refused|
        try std.testing.expectError(error.InvalidAction, compile(arena, custom, &.{refused}));
    // Its result is a type of its own name.
    try std.testing.expectError(error.SchemaCollision, compile(arena, custom, &.{named}));
}

test "a declaration that cannot work is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { expected: anyerror, types: []const Type = custom, action: actions.Declaration = sound };
    var cases: std.ArrayListUnmanaged(Case) = .empty;
    const edit = struct {
        fn of(comptime field: []const u8, value: anytype) actions.Declaration {
            var changed = sound;
            @field(changed, field) = value;
            return changed;
        }
    }.of;
    try cases.appendSlice(arena, &.{
        .{ .expected = error.InvalidAction, .action = edit("url", "http://handler.invalid/act") },
        .{ .expected = error.InvalidAction, .action = edit("timeout_seconds", 0) },
        .{ .expected = error.InvalidAction, .action = edit("name", "__act") },
        .{ .expected = error.InvalidAction, .action = edit("headers", &[_]schema.metadata.Validation.Header{.{ .name = "a", .value_from_env = "PGPASSWORD" }}) },
        // A table's field, and a generated write's name.
        .{ .expected = error.SchemaCollision, .action = edit("name", "todo") },
        .{ .expected = error.SchemaCollision, .action = edit("name", "insert_todo") },
        .{ .expected = error.UnknownRole, .action = edit("roles", &[_][]const u8{"nobody"}) },
        // Undeclared, a table's type, and each kind in the other position.
        .{ .expected = error.InvalidActionType, .action = edit("output", "Missing") },
        .{ .expected = error.InvalidActionType, .action = edit("output", "todo") },
        .{ .expected = error.InvalidActionType, .action = edit("output", "In") },
        .{ .expected = error.InvalidActionType, .action = edit("output", "Out!!") },
        .{ .expected = error.SchemaCollision, .types = custom ++ &[_]Type{.{ .name = "todo", .kind = .scalar }} },
        .{ .expected = error.SchemaCollision, .types = custom ++ &[_]Type{.{ .name = "In", .kind = .scalar }} },
        .{ .expected = error.InvalidActionType, .types = custom ++ &[_]Type{.{ .name = "Empty", .kind = .object }} },
    });
    for (cases.items) |case| try std.testing.expectError(case.expected, compile(arena, case.types, &.{case.action}));
    try std.testing.expectError(error.SchemaCollision, compile(arena, custom, &.{ sound, sound }));
}

test "an answer must have the declared type" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project = try compile(arena, custom, &.{sound});
    const document = try graphql_parser.parse(arena, "mutation { act(in: {a: 1}) { key: id tags } }");
    const coerced = try graphql_schema.resolveOperation(arena, &document, null, null, &project.types);
    const field = (try graphql_schema.validateArguments(arena, coerced, &project.types)).root_fields[0];
    const output = project.actions.find("act").?.output;

    const Case = struct { answer: []const u8, becomes: ?[]const u8 };
    for ([_]Case{
        // Undeclared fields are dropped, and a nullable one may be absent.
        .{ .answer = "{\"id\":1,\"secret\":2}", .becomes = "{\"key\":1,\"tags\":null}" },
        .{ .answer = "{\"id\":1,\"tags\":[\"A\"]}", .becomes = "{\"key\":1,\"tags\":[\"A\"]}" },
        .{ .answer = "null", .becomes = "null" },
        .{ .answer = "{}", .becomes = null },
        .{ .answer = "{\"id\":\"1\"}", .becomes = null },
        .{ .answer = "{\"id\":2147483648}", .becomes = null },
        .{ .answer = "{\"id\":1,\"tags\":[\"B\"]}", .becomes = null },
        .{ .answer = "{\"id\":1,\"tags\":[null]}", .becomes = null },
        .{ .answer = "[{\"id\":1}]", .becomes = null },
    }) |case| {
        const answer = try std.json.parseFromSliceLeaky(std.json.Value, arena, case.answer, .{});
        switch (try actions.shape(arena, &project.types, output, field.selection_set, answer)) {
            .value => |value| try std.testing.expectEqualStrings(case.becomes.?, try std.json.Stringify.valueAlloc(arena, value, .{})),
            .invalid => try std.testing.expect(case.becomes == null),
        }
    }
}

test "only a handler's own words reach the caller" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const given = (try actions.refusal(arena, 400, "{\"message\":\"no\",\"extensions\":{\"code\":\"x\"}}")).?;
    try std.testing.expectEqualStrings("{\"code\":\"x\"}", try std.json.Stringify.valueAlloc(arena, given.extensions, .{}));
    const bare = (try actions.refusal(arena, 409, "{\"message\":\"no\",\"code\":\"stock\"}")).?;
    try std.testing.expectEqualStrings("{\"path\":\"$\",\"code\":\"stock\"}", try std.json.Stringify.valueAlloc(arena, bare.extensions, .{}));
    for ([_]struct { u16, []const u8 }{ .{ 500, "{\"message\":\"trace\"}" }, .{ 400, "trace" }, .{ 400, "{\"error\":1}" }, .{ 302, "{}" } }) |answer|
        try std.testing.expect(try actions.refusal(arena, answer[0], answer[1]) == null);
}

test "an output relationship joins declared fields to a table the role reads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Join = Type.Relationship;
    const Field = Type.Field;
    const fields: []const Field = &.{ .{ .name = "todo_id", .type = "Int" }, .{ .name = "all", .type = "[Int!]" } };
    const made = struct {
        fn types(a: std.mem.Allocator, of: []const Field, joins: []const Join) ![]const Type {
            const out = try a.dupe(Type, custom);
            out[1] = .{ .name = "Out", .kind = .object, .fields = of, .relationships = try a.dupe(Join, joins) };
            return out;
        }
    }.types;
    const sound_join: Join = .{ .name = "todos", .kind = .array, .target = "todo", .columns = &.{.{ .source = "todo_id", .target = "id" }} };

    const project = try compile(arena, try made(arena, fields, &.{sound_join}), &.{sound});
    const out = project.roles.get("writer").?.type_system.get("Out").?.object.fields;
    try std.testing.expectEqualStrings("todos", out[2].name);
    try std.testing.expect(out[2].joined and out[2].arguments.len != 0);
    // What the handler sends need not hold it.
    const document = try graphql_parser.parse(arena, "mutation { act(in: {a: 1}) { todos { id } } }");
    const types = &project.types;
    const coerced = try graphql_schema.resolveOperation(arena, &document, null, null, types);
    const field = (try graphql_schema.validateArguments(arena, coerced, types)).root_fields[0];
    const answer = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"todo_id\":1}", .{});
    const shaped = try actions.shape(arena, types, project.actions.find("act").?.output, field.selection_set, answer);
    try std.testing.expectEqualStrings("{\"todos\":null}", try std.json.Stringify.valueAlloc(arena, shaped.value, .{}));

    var bad = sound_join;
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "nothing", "todo_id", "id" },
        .{ "todo", "absent", "id" },
        .{ "todo", "all", "id" },
        .{ "todo", "todo_id", "absent" },
    }) |case| {
        bad.target = case[0];
        bad.columns = &.{.{ .source = case[1], .target = case[2] }};
        try std.testing.expectError(error.InvalidActionType, compile(arena, try made(arena, fields, &.{bad}), &.{sound}));
    }
    var named = sound_join;
    named.name = "todo_id";
    try std.testing.expectError(error.InvalidActionType, compile(arena, try made(arena, fields, &.{named}), &.{sound}));
    // Only what an action answers itself is joined.
    const holder = try std.mem.concat(arena, Type, &.{
        try made(arena, fields, &.{sound_join}),
        &.{.{ .name = "Holder", .kind = .object, .fields = &.{.{ .name = "out", .type = "Out" }} }},
    });
    try std.testing.expectError(error.InvalidActionType, compile(arena, holder, &.{sound}));
}
