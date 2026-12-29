const std = @import("std");
const json = @import("json");
const graphql_parser = @import("graphql");
const type_system = @import("types.zig");
const prepare = @import("validate.zig").prepare;
const introspection = @import("introspection.zig");
const sdl = @import("sdl.zig");
const sdl_read = @import("sdl_read.zig");
const read = sdl_read.read;

const pets =
    \\"""A service of pets, with a "quote"."""
    \\schema { query: Root subscription: Root }
    \\directive @tag(name: String!) repeatable on | OBJECT | FIELD_DEFINITION
    \\
    \\interface Node { id: ID! }
    \\interface Named implements Node { id: ID!  name: String }
    \\"a dog" type Dog implements Named & Node @tag(name: "d") {
    \\  id: ID!
    \\  name: String!
    \\  "how loud" bark(times: Int! = 1, at: Filter = {words: ["a)", "b}"], n: -1.5}): String @deprecated(reason: "no")
    \\}
    \\type Cat implements Node { id: ID! lives: Int! }
    \\union Pet = | Dog | Cat
    \\input Filter { words: [String!] n: Float = 2 }
    \\enum Size { BIG "small one" SMALL }
    \\scalar When
    \\type Root { pet(id: ID!, size: Size): Pet  node: Node  named: [Named!]!  when: When }
;

test "a schema with interfaces and unions is read and written back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const types = try read(a, pets, &.{}, .none);
    try std.testing.expectEqualStrings("Root", types.query_type_name);
    try std.testing.expect(types.mutation_type_name == null);
    const written = try sdl.render(a, &types);
    for ([_][]const u8{
        "interface Named implements Node {",
        "type Dog implements Named & Node {",
        "union Pet = Dog | Cat",
        "bark(times: Int! = 1, at: Filter = {words: [\"a)\", \"b}\"], n: -1.5}): String",
        "n: Float = 2",
    }) |expected| std.testing.expect(std.mem.indexOf(u8, written, expected) != null) catch |err| {
        std.debug.print("missing {s} in:\n{s}", .{ expected, written });
        return err;
    };
    // What it writes reads back to the same text.
    const again = try read(a, written, &.{}, .none);
    try std.testing.expectEqualStrings(written, try sdl.render(a, &again));
}

test "a schema that does not hold together says where" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep = @as([40]u8, @splat('['));
    for ([_][2][]const u8{
        .{ "type Query { a: Missing }", "'Query.a' is of the type 'Missing', which is not declared" },
        .{ "type Query { a: Int } type Query { b: Int }", "'Query' is declared twice" },
        .{ "type Query { a: Int a: Int }", "'Query' has two fields 'a'" },
        .{ "type Query { a(x: Int, x: Int): Int }", "the argument 'x' is declared twice, at line 1, column 24" },
        .{ "type Query { a(x: Query): Int }", "'x' in 'a' is of the type 'Query', which is answered and not sent" },
        .{ "type Query { a(x: Missing): Int }", "'x' in 'a' is of the type 'Missing', which is not declared" },
        .{ "type Query { a: I } input I { x: Int }", "'Query.a' is of the type 'I', which is sent and not answered" },
        .{ "interface I { a: Int! } type Query implements I { a: Int }", "'Query.a' is 'Int', and 'Int!' in 'I', which it implements" },
        .{ "interface I { a: Int } type Query implements I { b: Int }", "'Query' implements 'I' and has no field 'a'" },
        .{ "type Query implements I { b: Int }", "'Query' implements 'I', which is not declared" },
        .{ "type Query { a: Int } union U = Int", "'U' lists 'Int', which is not declared as a 'type'" },
        .{ "type Query { a: Int } union U = Missing", "'U' lists 'Missing', which is not declared" },
        .{ "type Query { a: Int }\n  extend type Query { b: Int }", "unexpected 'extend' at line 2, column 3" },
        .{ "type Query { __a: Int }", "'__a' starts with '__', as only the names of GraphQL itself do" },
        .{ "type Query { a: Int } scalar String", "'String' is a type of GraphQL itself, and is not declared" },
        .{ "type Query {}", "'Query' has no field" },
        .{ "type Query { a: Int } enum E {}", "'E' has no value" },
        .{ "type Thing { a: Int }", "there is no type 'Query', and no 'schema' that names another" },
        .{ "", "there is no type 'Query', and no 'schema' that names another" },
        .{ "schema { mutation: M } type M { a: Int }", "'schema' names no type for 'query'" },
        .{ "schema { query: Q }", "'schema' names 'Q', which is not declared" },
        .{ "schema { query: Q } scalar Q", "operations start at 'Q', which is not declared as a 'type'" },
        .{ "schema { query: Q } schema { query: Q }", "'schema' stands twice" },
        .{ "schema { queries: Q } type Q { a: Int }", "unexpected 'queries' at line 1, column 10" },
        .{ "type Query { a: Int", "unexpected end at line 1, column 20" },
        .{ "type Query { a Int }", "unexpected 'Int' at line 1, column 16" },
        .{ "type Query { a: \u{e9} }", "unexpected '\u{e9}' at line 1, column 17" },
        .{ "\n \"\"\" unfinished", "unexpected '\"' at line 2, column 2" },
        .{ "type Query { a: " ++ deep ++ "Int }", "a type or a value nests over 32 deep" },
        .{ "type Query { a: Int } union U = Query | Query", "'U' lists 'Query' twice" },
        .{ "type Query { a: Int } enum E { A A }", "'E' lists 'A' twice" },
        .{ "interface I implements I { a: Int } type Query { a: Int }", "'I' implements 'I', which is no other interface" },
        .{ "type Query @preset(value: 1) { a: Int }", "@preset belongs to an argument or a field of an input, and stands elsewhere at line 1, column 12" },
        .{ "type Query { a(x: Int @preset): Int }", "@preset has no 'value' at line 1, column 23" },
        .{ "type Query { a(x: Int @preset(value: 1) @preset(value: 2)): Int }", "@preset stands twice in one place at line 1, column 41" },
        .{ "type Query { a(x: Int @preset(value: 1, static: 2)): Int }", "@preset takes one 'value', and 'static', which is true or false: not 'static: 2'" },
    }) |case| {
        var why: graphql_parser.Refusal = .{};
        const snapshot: graphql_parser.Place = .{};
        if (sdl_read.readPermission(a, case[0], &snapshot.field("sdl"), .{ .arena = a, .into = &why })) |_| {
            std.debug.print("accepted: {s}\n", .{case[0]});
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.InvalidSchema, err);
        try std.testing.expectEqualStrings(case[1], why.message);
        try std.testing.expectEqualStrings("$.sdl", why.path);
    }
}

fn validated(a: std.mem.Allocator, types: *const type_system.TypeSystem, text: []const u8) ![]const graphql_parser.Field {
    const document = try graphql_parser.parse(a, text);
    return (try prepare(a, &document, null, null, types, null)).root_fields;
}

test "fields under fragments that may not hold are kept apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const types = try read(a, pets, &.{}, .none);

    // One name, two types: neither is the other's field.
    const fields = try validated(a, &types,
        \\{ pet(id: "1") { __typename ... on Dog { x: name } ... on Cat { x: lives } ... on Node { id } ...d } }
        \\fragment d on Dog { bark }
    );
    const children = fields[0].selection_set;
    try std.testing.expectEqual(@as(usize, 5), children.len);
    try std.testing.expectEqualStrings("Dog", children[1].fragment_types[0]);
    try std.testing.expectEqualStrings("lives", children[2].name);

    // A required argument with a default may be left out.
    _ = try validated(a, &types, "{ node { ... on Named { ... on Dog { bark } name } } }");
    _ = try validated(a, &types, "{ named { id name ... on Dog { bark(times: 3) } } }");

    const refused = [_]struct { []const u8, anyerror }{
        .{ "{ pet(id: \"1\") { id } }", error.UnknownOutputField },
        .{ "{ pet(id: \"1\") { ... on Dog { lives } } }", error.UnknownOutputField },
        .{ "{ node { name } }", error.UnknownOutputField },
        .{ "{ node { ... on Root { when } } }", error.InvalidFragmentType },
        .{ "{ named { ... on Cat { lives } } }", error.InvalidFragmentType },
        .{ "{ pet(id: \"1\") { ... on Missing { id } } }", error.InvalidFragmentType },
        .{ "{ node }", error.MissingSelection },
        .{ "{ pet(id: \"1\") { ... on Dog { x: name x: id } } }", error.ConflictingFields },
    };
    for (refused) |case| {
        std.testing.expectError(case[1], validated(a, &types, case[0])) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            return err;
        };
    }
}

test "introspection names interfaces, unions and what each may be" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const types = try read(a, pets, &.{}, .none);
    const document = try graphql_parser.parse(a,
        \\{ u: __type(name: "Pet") { kind possibleTypes { name } interfaces { name } fields { name } }
        \\  i: __type(name: "Node") { kind possibleTypes { name } fields { name } }
        \\  o: __type(name: "Dog") { interfaces { kind name } fields { name args { name defaultValue } } } }
    );
    const data = try introspection.execute(a, &types, (try prepare(a, &document, null, null, &types, null)).root_fields);
    const text = try json.text(a, data);
    for ([_][]const u8{
        \\"u":{"kind":"UNION","possibleTypes":[{"name":"Dog"},{"name":"Cat"}],"interfaces":null,"fields":null}
        ,
        \\"i":{"kind":"INTERFACE","possibleTypes":[{"name":"Cat"},{"name":"Dog"}],"fields":[{"name":"id"}]}
        ,
        \\{"interfaces":[{"kind":"INTERFACE","name":"Named"},{"kind":"INTERFACE","name":"Node"}]
        ,
        \\{"name":"times","defaultValue":"1"}
        ,
    }) |expected| std.testing.expect(std.mem.indexOf(u8, text, expected) != null) catch |err| {
        std.debug.print("missing {s} in:\n{s}\n", .{ expected, text });
        return err;
    };
}
