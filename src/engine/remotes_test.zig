const std = @import("std");
const schema = @import("schema");
const graphql_schema = @import("graphql_schema");
const engine = @import("root.zig");
const remotes = engine.remotes;

const Declaration = schema.metadata.RemoteSchema;

const pets: []const u8 =
    \\type Query { pet(id: ID!, size: Size): Pet  todo: String  when: When }
    \\type Mutation { feed(id: ID!, food: Food = {grams: 1}): Dog }
    \\interface Named { name: String }
    \\type Dog implements Named { id: ID! name: String friend(limit: Int): [Pet!]! }
    \\type Cat implements Named { id: ID! name: String lives: Int }
    \\union Pet = Dog | Cat
    \\input Food { grams: Int! kind: Size }
    \\enum Size { BIG SMALL }
    \\scalar When
;

fn compiled(arena: std.mem.Allocator, declared: []const Declaration) !engine.Project {
    return engine.compileProject(arena, .{
        .tables = &.{.{ .schema_name = "public", .table_name = "todo" }},
        .columns = &.{.{ .table_name = "todo", .column_name = "id", .pg_type = "integer", .nullable = false, .has_default = true }},
        .primary_keys = &.{.{ .table_name = "todo", .column_name = "id" }},
    }, null, .{ .version = 1, .tables = &.{"todo"}, .remote_schemas = declared });
}

const prefixed: Declaration = .{ .name = "pets", .url = "https://pets.internal/graphql", .sdl = pets, .root_fields = .{ .prefix = "pets_" }, .type_names = .{ .prefix = "Pets" } };

test "a remote's root fields and types are published under their new names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = try compiled(a, &.{prefixed});
    const text = try graphql_schema.renderSdl(a, &project.types);
    for ([_][]const u8{
        "  pets_pet(id: ID!, size: PetsSize): PetsPet\n",
        "  pets_feed(id: ID!, food: PetsFood = {grams: 1}): PetsDog\n",
        "type PetsDog implements PetsNamed {",
        "union PetsPet = PetsDog | PetsCat",
        "scalar When\n",
    }) |expected| std.testing.expect(std.mem.indexOf(u8, text, expected) != null) catch |err| {
        std.debug.print("missing {s} in:\n{s}", .{ expected, text });
        return err;
    };
    try std.testing.expectEqualStrings("pet", project.remotes.find(.query, "pets_pet").?.name);
    try std.testing.expect(project.remotes.find(.query, "todo") == null);
    // A role has none of it.
    try std.testing.expect(std.mem.indexOf(u8, try graphql_schema.renderSdl(a, &project.types), "Query {") == null);
}

test "every type a composed schema names is in it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = try compiled(a, &.{prefixed});
    const graphql_parser = @import("graphql_parser");
    const parsed = try graphql_parser.parse(a, "query " ++ graphql_schema.introspected.query[6..]);
    const resolved = try graphql_parser.resolveOperation(a, &parsed, null, null);
    const data = try graphql_schema.executeIntrospection(a, &project.types, resolved.root_fields);
    // What introspection says reads back as a schema holding the remote's.
    const text = try graphql_schema.introspected.fromIntrospection(a, data);
    const again = try graphql_schema.readSdl(a, text);
    try std.testing.expect(again.get("PetsPet").? == .union_ and again.get("ID").? == .scalar);
    try std.testing.expectEqual(@as(usize, 0), (try graphql_schema.introspected.differences(a, &again, &again)).len);
}

test "what is already published is not replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = "https://pets.internal/graphql";
    const cases = [_]struct { []const Declaration, anyerror }{
        // `todo` is the table's root field.
        .{ &.{.{ .name = "pets", .url = url, .sdl = pets }}, error.RemoteCollision },
        .{ &.{.{ .name = "a", .url = url, .sdl = "type Query { x: todo } type todo { a: Int }" }}, error.RemoteCollision },
        .{ &.{ prefixed, .{ .name = "more", .url = url, .sdl = "type Query { x: PetsDog } type PetsDog { a: Int }" } }, error.RemoteCollision },
        .{ &.{ .{ .name = "a", .url = url, .sdl = "type Query { x: Int }" }, .{ .name = "b", .url = url, .sdl = "type Query { x: Int }" } }, error.RemoteCollision },
        .{ &.{ prefixed, prefixed }, error.InvalidRemoteSchema },
        .{ &.{.{ .name = "a", .url = "http://pets.internal/", .sdl = "type Query { x: Int }" }}, error.InvalidRemoteSchema },
        .{ &.{.{ .name = "a", .url = url, .sdl = "type Query { x: Int }", .headers = &.{.{ .name = "a", .value_from_env = "PGPASSWORD" }} }}, error.InvalidRemoteSchema },
        .{ &.{.{ .name = "a", .url = url, .sdl = "type Query { x: Int }", .timeout_seconds = 0 }}, error.InvalidRemoteSchema },
        .{ &.{.{ .name = "a", .url = url, .sdl = "type Query { x: Int self: Query }" }}, error.InvalidRemoteSchema },
        .{ &.{.{ .name = "a", .url = url, .sdl = "nothing" }}, error.InvalidRemoteSchema },
        .{ &.{.{ .name = "a", .url = url, .sdl = "type Query { x: Int }", .root_fields = .{ .prefix = "a-" } }}, error.InvalidRemoteSchema },
    };
    for (cases, 0..) |case, index| {
        if (compiled(a, case[0])) |_| {
            std.debug.print("case {d} compiled\n", .{index});
            return error.TestUnexpectedResult;
        } else |err| std.testing.expectEqual(case[1], err) catch |failed| {
            std.debug.print("case {d}\n", .{index});
            return failed;
        };
    }
    // Two services with one scalar share it.
    _ = try compiled(a, &.{
        .{ .name = "a", .url = url, .sdl = "type Query { x: When } scalar When" },
        .{ .name = "b", .url = url, .sdl = "type Query { y: When } scalar When" },
    });
}

test "one document asks a service for its fields, values apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = try compiled(a, &.{prefixed});
    const graphql_parser = @import("graphql_parser");
    const parsed = try graphql_parser.parse(a,
        \\query($id: ID!, $size: PetsSize, $limit: Int) {
        \\  first: pets_pet(id: $id, size: BIG) { __typename ... on PetsDog { x: name friend(limit: $limit) { __typename } } ... on PetsCat { x: lives } }
        \\  pets_pet(id: "\") { evil }", size: $size) { ...named }
        \\}
        \\fragment named on PetsNamed { name }
    );
    var variables: std.json.ObjectMap = .empty;
    try variables.put(a, "id", .{ .string = "7" });
    const resolved = try graphql_schema.resolveOperation(a, &parsed, null, .{ .object = variables }, &project.types);
    const fields = (try graphql_schema.validateArguments(a, resolved, &project.types)).root_fields;
    const call = try remotes.document(a, &project.remotes, 0, .query, fields, resolved.unset_variables);
    try std.testing.expectEqualStrings("query($v0: ID!, $v1: Size, $v2: ID!) { first: pet(id: $v0, size: $v1) { __typename ... on Dog { x: name } ... on Dog { friend { __typename } } ... on Cat { x: lives } } pets_pet: pet(id: $v2) { ... on Named { name } } }", call.query);
    try std.testing.expectEqualStrings(
        \\{"v0":"7","v1":"BIG","v2":"\") { evil }"}
    , try std.json.Stringify.valueAlloc(a, call.variables, .{}));

    const answered = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"pets_pet":{"name":"n","secret":1},"first":{"extra":true,"friend":[{"secret":2,"__typename":"Cat"}],"x":"a","__typename":"Dog"}}
    , .{});
    var shaped: std.json.ObjectMap = .empty;
    for (fields) |field| try shaped.put(a, field.responseKey(), try remotes.answer(a, &project.remotes.items[0], field.selection_set, answered.object.get(field.responseKey()).?));
    // What was asked for, in the order asked, under published type names.
    try std.testing.expectEqualStrings(
        \\{"first":{"__typename":"PetsDog","x":"a","friend":[{"__typename":"PetsCat"}]},"pets_pet":{"name":"n"}}
    , try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = shaped }, .{}));
}
