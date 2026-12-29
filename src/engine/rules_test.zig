const std = @import("std");
const json = @import("json");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");
const rules = @import("rules.zig");

const catalog: schema.IntrospectionRows = .{
    .tables = &.{ .{ .schema_name = "public", .table_name = "note" }, .{ .schema_name = "public", .table_name = "person" } },
    .columns = &.{
        .{ .table_name = "note", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "note", .column_name = "author_id", .pg_type = "integer", .nullable = true },
        .{ .table_name = "note", .column_name = "body", .pg_type = "text", .nullable = false },
        .{ .table_name = "note", .column_name = "open", .pg_type = "boolean", .nullable = false },
        .{ .table_name = "note", .column_name = "key", .pg_type = "uuid", .nullable = false },
        .{ .table_name = "note", .column_name = "extra", .pg_type = "jsonb", .nullable = true },
        .{ .table_name = "note", .column_name = "tags", .pg_type = "text[]", .nullable = true },
        .{ .table_name = "note", .column_name = "spot", .pg_type = "geography", .nullable = true },
        .{ .table_name = "person", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "person", .column_name = "name", .pg_type = "text", .nullable = false },
    },
    .primary_keys = &.{ .{ .table_name = "note", .column_name = "id" }, .{ .table_name = "person", .column_name = "id" } },
    .foreign_keys = &.{.{ .constraint_name = "note_author_fk", .table_name = "note", .column_name = "author_id", .foreign_table_name = "person", .foreign_column_name = "id" }},
};

const Compiled = struct {
    rule: rules.Error!?ndc_ir.Expression,
    why: graphql_parser.Refusal,
    claims: std.StringHashMapUnmanaged(void),

    fn of(arena: std.mem.Allocator, model: *const schema.SchemaModel, text: []const u8) !Compiled {
        var out: Compiled = .{ .rule = undefined, .why = .{}, .claims = .empty };
        const compiler: rules.Compiler = .{ .arena = arena, .model = model, .reasons = .{ .arena = arena, .into = &out.why }, .claims = &out.claims };
        out.rule = compiler.conditions("note", &.{.{ "rule", try json.parse(arena, text) }}, &.{});
        return out;
    }
};

test "a rule that cannot be kept says what is wrong, and where" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try schema.buildTrackedSchemaModel(arena, catalog, .{});
    for ([_][3][]const u8{
        .{ "[]", "", "expected an object of conditions, but found a list" },
        .{ "{\"nope\":{\"_eq\":1}}", ".nope", "'nope' is no column or relationship of 'note'" },
        .{ "{\"_and\":{}}", "._and", "expected a list of conditions, but found an object" },
        .{ "{\"_or\":[{},{\"id\":{\"_like\":\"1%\"}}]}", "._or[1].id._like", "'_like' does not compare Int" },
        .{ "{\"_not\":{\"author\":{\"name\":{\"_eq\":1}}}}", "._not.author.name._eq", "expected String, but found a number" },
        .{ "{\"id\":5}", ".id", "expected an object of operators, such as {\"_eq\": …}, but found a number" },
        .{ "{\"id\":{\"_is_null\":\"true\"}}", ".id._is_null", "expected true or false, but found a string" },
        .{ "{\"id\":{\"_eq\":null}}", ".id._eq", "nothing compares with null, use '_is_null'" },
        .{ "{\"id\":{\"_in\":[1,null]}}", ".id._in[1]", "nothing compares with null, use '_is_null'" },
        .{ "{\"id\":{\"_in\":1}}", ".id._in", "expected a list, but found a number" },
        .{ "{\"id\":{\"_eq\":1.5}}", ".id._eq", "expected Int, but found a number" },
        .{ "{\"id\":{\"_eq\":\"seven\"}}", ".id._eq", "this text is no Int" },
        .{ "{\"open\":{\"_eq\":\"maybe\"}}", ".open._eq", "this text is no Boolean" },
        .{ "{\"key\":{\"_eq\":\"a0eebc99\"}}", ".key._eq", "this text is no uuid" },
        .{ "{\"id\":{\"_eq\":{\"session\":\"x-hasura-role\"}}}", ".id._eq", "'x-hasura-role' is no session variable: one starts with 'x-hasura-', and is not the role" },
        .{ "{\"extra\":{\"_contains\":{\"a\":[{\"session\":\"x-hasura-org\"}]}}}", ".extra._contains.a[0]", "a session variable stands for a whole value, not for a part of a JSON one" },
        .{ "{\"extra\":{\"_cast\":{\"Int\":{\"_eq\":1}}}}", ".extra._cast.Int", "jsonb is not read as 'Int'" },
        .{ "{\"tags\":{\"_in\":{\"session\":\"x-hasura-tags\"}}}", ".tags._in", "a session variable cannot hold a list of these, name one for each" },
        .{ "{\"extra\":{\"_cast\":1}}", ".extra._cast", "expected an object of the types to read it as, but found a number" },
        .{ "{\"spot\":{\"_st_d_within\":1}}", ".spot._st_d_within", "expected an object of 'distance' and 'from', but found a number" },
        .{ "{\"spot\":{\"_st_d_within\":{\"distance\":1}}}", ".spot._st_d_within", "'from' is missing" },
        .{ "{\"spot\":{\"_st_d_within\":{\"distance\":1,\"from\":{\"type\":\"Point\",\"coordinates\":[1,2]},\"unit\":\"m\"}}}", ".spot._st_d_within", "there is no 'unit' here" },
        .{ "{\"id\":{\"_ceq\":5}}", ".id._ceq", "expected the name of a column, or [\"$\", name] for one of the rule's own table" },
        .{ "{\"id\":{\"_ceq\":[\"author\",\"id\"]}}", ".id._ceq", "expected the name of a column, or [\"$\", name] for one of the rule's own table" },
        .{ "{\"id\":{\"_clt\":\"nope\"}}", ".id._clt", "'nope' is no column of 'note'" },
        .{ "{\"id\":{\"_ceq\":\"body\"}}", ".id._ceq", "'body' is String, and only Int is compared with Int" },
        .{ "{\"author\":{\"name\":{\"_ceq\":\"body\"}}}", ".author.name._ceq", "'body' is no column of 'person'" },
        .{ "{\"author\":{\"id\":{\"_ceq\":[\"$\",\"name\"]}}}", ".author.id._ceq", "'name' is no column of 'note'" },
        .{ "{\"id\":{\"_cin\":[\"id\"]}}", ".id._cin", "'_cin' does not compare Int" },
        .{ "{\"_exists\":{\"_table\":\"note\"}}", "._exists", "expected an object of '_table' and '_where'" },
        .{ "{\"_exists\":{\"_table\":\"ghost\",\"_where\":{}}}", "._exists._table", "'ghost' is no tracked table" },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case[0]});
        const compiled = try Compiled.of(arena, &model, case[0]);
        try std.testing.expectError(error.InvalidGrant, compiled.rule);
        try std.testing.expectEqualStrings(case[2], compiled.why.message);
        try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "$.rule", case[1] }), compiled.why.path);
    }
    var deep: []const u8 = "{}";
    for (0..31) |_| deep = try std.fmt.allocPrint(arena, "{{\"_not\":{s}}}", .{deep});
    _ = try (try Compiled.of(arena, &model, deep)).rule;
    deep = try std.fmt.allocPrint(arena, "{{\"_not\":{s}}}", .{deep});
    const refused = try Compiled.of(arena, &model, deep);
    try std.testing.expectError(error.InvalidGrant, refused.rule);
    try std.testing.expectEqualStrings("the rule is more than 32 levels deep", refused.why.message);
}

test "a session variable is an object of that one key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name = "x-hasura-user-id";
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "{\"session\": \"x-hasura-user-id\"}", name },
        .{ "{\"session\": \"abc\"}", null },
        .{ "{\"session\": 1}", null },
        .{ "{\"session\": \"x-hasura-user-id\", \"other\": 1}", null },
        .{ "\"x-hasura-user-id\"", null },
    }) |case| {
        const found = rules.named(try json.parse(arena, case[0]));
        if (case[1]) |expected| try std.testing.expectEqualStrings(expected, found.?) else try std.testing.expectEqual(null, found);
    }
}

test "what a session variable has to be follows from what it stands for" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try schema.buildTrackedSchemaModel(arena, catalog, .{});
    for ([_]struct { []const u8, []const u8, []const u8, bool }{
        .{ "id", "{\"_eq\":V}", "Int", false },
        .{ "body", "{\"_similar\":V}", "String", false },
        .{ "id", "{\"_in\":V}", "Int", true },
        .{ "id", "{\"_nin\":[1,V]}", "Int", false },
        .{ "extra", "{\"_contains\":V}", "jsonb", false },
        .{ "extra", "{\"_in\":[V]}", "jsonb", false },
        .{ "extra", "{\"_has_key\":V}", "String", false },
        .{ "extra", "{\"_has_keys_any\":V}", "String", true },
        .{ "spot", "{\"_st_intersects\":V}", "geography", false },
        .{ "tags", "{\"_eq\":V}", "String", true },
        .{ "tags", "{\"_in\":[V]}", "String", true },
        .{ "tags", "{\"_in\":[[\"a\",V]]}", "String", false },
        .{ "spot", "{\"_st_d_within\":{\"distance\":V,\"from\":{\"type\":\"Point\",\"coordinates\":[1,2]}}}", "Float", false },
        .{ "spot", "{\"_st_d_within\":{\"distance\":1,\"from\":V}}", "geography", false },
    }) |case| {
        errdefer std.debug.print("case {s} {s}\n", .{ case[0], case[1] });
        const operators = try std.mem.replaceOwned(u8, arena, case[1], "V", "{\"session\":\"x-hasura-it\"}");
        const compiled = try Compiled.of(arena, &model, try std.fmt.allocPrint(arena, "{{\"{s}\":{s}}}", .{ case[0], operators }));
        var found = (try compiled.rule).?.binary_op.value.session;
        while (found != .variable) found = switch (found) {
            .list => |items| items[items.len - 1],
            .object => |parts| for (parts) |part| {
                if (part.value != .fixed) break part.value;
            } else unreachable,
            .variable, .fixed => unreachable,
        };
        try std.testing.expectEqualDeep(ndc_ir.SessionVariable{ .name = "x-hasura-it", .scalar = case[2], .list = case[3] }, found.variable);
        try std.testing.expect(compiled.claims.count() == 1 and compiled.claims.contains("x-hasura-it"));
    }
    // No variable, and nothing to put in.
    const plain = try Compiled.of(arena, &model, "{\"id\":{\"_in\":[1,\"2\",\" 0x3 \"]},\"open\":{\"_eq\":\"T\"},\"key\":{\"_neq\":\"{A0EEBC999C0B4EF8BB6D6BB9BD380A11}\"}}");
    for ((try plain.rule).?.and_) |term| try std.testing.expect(term.binary_op.value == .scalar);
    try std.testing.expectEqual(0, plain.claims.count());
    try std.testing.expectEqual(null, try (try Compiled.of(arena, &model, "{}")).rule);
}

test "a column compared with another is found from however deep the rule has gone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try schema.buildTrackedSchemaModel(arena, catalog, .{});
    for ([_]struct { []const u8, []const u8, usize }{
        .{ "\"author_id\"", "author_id", 0 },
        .{ "[\"author_id\"]", "author_id", 0 },
        // Of its own table, whether or not it is in another.
        .{ "[\"$\",\"author_id\"]", "author_id", 2 },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case[0]});
        const own = try std.fmt.allocPrint(arena, "{{\"_not\":{{\"_or\":[{{\"id\":{{\"_cneq\":{s}}}}}]}}}}", .{case[0]});
        const direct = (try (try Compiled.of(arena, &model, own)).rule).?.not_.or_[0].binary_op;
        try std.testing.expectEqual(ndc_ir.BinaryOperator.neq, direct.operator);
        try std.testing.expectEqualDeep(ndc_ir.OtherColumn{ .name = case[1] }, direct.value.column);

        const text = try std.fmt.allocPrint(arena, "{{\"author\":{{\"_and\":[{{\"_exists\":{{\"_table\":\"note\",\"_where\":{{\"id\":{{\"_cgte\":{s}}}}}}}}}]}}}}", .{case[0]});
        const deep = (try (try Compiled.of(arena, &model, text)).rule).?.exists.predicate.?.and_[0].exists.predicate.?.binary_op;
        try std.testing.expectEqual(ndc_ir.BinaryOperator.gte, deep.operator);
        try std.testing.expectEqualDeep(ndc_ir.OtherColumn{ .name = case[1], .out = case[2] }, deep.value.column);
    }
}
