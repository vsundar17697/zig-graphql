const std = @import("std");
const graphql = @import("graphql");
const schema = @import("types.zig");
const prepare = @import("validate.zig").prepare;
const read = @import("sdl_read.zig").read;

const Allocator = std.mem.Allocator;

const shop =
    \\schema { query: query_root mutation: mutation_root }
    \\scalar bigint scalar numeric scalar uuid scalar jsonb scalar vector scalar geometry
    \\enum order_by { asc desc }
    \\input bigint_comparison_exp { _eq: bigint _in: [bigint!] _is_null: Boolean }
    \\input jsonb_comparison_exp { _contains: jsonb }
    \\input String_array_comparison_exp { _eq: [String!] _in: [[String!]!] }
    \\input item_bool_exp { _and: [item_bool_exp!] _not: item_bool_exp id: bigint_comparison_exp tags: String_array_comparison_exp more: jsonb_comparison_exp }
    \\input item_order_by { id: order_by }
    \\input item_insert_input { id: bigint name: String tags: [String!] more: jsonb }
    \\input item_pk { id: bigint! }
    \\type item { id: bigint! name: String owner: owner }
    \\type owner { id: uuid! }
    \\type query_root {
    \\  item(where: item_bool_exp, order_by: [item_order_by!], limit: Int): [item!]!
    \\  item_by_pk(id: bigint!): item
    \\  value(i: Int, f: Float, b: Boolean, s: String, d: ID, u: uuid, n: numeric, v: vector, g: geometry, r: Int! = 3): Int
    \\}
    \\type mutation_root { insert_item(objects: [item_insert_input!]!): item  update_item(pk_columns: item_pk!, _set: item_insert_input): item }
;

fn types(a: Allocator) !schema.TypeSystem {
    var out = try read(a, shop);
    for ([_]struct { []const u8, schema.Takes }{
        .{ "bigint", .integer }, .{ "numeric", .number }, .{ "uuid", .text }, .{ "vector", .list }, .{ "geometry", .object },
    }) |entry| out.types.getPtr(entry[0]).?.scalar = entry[1];
    for ([_][2][]const u8{ .{ "String_array_comparison_exp", "_eq" }, .{ "String_array_comparison_exp", "_in" }, .{ "item_insert_input", "tags" } }) |place| {
        const fields = try a.dupe(schema.InputField, out.get(place[0]).?.input_object.fields);
        for (fields) |*field| if (std.mem.eql(u8, field.name, place[1])) {
            field.rule = .array;
        };
        out.types.getPtr(place[0]).?.input_object.fields = fields;
    }
    const roots = try a.dupe(schema.ObjectField, out.get("query_root").?.object.fields);
    const arguments = try a.dupe(schema.FieldArgument, roots[0].arguments);
    arguments[2].rule = .count;
    roots[0].arguments = arguments;
    out.types.getPtr("query_root").?.object.fields = roots;
    return out;
}

fn json(a: Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

/// A value as GraphQL writes it, to compare by.
fn written(a: Allocator, value: graphql.Value) Allocator.Error![]const u8 {
    return switch (value) {
        .null_ => "null",
        .boolean => |truth| if (truth) "true" else "false",
        .int => |number| std.fmt.allocPrint(a, "{d}", .{number}),
        .float => |number| std.fmt.allocPrint(a, "{d}", .{number}),
        .decimal, .enum_ => |text| text,
        .string => |text| std.fmt.allocPrint(a, "\"{s}\"", .{text}),
        .variable => |name| std.fmt.allocPrint(a, "${s}", .{name}),
        .list => |items| {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            for (items) |item| try out.print(a, "{s}{s}", .{ if (out.items.len == 0) "" else " ", try written(a, item) });
            return std.fmt.allocPrint(a, "[{s}]", .{out.items});
        },
        .object => |fields| {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            for (fields) |field| try out.print(a, "{s}{s}:{s}", .{ if (out.items.len == 0) "" else " ", field.name, try written(a, field.value) });
            return std.fmt.allocPrint(a, "{{{s}}}", .{out.items});
        },
    };
}

test "a refusal says what does not fit, and where" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const known = try types(a);
    const Case = struct { []const u8, []const u8, anyerror, []const u8, []const u8 };
    for ([_]Case{
        // Fields.
        .{ "{ nope }", "{}", error.UnknownOutputField, "$.selectionSet.nope", "field 'nope' not found in type: 'query_root'" },
        .{ "{ x: item { nope } }", "{}", error.UnknownOutputField, "$.selectionSet.item.selectionSet.nope", "field 'nope' not found in type: 'item'" },
        .{ "{ item { ...F } } fragment F on item { nope }", "{}", error.UnknownOutputField, "$.selectionSet.item.selectionSet.nope", "field 'nope' not found in type: 'item'" },
        .{ "{ item { ... on owner { id } } }", "{}", error.InvalidFragmentType, "$.selectionSet.item.selectionSet", "a fragment on 'owner' never applies to 'item'" },
        .{ "{ item }", "{}", error.MissingSelection, "$.selectionSet.item.selectionSet", "missing selection set for 'item'" },
        .{ "{ item { id { x } } }", "{}", error.UnknownOutputField, "$.selectionSet.item.selectionSet.id", "unexpected subselection set for non-object field" },
        .{ "{ item { nope @skip(if: true) } }", "{}", error.UnknownOutputField, "$.selectionSet.item.selectionSet.nope", "field 'nope' not found in type: 'item'" },
        .{ "subscription { item { id } }", "{}", error.UnknownOutputField, "$", "no subscriptions exist" },
        .{ "{ item { __typename { x } } }", "{}", error.UnknownOutputField, "$.selectionSet.item.selectionSet.__typename", "unexpected subselection set for non-object field" },
        // The schema's own.
        .{ "{ __schema { nope } }", "{}", error.UnknownOutputField, "$.selectionSet.__schema.selectionSet.nope", "field 'nope' not found in type: '__Schema'" },
        .{ "{ __schema }", "{}", error.MissingSelection, "$.selectionSet.__schema.selectionSet", "missing selection set for '__Schema'" },
        .{ "{ __type { name } }", "{}", error.InvalidFieldArgument, "$.selectionSet.__type.args.name", "missing required field 'name'" },
        .{ "mutation { __schema { types { name } } }", "{}", error.UnknownOutputField, "$.selectionSet.__schema", "field '__schema' not found in type: 'mutation_root'" },
        // Arguments and input fields.
        .{ "{ item(nope: 1) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item", "'item' has no argument named 'nope'" },
        .{ "{ item(limit: 1, limit: 2) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.limit", "'limit' is given more than once" },
        .{ "{ item_by_pk { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item_by_pk.args.id", "missing required field 'id'" },
        .{ "{ item(where: {_and: [{}, {nope: 1}]}) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.where._and[1].nope", "field 'nope' not found in type: 'item_bool_exp'" },
        .{ "{ item(where: {id: {_eq: 1, _eq: 2}}) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.where.id._eq", "'_eq' is given more than once" },
        .{ "{ item(where: {more: {_contains: [{a: 1, a: 2}]}}) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.where.more._contains", "'a' is given more than once" },
        .{ "mutation { update_item(pk_columns: {}) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.update_item.args.pk_columns.id", "missing required field 'id'" },
        // Kinds of value.
        .{ "{ item(where: 5) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.where", "expected an object for type 'item_bool_exp', but found an integer" },
        .{ "{ item(limit: -1) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.limit", "expected a non-negative 32-bit integer for type 'Int', but found an integer" },
        .{ "{ item(limit: \"1\") { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.limit", "expected a non-negative 32-bit integer for type 'Int', but found a string" },
        .{ "{ item(order_by: {id: up}) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.order_by[0].id", "expected one of the values ['asc', 'desc'] for type 'order_by', but found 'up'" },
        .{ "{ item(order_by: {id: \"asc\"}) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.order_by[0].id", "expected an enum value for type 'order_by', but found a string" },
        .{ "{ item_by_pk(id: null) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item_by_pk.args.id", "unexpected null value for type 'bigint'" },
        .{ "{ item_by_pk(id: 1.5) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item_by_pk.args.id", "expected a 64-bit integer for type 'bigint', but found a float" },
        .{ "{ item_by_pk(id: 9223372036854775808) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item_by_pk.args.id", "expected a 64-bit integer for type 'bigint', but found an integer" },
        .{ "{ value(u: 5) }", "{}", error.InvalidFieldArgument, "$.selectionSet.value.args.u", "expected a string for type 'uuid', but found an integer" },
        .{ "{ value(n: true) }", "{}", error.InvalidFieldArgument, "$.selectionSet.value.args.n", "expected a number for type 'numeric', but found a boolean" },
        .{ "{ value(g: \"x\") }", "{}", error.InvalidFieldArgument, "$.selectionSet.value.args.g", "expected an object for type 'geometry', but found a string" },
        .{ "{ value(s: word) }", "{}", error.InvalidFieldArgument, "$.selectionSet.value.args.s", "expected a string for type 'String', but found an enum value" },
        .{ "mutation { insert_item(objects: null) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.insert_item.args.objects", "expected a list, but found null" },
        .{ "mutation { insert_item(objects: [null]) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.insert_item.args.objects[0]", "expected an object for type 'item_insert_input', but found null" },
        // No condition is left out of a filter.
        .{ "{ item(where: {id: null}) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.where.id", "expected an object for type 'bigint_comparison_exp', but found null" },
        .{ "{ item(where: {_and: null}) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.where._and", "expected a list, but found null" },
        .{ "query($a: bigint) { item(where: {id: {_eq: $a}}) { id } }", "{}", error.InvalidVariableValue, "$.selectionSet.item.args.where.id._eq", "unexpected null value for type 'bigint'" },
        .{ "query($a: bigint_comparison_exp) { item(where: {id: $a}) { id } }", "{}", error.InvalidVariableValue, "$.selectionSet.item.args.where.id", "expected an object for type 'bigint_comparison_exp', but found null" },
        .{ "query($a: item_bool_exp) { item(where: {_not: $a}) { id } }", "{\"a\": {\"id\": {\"_eq\": null}}}", error.InvalidVariableValue, "$.selectionSet.item.args.where._not.id._eq", "unexpected null value for type 'bigint'" },
        // Variables.
        .{ "query($a: String) { item(limit: $a) { id } }", "{\"a\": \"1\"}", error.InvalidVariablePosition, "$.selectionSet.item.args.limit", "variable 'a' is declared as 'String', but used where 'Int' is expected" },
        .{ "query($a: [Int!]) { item(where: {id: {_in: $a}}) { id } }", "{\"a\": [1]}", error.InvalidVariablePosition, "$.selectionSet.item.args.where.id._in", "variable 'a' is declared as '[Int!]', but used where '[bigint!]' is expected" },
        .{ "query($a: bigint) { item_by_pk(id: $a) { id } }", "{\"a\": 1}", error.InvalidVariablePosition, "$.selectionSet.item_by_pk.args.id", "variable 'a' is declared as 'bigint', but used where 'bigint!' is expected" },
        .{ "query($a: bigint = 1) { item_by_pk(id: $a) { id } }", "{\"a\": null}", error.InvalidVariableValue, "$.selectionSet.item_by_pk.args.id", "unexpected null value for type 'bigint'" },
        .{ "query($a: Int) { item(limit: $a) { id } }", "{\"a\": 1.5}", error.InvalidVariableValue, "$.selectionSet.item.args.limit", "expected a non-negative 32-bit integer for type 'Int', but found a number" },
        .{ "query($a: Int) { item(limit: $a) { id } }", "{\"a\": 3000000000}", error.InvalidVariableValue, "$.selectionSet.item.args.limit", "expected a non-negative 32-bit integer for type 'Int', but found a number" },
        .{ "query($a: [bigint!]) { item(where: {id: {_in: $a}}) { id } }", "{\"a\": [1, null]}", error.InvalidVariableValue, "$.selectionSet.item.args.where.id._in[1]", "unexpected null value for type 'bigint'" },
        .{ "query($a: item_bool_exp) { item(where: $a) { id } }", "{\"a\": {\"nope\": 1}}", error.InvalidVariableValue, "$.selectionSet.item.args.where.nope", "field 'nope' not found in type: 'item_bool_exp'" },
        .{ "query($a: order_by) { item(order_by: {id: $a}) { id } }", "{\"a\": 5}", error.InvalidVariableValue, "$.selectionSet.item.args.order_by[0].id", "expected an enum value for type 'order_by', but found a number" },
        .{ "{ item(limit: $a) { id } }", "{}", error.UndefinedVariable, "$", "unbound variable \"a\"" },
        .{ "query($a: Int) { item { id } }", "{\"a\": 1}", error.InvalidVariableValue, "$", "unexpected variables in variableValues: a" },
        .{ "query($a: Int = \"x\") { item(limit: $a) { id } }", "{}", error.InvalidFieldArgument, "$.selectionSet.item.args.limit", "expected a non-negative 32-bit integer for type 'Int', but found a string" },
        // One name, two fields.
        .{ "{ item { a: id a: name } }", "{}", error.ConflictingFields, "$.selectionSet.item.selectionSet", "selection of both 'id' and 'name' specify the same response name, 'a'" },
        .{ "query($a: Int = 1, $b: Int = 1) { item(limit: $a) { id } item(limit: $b) { id } }", "{}", error.ConflictingFields, "$.selectionSet", "inconsistent arguments between multiple selections of field 'item'" },
        // v2's directive.
        .{ "query @cached(ttl: \"x\") { item { id } }", "{}", error.InvalidFieldArgument, "$.cached.args.ttl", "expected a 32-bit integer for type 'Int', but found a string" },
        .{ "query @cached(nope: 1) { item { id } }", "{}", error.InvalidFieldArgument, "$.cached", "'cached' has no argument named 'nope'" },
    }) |case| {
        const document = try graphql.parse(a, case[0]);
        var why: graphql.Refusal = .{};
        const refused = prepare(a, &document, null, try json(a, case[1]), &known, &why);
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        try std.testing.expectError(case[2], refused);
        try std.testing.expectEqualStrings(case[4], why.message);
        try std.testing.expectEqualStrings(case[3], why.path);
        // One who asks for no reason is refused all the same.
        try std.testing.expectError(case[2], prepare(a, &document, null, try json(a, case[1]), &known, null));
    }
}

test "a value ends in the form its place takes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const known = try types(a);
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        // One value for a list, and one more list around it.
        .{ "{ item(order_by: {id: asc}) { id } }", "{}", "{order_by:[{id:asc}]}" },
        .{ "{ item(where: {_and: {id: {_in: 5}}}) { id } }", "{}", "{where:{_and:[{id:{_in:[5]}}]}}" },
        // An argument or field is absent where its variable is, and null where that is.
        .{ "query($a: Int, $w: item_bool_exp) { item(limit: $a, where: $w) { id } }", "{}", "{}" },
        .{ "query($a: Int) { item(limit: $a) { id } }", "{\"a\": null}", "{limit:null}" },
        .{ "mutation($n: String) { insert_item(objects: [{id: 1, name: $n}]) { id } }", "{}", "{objects:[{id:1}]}" },
        .{ "mutation($n: String) { insert_item(objects: [{id: 1, name: $n}]) { id } }", "{\"n\": null}", "{objects:[{id:1 name:null}]}" },
        // One that has a default is what it says, unless told otherwise.
        .{ "query($a: Int = 7) { item(limit: $a) { id } }", "{}", "{limit:7}" },
        .{ "query($a: bigint = 7) { item_by_pk(id: $a) { id } }", "{}", "{id:7}" },
        .{ "query($a: Int) { value(r: $a) }", "{}", "{}" },
        // Text for a number or truth value, from a variable.
        .{ "query($i: Int, $f: Float, $b: Boolean) { value(i: $i, f: $f, b: $b) }", "{\"i\": \"-7\", \"f\": \"1.5\", \"b\": \"true\"}", "{i:-7 f:1.5 b:true}" },
        .{ "query($i: Int, $f: Float) { value(i: $i, f: $f) }", "{\"i\": 2.0, \"f\": 2}", "{i:2 f:2}" },
        // PostgreSQL reads the text of its own types.
        .{ "query($n: numeric, $u: uuid) { value(n: $n, u: $u) }", "{\"n\": \"1.50\", \"u\": \"any\"}", "{n:\"1.50\" u:\"any\"}" },
        .{ "{ value(n: 1.5, u: \"any\", v: [1, 2], d: 5) }", "{}", "{n:1.5 u:\"any\" v:[1 2] d:5}" },
        .{ "{ item_by_pk(id: \"9007199254740993\") { id } }", "{}", "{id:\"9007199254740993\"}" },
        // An array column's value: its text, its nulls, and one element for all.
        .{ "{ item(where: {tags: {_eq: \"{a,b}\"}}) { id } }", "{}", "{where:{tags:{_eq:\"{a,b}\"}}}" },
        .{ "{ item(where: {tags: {_in: [\"{a}\", [\"b\", null]]}}) { id } }", "{}", "{where:{tags:{_in:[\"{a}\" [\"b\" null]]}}}" },
        .{ "query($t: [String!]) { item(where: {tags: {_eq: $t}}) { id } }", "{\"t\": [\"a\", null]}", "{where:{tags:{_eq:[\"a\" null]}}}" },
        // In a value of any kind, a variable is a value or null, never left out.
        .{ "query($x: Int) { item(where: {more: {_contains: {a: $x, b: [$x]}}}) { id } }", "{\"x\": 1}", "{where:{more:{_contains:{a:1 b:[1]}}}}" },
        .{ "query($x: Int) { item(where: {more: {_contains: {a: $x, b: [$x]}}}) { id } }", "{}", "{where:{more:{_contains:{a:null b:[null]}}}}" },
        // A document may bring no filter, and an unused variable is no matter unless given.
        .{ "query($a: Int, $b: nothing) { item(where: null, limit: 1) { id } }", "{\"other\": 1}", "{where:null limit:1}" },
        .{ "query($t: Int!) @cached(ttl: $t) { item { id } }", "{\"t\": 5}", "{}" },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        const document = try graphql.parse(a, case[0]);
        var why: graphql.Refusal = .{};
        const operation = prepare(a, &document, null, try json(a, case[1]), &known, &why) catch |err| {
            std.debug.print("{t}: {s} at {s}\n", .{ err, why.message, why.path });
            return err;
        };
        const arguments = try a.alloc(graphql.ObjectField, operation.root_fields[0].arguments.len);
        for (operation.root_fields[0].arguments, arguments) |argument, *field| field.* = .{ .name = argument.name, .value = argument.value };
        try std.testing.expectEqualStrings(case[2], try written(a, .{ .object = arguments }));
    }
}

test "values are counted wherever a variable puts them, and nest only so deep" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const known = try types(a);

    var items: std.json.Array = .init(a);
    for (0..10_000) |_| try items.append(.{ .integer = 1 });
    var variables: std.json.ObjectMap = .empty;
    try variables.put(a, "ids", .{ .array = items });
    for ([_][2][]const u8{ .{ "[bigint!]", "id: {_in: $ids}" }, .{ "jsonb", "more: {_contains: $ids}" } }) |use| {
        for ([_]usize{ 20, 30 }) |uses| {
            var text: std.ArrayListUnmanaged(u8) = .empty;
            try text.print(a, "query($ids: {s}) {{", .{use[0]});
            for (0..uses) |index| try text.print(a, " a{d}: item(where: {{{s}}}) {{ id }}", .{ index, use[1] });
            try text.appendSlice(a, " }");
            const document = try graphql.parse(a, text.items);
            const prepared = prepare(a, &document, null, .{ .object = variables }, &known, null);
            if (uses == 20) _ = try prepared else try std.testing.expectError(error.DocumentTooComplex, prepared);
        }
    }

    const document = try graphql.parse(a, "query($w: item_bool_exp) { item(where: $w) { id } }");
    for ([_]usize{ graphql.parser.max_depth - 1, graphql.parser.max_depth }) |levels| {
        var where: std.json.Value = .{ .object = .empty };
        for (0..levels) |_| {
            var outer: std.json.ObjectMap = .empty;
            try outer.put(a, "_not", where);
            where = .{ .object = outer };
        }
        var deep: std.json.ObjectMap = .empty;
        try deep.put(a, "w", where);
        const prepared = prepare(a, &document, null, .{ .object = deep }, &known, null);
        if (levels < graphql.parser.max_depth) _ = try prepared else try std.testing.expectError(error.InvalidVariableValue, prepared);
    }
}
