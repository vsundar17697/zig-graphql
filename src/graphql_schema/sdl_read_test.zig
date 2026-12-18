const std = @import("std");
const graphql_parser = @import("graphql_parser");
const type_system = @import("type_system.zig");
const input_coercion = @import("input_coercion.zig");
const introspection = @import("introspection.zig");
const sdl = @import("sdl.zig");
const read = @import("sdl_read.zig").read;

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
    const types = try read(a, pets);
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
    const again = try read(a, written);
    try std.testing.expectEqualStrings(written, try sdl.render(a, &again));
}

test "a schema that does not hold together is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "type Query { a: Missing }",
        "type Query { a: Int } type Query { b: Int }",
        "type Query { a: Int a: Int }",
        "type Query { a(x: Int, x: Int): Int }",
        "type Query { a(x: Query): Int }",
        "type Query { a: I } input I { x: Int }",
        "interface I { a: Int! } type Query implements I { a: Int }",
        "interface I { a: Int } type Query implements I { b: Int }",
        "type Query { a: Int } union U = Int",
        "type Query { a: Int } extend type Query { b: Int }",
        "type Query { __a: Int }",
        "type Query { a: Int } scalar String",
        "type Query {}",
        "type Thing { a: Int }",
        "type Query { a: Int",
        "\"\"\" unfinished",
        "type Query { a: Int } union U = Query | Query",
        "type Query { a: Int } enum E { A A }",
        "interface I implements I { a: Int } type Query { a: Int }",
    }) |text| {
        if (read(a, text)) |_| {
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

fn validated(a: std.mem.Allocator, types: *const type_system.TypeSystem, text: []const u8) ![]const graphql_parser.Field {
    const document = try graphql_parser.parse(a, text);
    const resolved = try input_coercion.resolveOperation(a, &document, null, null, types);
    return (try input_coercion.validateArguments(a, resolved, types)).root_fields;
}

test "fields under fragments that may not hold are kept apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const types = try read(a, pets);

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
    const types = try read(a, pets);
    const document = try graphql_parser.parse(a,
        \\{ u: __type(name: "Pet") { kind possibleTypes { name } interfaces { name } fields { name } }
        \\  i: __type(name: "Node") { kind possibleTypes { name } fields { name } }
        \\  o: __type(name: "Dog") { interfaces { kind name } fields { name args { name defaultValue } } } }
    );
    const resolved = try graphql_parser.resolveOperation(a, &document, null, null);
    const data = try introspection.execute(a, &types, resolved.root_fields);
    const text = try std.json.Stringify.valueAlloc(a, data, .{});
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
