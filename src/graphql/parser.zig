const std = @import("std");
const json = @import("json");
const lexer_mod = @import("lexer.zig");
const ast = @import("ast.zig");
const refusal = @import("refusal");

const Lexer = lexer_mod.Lexer;
const Token = lexer_mod.Token;
const TokenType = lexer_mod.TokenType;

pub const Error = lexer_mod.Error || error{ UnexpectedToken, DocumentTooDeep };

/// Bounds recursion over selection sets, values and type references, so a
/// small hostile document cannot exhaust the stack.
pub const max_depth = 64;

/// A recursive-descent parser. What it answers is the document as written:
/// `request.zig` spreads the fragments and decides the directives.
const Parser = struct {
    lexer: Lexer,
    /// The one token read ahead, which starts at `lexer.start`.
    current: Token = undefined,
    allocator: std.mem.Allocator,
    depth: usize = 0,

    fn enter(self: *Parser) Error!void {
        if (self.depth == max_depth) return Error.DocumentTooDeep;
        self.depth += 1;
    }

    fn advance(self: *Parser) Error!void {
        self.current = try self.lexer.next();
    }

    fn expect(self: *Parser, token_type: TokenType) Error!Token {
        if (self.current.type != token_type) return Error.UnexpectedToken;
        const tok = self.current;
        try self.advance();
        return tok;
    }

    fn parseDocument(self: *Parser) Error!ast.Document {
        try self.advance();
        var operations: std.ArrayListUnmanaged(ast.Operation) = .empty;
        var fragments: std.ArrayListUnmanaged(ast.FragmentDefinition) = .empty;

        while (self.current.type != .eof) {
            if (self.current.type == .brace_l) {
                try operations.append(self.allocator, .{
                    .operation_type = .query,
                    .selection_set = try self.parseSelectionSet(),
                });
                continue;
            }

            const Keyword = enum { query, mutation, subscription, fragment };
            const keyword = if (self.current.type == .name) std.meta.stringToEnum(Keyword, self.current.text) else null;
            const operation_type: ast.OperationType = switch (keyword orelse return Error.UnexpectedToken) {
                .query => .query,
                .mutation => .mutation,
                .subscription => .subscription,
                .fragment => {
                    try self.advance();
                    try fragments.append(self.allocator, try self.parseFragmentDefinitionRest());
                    continue;
                },
            };
            try self.advance();
            const name = if (self.current.type == .name) (try self.expect(.name)).text else null;
            try operations.append(self.allocator, .{
                .operation_type = operation_type,
                .name = name,
                .variable_definitions = if (self.current.type == .paren_l) try self.parseVariableDefinitions() else &.{},
                .directives = try self.parseDirectivesOpt(),
                .selection_set = try self.parseSelectionSet(),
            });
        }
        // The grammar asks for at least one.
        if (operations.items.len + fragments.items.len == 0) return Error.UnexpectedToken;

        return .{
            .operations = try operations.toOwnedSlice(self.allocator),
            .fragments = try fragments.toOwnedSlice(self.allocator),
        };
    }

    fn parseFragmentDefinitionRest(self: *Parser) Error!ast.FragmentDefinition {
        const name = (try self.expect(.name)).text;
        if (self.current.type != .name or !std.mem.eql(u8, self.current.text, "on")) return Error.UnexpectedToken;
        try self.advance();
        const type_condition = (try self.expect(.name)).text;
        return .{ .name = name, .type_condition = type_condition, .selection_set = try self.parseSelectionSet() };
    }

    fn parseVariableDefinitions(self: *Parser) Error![]const ast.VariableDefinition {
        _ = try self.expect(.paren_l);
        var defs: std.ArrayListUnmanaged(ast.VariableDefinition) = .empty;
        while (self.current.type != .paren_r) {
            _ = try self.expect(.dollar);
            const name = (try self.expect(.name)).text;
            _ = try self.expect(.colon);
            const type_name = try self.parseTypeText();

            var default_value: ?ast.Value = null;
            if (self.current.type == .equals) {
                try self.advance();
                default_value = try self.parseValue();
            }

            try defs.append(self.allocator, .{ .name = name, .type_name = type_name, .default_value = default_value });
        }
        _ = try self.expect(.paren_r);
        return defs.toOwnedSlice(self.allocator);
    }

    /// Reconstructs a canonical textual type reference (`Int`, `[String!]!`,
    /// ...) for variable coercion and validation after parsing.
    fn parseTypeText(self: *Parser) Error![]const u8 {
        try self.enter();
        defer self.depth -= 1;
        if (self.current.type == .bracket_l) {
            try self.advance();
            const inner = try self.parseTypeText();
            _ = try self.expect(.bracket_r);
            const suffix: []const u8 = if (self.current.type == .bang) blk: {
                try self.advance();
                break :blk "!";
            } else "";
            return std.fmt.allocPrint(self.allocator, "[{s}]{s}", .{ inner, suffix });
        }
        const name_tok = try self.expect(.name);
        const suffix: []const u8 = if (self.current.type == .bang) blk: {
            try self.advance();
            break :blk "!";
        } else "";
        return std.fmt.allocPrint(self.allocator, "{s}{s}", .{ name_tok.text, suffix });
    }

    fn parseDirectivesOpt(self: *Parser) Error![]const ast.Directive {
        if (self.current.type != .at) return &.{};
        var directives: std.ArrayListUnmanaged(ast.Directive) = .empty;
        while (self.current.type == .at) {
            try self.advance();
            const name = (try self.expect(.name)).text;
            const arguments = if (self.current.type == .paren_l) try self.parseArguments() else &.{};
            try directives.append(self.allocator, .{ .name = name, .arguments = arguments });
        }
        return directives.toOwnedSlice(self.allocator);
    }

    fn parseSelectionSet(self: *Parser) Error![]const ast.Selection {
        try self.enter();
        defer self.depth -= 1;
        _ = try self.expect(.brace_l);
        var selections: std.ArrayListUnmanaged(ast.Selection) = .empty;
        while (self.current.type != .brace_r) {
            try selections.append(self.allocator, try self.parseSelection());
        }
        // The grammar asks for at least one.
        if (selections.items.len == 0) return Error.UnexpectedToken;
        _ = try self.expect(.brace_r);
        return selections.toOwnedSlice(self.allocator);
    }

    fn parseSelection(self: *Parser) Error!ast.Selection {
        if (self.current.type == .spread) {
            try self.advance();
            const has_type = self.current.type == .name and std.mem.eql(u8, self.current.text, "on");
            if (has_type or self.current.type == .at or self.current.type == .brace_l) {
                const type_condition = if (has_type) blk: {
                    try self.advance();
                    break :blk (try self.expect(.name)).text;
                } else null;
                const directives = try self.parseDirectivesOpt();
                return .{ .inline_fragment = .{
                    .type_condition = type_condition,
                    .directives = directives,
                    .selection_set = try self.parseSelectionSet(),
                } };
            }
            const name = (try self.expect(.name)).text;
            const directives = try self.parseDirectivesOpt();
            return .{ .fragment_spread = .{ .name = name, .directives = directives } };
        }
        return .{ .field = try self.parseRawField() };
    }

    fn parseRawField(self: *Parser) Error!ast.RawField {
        const first = try self.expect(.name);
        var alias: ?[]const u8 = null;
        var name = first.text;
        if (self.current.type == .colon) {
            try self.advance();
            alias = first.text;
            name = (try self.expect(.name)).text;
        }

        const arguments = if (self.current.type == .paren_l) try self.parseArguments() else &.{};
        const directives = try self.parseDirectivesOpt();
        const selection_set = if (self.current.type == .brace_l) try self.parseSelectionSet() else &.{};

        return .{ .alias = alias, .name = name, .arguments = arguments, .directives = directives, .selection_set = selection_set };
    }

    fn parseArguments(self: *Parser) Error![]const ast.Argument {
        _ = try self.expect(.paren_l);
        var args: std.ArrayListUnmanaged(ast.Argument) = .empty;
        while (self.current.type != .paren_r) {
            const name_tok = try self.expect(.name);
            _ = try self.expect(.colon);
            const value = try self.parseValue();
            try args.append(self.allocator, .{ .name = name_tok.text, .value = value });
        }
        _ = try self.expect(.paren_r);
        return args.toOwnedSlice(self.allocator);
    }

    fn parseValue(self: *Parser) Error!ast.Value {
        try self.enter();
        defer self.depth -= 1;
        switch (self.current.type) {
            .dollar => {
                try self.advance();
                const name = (try self.expect(.name)).text;
                return .{ .variable = name };
            },
            .int => {
                const text = self.current.text;
                try self.advance();
                return if (std.fmt.parseInt(i64, text, 10)) |number| .{ .int = number } else |_| .{ .decimal = text };
            },
            .float => {
                const text = self.current.text;
                try self.advance();
                return if (json.double(text)) |number| .{ .float = number } else .{ .decimal = text };
            },
            .string => {
                const text = self.current.text;
                try self.advance();
                return .{ .string = text };
            },
            .name => {
                const text = self.current.text;
                try self.advance();
                if (std.mem.eql(u8, text, "true")) return .{ .boolean = true };
                if (std.mem.eql(u8, text, "false")) return .{ .boolean = false };
                if (std.mem.eql(u8, text, "null")) return .null_;
                return .{ .enum_ = text };
            },
            .bracket_l => return self.parseList(),
            .brace_l => return self.parseObject(),
            else => return Error.UnexpectedToken,
        }
    }

    fn parseList(self: *Parser) Error!ast.Value {
        _ = try self.expect(.bracket_l);
        var items: std.ArrayListUnmanaged(ast.Value) = .empty;
        while (self.current.type != .bracket_r) {
            try items.append(self.allocator, try self.parseValue());
        }
        _ = try self.expect(.bracket_r);
        return .{ .list = try items.toOwnedSlice(self.allocator) };
    }

    fn parseObject(self: *Parser) Error!ast.Value {
        _ = try self.expect(.brace_l);
        var fields: std.ArrayListUnmanaged(ast.ObjectField) = .empty;
        while (self.current.type != .brace_r) {
            const name_tok = try self.expect(.name);
            _ = try self.expect(.colon);
            const value = try self.parseValue();
            try fields.append(self.allocator, .{ .name = name_tok.text, .value = value });
        }
        _ = try self.expect(.brace_r);
        return .{ .object = try fields.toOwnedSlice(self.allocator) };
    }
};

pub fn parse(allocator: std.mem.Allocator, src: []const u8) Error!ast.Document {
    return read(.{ .arena = allocator }, src);
}

/// `parse`, with what stands in the way and where.
pub fn read(reasons: refusal.Reasons, src: []const u8) Error!ast.Document {
    const request: refusal.Place = .{};
    return readAt(reasons.arena, src, &request.field("query"), reasons);
}

/// `parse`, with what stands in the way of a document that is written at `at`.
pub fn readAt(arena: std.mem.Allocator, src: []const u8, at: *const refusal.Place, reasons: refusal.Reasons) Error!ast.Document {
    var parser: Parser = .{ .lexer = .init(arena, src), .allocator = arena };
    return parser.parseDocument() catch |err| {
        const what: []const u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnexpectedCharacter => "unexpected character",
            error.UnterminatedString => "a string without an end",
            error.InvalidEscape => "a string with an unknown escape",
            error.InvalidNumber => "malformed number",
            error.DocumentTooDeep => std.fmt.comptimePrint("more than {d} levels", .{max_depth}),
            error.UnexpectedToken => switch (parser.current.type) {
                .eof => "unexpected end",
                .string => "unexpected string",
                else => try std.fmt.allocPrint(arena, "unexpected '{s}'", .{parser.current.text}),
            },
        };
        return reasons.refuse(err, at, "not a valid graphql query: {s} {f}", .{ what, parser.lexer.position(parser.lexer.start) });
    };
}

test "nesting limit: the deepest allowed value parses, one more is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The selection set is one level; each bracket adds one.
    for ([_]usize{ max_depth - 1, max_depth }, [_]bool{ true, false }) |brackets, allowed| {
        var source: std.ArrayListUnmanaged(u8) = .empty;
        try source.appendSlice(a, "{a(v:");
        try source.appendNTimes(a, '[', brackets);
        try source.appendNTimes(a, ']', brackets);
        try source.appendSlice(a, ")}");
        if (allowed) _ = try parse(a, source.items) else try std.testing.expectError(Error.DocumentTooDeep, parse(a, source.items));
    }
    var hostile: std.ArrayListUnmanaged(u8) = .empty;
    try hostile.appendNTimes(a, '{', 30_000);
    try std.testing.expect(std.meta.isError(parse(a, hostile.items)));
}

test "a document that cannot be read says what is wrong and where" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, Error, []const u8 };
    for ([_]Case{
        .{ "{ album { id } } }", error.UnexpectedToken, "unexpected '}' at line 1, column 18" },
        .{ "{\n  album(\n", error.UnexpectedToken, "unexpected end at line 3, column 1" },
        .{ "", error.UnexpectedToken, "unexpected end at line 1, column 1" },
        .{ "{ album(a: ) { id } }", error.UnexpectedToken, "unexpected ')' at line 1, column 12" },
        .{ "{ album(a: \"x) }", error.UnterminatedString, "a string without an end at line 1, column 12" },
        .{ "{ album(a: 01) }", error.InvalidNumber, "malformed number at line 1, column 12" },
        .{ "{ album ? }", error.UnexpectedCharacter, "unexpected character at line 1, column 9" },
        .{ "querry { album }", error.UnexpectedToken, "unexpected 'querry' at line 1, column 1" },
        .{ "query($a: Int @x) { album }", error.UnexpectedToken, "unexpected '@' at line 1, column 15" },
    }) |case| {
        var why: refusal.Refusal = .{};
        try std.testing.expectError(case[1], read(.{ .arena = a, .into = &why }, case[0]));
        try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "not a valid graphql query: ", case[2] }), why.message);
        try std.testing.expectEqualStrings("$.query", why.path);
    }
}

test "a number of any length keeps its digits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "{ a(v: [-9223372036854775808, 9223372036854775808, 0.1, 0.10000000000000000001, 1e400]) }");
    const values = doc.operations[0].selection_set[0].field.arguments[0].value.list;
    try std.testing.expectEqual(std.math.minInt(i64), values[0].int);
    try std.testing.expectEqualStrings("9223372036854775808", values[1].decimal);
    try std.testing.expectEqual(0.1, values[2].float);
    try std.testing.expectEqualStrings("0.10000000000000000001", values[3].decimal);
    try std.testing.expectEqualStrings("1e400", values[4].decimal);
    for (values, [_]bool{ true, true, false, false, false }) |value, whole| try std.testing.expectEqual(whole, value.isWhole());
}

test "parses a scalar-only selection set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "{ album { AlbumId Title } }");

    try std.testing.expectEqual(@as(usize, 1), doc.operations.len);
    const op = doc.operations[0];
    try std.testing.expectEqual(ast.OperationType.query, op.operation_type);
    try std.testing.expectEqual(@as(usize, 1), op.selection_set.len);

    const root = op.selection_set[0].field;
    try std.testing.expectEqualStrings("album", root.name);
    try std.testing.expectEqual(@as(usize, 2), root.selection_set.len);
    try std.testing.expectEqualStrings("AlbumId", root.selection_set[0].field.name);
}

test "parses arguments with a nested relationship field and an alias" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\{ album(limit: 10) { title band: artist { name } } }
    );

    const root = doc.operations[0].selection_set[0].field;
    try std.testing.expectEqual(@as(usize, 1), root.arguments.len);
    try std.testing.expectEqualStrings("limit", root.arguments[0].name);
    try std.testing.expectEqual(@as(i64, 10), root.arguments[0].value.int);

    const artist_field = root.selection_set[1].field;
    try std.testing.expectEqualStrings("band", artist_field.alias.?);
    try std.testing.expectEqualStrings("artist", artist_field.name);
    try std.testing.expectEqualStrings("band", artist_field.responseKey());
}

test "parses a where argument with nested logical operators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\{ album(where: {_and: [{AlbumId: {_gt: 1}}, {_not: {Title: {_is_null: true}}}]}) { title } }
    );

    const root = doc.operations[0].selection_set[0].field;
    const where = root.arguments[0].value;
    try std.testing.expectEqualStrings("where", root.arguments[0].name);

    const and_list = where.object[0];
    try std.testing.expectEqualStrings("_and", and_list.name);
    try std.testing.expectEqual(@as(usize, 2), and_list.value.list.len);

    const first_clause = and_list.value.list[0].object[0];
    try std.testing.expectEqualStrings("AlbumId", first_clause.name);
    try std.testing.expectEqualStrings("_gt", first_clause.value.object[0].name);
    try std.testing.expectEqual(@as(i64, 1), first_clause.value.object[0].value.int);
}

test "parses an order_by list of single-key objects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\{ album(order_by: [{title: asc}]) { title } }
    );

    const root = doc.operations[0].selection_set[0].field;
    const order_by = root.arguments[0].value.list;
    try std.testing.expectEqual(@as(usize, 1), order_by.len);
    try std.testing.expectEqualStrings("title", order_by[0].object[0].name);
    try std.testing.expectEqualStrings("asc", order_by[0].object[0].value.enum_);
}

test "rejects a malformed document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(Error.UnexpectedToken, parse(arena.allocator(), "{ album("));
}

test "parses a mutation document with a single root field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\mutation { insert_album(objects: {title: "Highway to Hell", artist_id: 1}) { affected_rows returning { album_id title } } }
    );

    try std.testing.expectEqual(@as(usize, 1), doc.operations.len);
    const op = doc.operations[0];
    try std.testing.expectEqual(ast.OperationType.mutation, op.operation_type);
    try std.testing.expectEqual(@as(usize, 1), op.selection_set.len);
    const root = op.selection_set[0].field;
    try std.testing.expectEqualStrings("insert_album", root.name);
    try std.testing.expectEqual(@as(usize, 1), root.arguments.len);
    try std.testing.expectEqualStrings("objects", root.arguments[0].name);
    try std.testing.expectEqual(@as(usize, 2), root.selection_set.len);
}

test "parses a mutation document with multiple root fields, one per operation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\mutation {
        \\  first: insert_album(objects: {title: "A", artist_id: 1}) { returning { album_id } }
        \\  second: delete_album_by_pk(pk_columns: {album_id: 1}) { album_id }
        \\}
    );

    const op = doc.operations[0];
    try std.testing.expectEqual(ast.OperationType.mutation, op.operation_type);
    try std.testing.expectEqual(@as(usize, 2), op.selection_set.len);
    try std.testing.expectEqualStrings("insert_album", op.selection_set[0].field.name);
    try std.testing.expectEqualStrings("first", op.selection_set[0].field.alias.?);
    try std.testing.expectEqualStrings("delete_album_by_pk", op.selection_set[1].field.name);
}

test "a query document still parses with exactly one root field and operation defaults to query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "{ album { AlbumId } }");

    try std.testing.expectEqual(ast.OperationType.query, doc.operations[0].operation_type);
    try std.testing.expectEqual(@as(usize, 1), doc.operations[0].selection_set.len);
}

test "a query document now allows multiple root fields, like mutations already did" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "{ album { AlbumId } artist { Name } }");

    try std.testing.expectEqual(@as(usize, 2), doc.operations[0].selection_set.len);
    try std.testing.expectEqualStrings("album", doc.operations[0].selection_set[0].field.name);
    try std.testing.expectEqualStrings("artist", doc.operations[0].selection_set[1].field.name);
}

test "parses a named operation with variable definitions and a variable reference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\query GetAlbums($artistId: Int!, $limit: Int = 10) { album(where: {artist_id: {_eq: $artistId}}, limit: $limit) { title } }
    );

    const op = doc.operations[0];
    try std.testing.expectEqualStrings("GetAlbums", op.name.?);
    try std.testing.expectEqual(@as(usize, 2), op.variable_definitions.len);
    try std.testing.expectEqualStrings("artistId", op.variable_definitions[0].name);
    try std.testing.expectEqualStrings("Int!", op.variable_definitions[0].type_name);
    try std.testing.expectEqualStrings("limit", op.variable_definitions[1].name);
    try std.testing.expectEqualStrings("Int", op.variable_definitions[1].type_name);
    try std.testing.expectEqual(@as(i64, 10), op.variable_definitions[1].default_value.?.int);

    const root = op.selection_set[0].field;
    const where = root.arguments[0].value.object[0].value.object[0];
    try std.testing.expectEqualStrings("artistId", where.value.variable);
    try std.testing.expectEqualStrings("limit", root.arguments[1].value.variable);
}

test "parses a nested list variable type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "query($ids: [Int!]!) { album { title } }");
    try std.testing.expectEqualStrings("[Int!]!", doc.operations[0].variable_definitions[0].type_name);
}

test "parses directives on a field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "query($skipTitle: Boolean!) { album { title @skip(if: $skipTitle) AlbumId } }");

    const root = doc.operations[0].selection_set[0].field;
    const title_field = root.selection_set[0].field;
    try std.testing.expectEqual(@as(usize, 1), title_field.directives.len);
    try std.testing.expectEqualStrings("skip", title_field.directives[0].name);
    try std.testing.expectEqualStrings("if", title_field.directives[0].arguments[0].name);
}

test "parses a fragment spread and a fragment definition, in either order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\{ album { ...AlbumFields } }
        \\fragment AlbumFields on Album { title AlbumId }
    );

    try std.testing.expectEqual(@as(usize, 1), doc.operations.len);
    try std.testing.expectEqual(@as(usize, 1), doc.fragments.len);

    const root = doc.operations[0].selection_set[0].field;
    try std.testing.expectEqual(@as(usize, 1), root.selection_set.len);
    try std.testing.expectEqualStrings("AlbumFields", root.selection_set[0].fragment_spread.name);

    const fragment = doc.fragments[0];
    try std.testing.expectEqualStrings("AlbumFields", fragment.name);
    try std.testing.expectEqualStrings("Album", fragment.type_condition);
    try std.testing.expectEqual(@as(usize, 2), fragment.selection_set.len);
}

test "parses inline fragments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "{ album { ... on album { title } ... @include(if:true) { album_id } } }");
    const fields = doc.operations[0].selection_set[0].field.selection_set;
    try std.testing.expectEqualStrings("album", fields[0].inline_fragment.type_condition.?);
    try std.testing.expect(fields[1].inline_fragment.type_condition == null);
}

// Coverage-guided fuzz target: the parser is handed raw client bytes,
// so arbitrary input must produce a Document or an Error -- never a crash,
// hang, or leak. Runs once as a plain test; runs coverage-guided under
// `zig build test --fuzz`.
test "fuzz: parse never crashes on arbitrary input" {
    try std.testing.fuzz({}, fuzzParse, .{ .corpus = &.{
        "{ album(limit: 5) { title artist { name } } }",
        "query Q($n: Int) { album(where: {album_id: {_in: [1, 2]}}) @skip(if: false) { ...f } } fragment f on album { title }",
        "mutation { insert_album(objects: {title: \"x\", artist_id: 1}) { affected_rows returning { title } } }",
        "{ album_aggregate { count max(column: \"album_id\") } }",
    } });
}

fn fuzzParse(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = parse(arena.allocator(), buf[0..len]) catch return;
}
