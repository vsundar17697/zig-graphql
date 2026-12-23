//! Patches a client's GraphQL documents for a converted project: tenant root
//! and type names become the project's one set, and a source namespace is
//! lifted out. Only names change, so comments and layout survive. A root or
//! type the converted project does not have is a problem, never left for
//! runtime to find.

const std = @import("std");
const graphql_parser = @import("graphql_parser");
const graphql_schema = @import("graphql_schema");

const Allocator = std.mem.Allocator;
const Token = graphql_parser.Token;
const TypeSystem = graphql_schema.TypeSystem;

/// How one tenant's source spelled the names.
pub const Renaming = struct {
    namespace: []const u8 = "",
    root_prefix: []const u8 = "",
    root_suffix: []const u8 = "",
    type_prefix: []const u8 = "",
    type_suffix: []const u8 = "",
    /// Old collection name to new.
    bases: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
};

pub const Change = struct { from: []const u8, to: []const u8 };

pub const Result = struct {
    text: []const u8,
    /// Each distinct rename, for the code that reads responses.
    changes: []const Change,
    problems: []const []const u8,
};

pub const Error = Allocator.Error || error{InvalidDocument};

/// The generated root fields of a collection, as prefix and suffix around it.
const variants = [_][2][]const u8{
    .{ "", "" },              .{ "", "_by_pk" },       .{ "", "_aggregate" },
    .{ "insert_", "" },       .{ "insert_", "_one" },  .{ "update_", "" },
    .{ "update_", "_by_pk" }, .{ "update_", "_many" }, .{ "delete_", "" },
    .{ "delete_", "_by_pk" },
};

fn inner(name: []const u8, prefix: []const u8, suffix: []const u8) ?[]const u8 {
    if (name.len < prefix.len + suffix.len or !std.mem.startsWith(u8, name, prefix) or !std.mem.endsWith(u8, name, suffix)) return null;
    return name[prefix.len .. name.len - suffix.len];
}

const Root = enum { query, mutation, subscription, nested };
const Edit = struct { start: usize, end: usize, text: []const u8 };

const Walker = struct {
    arena: Allocator,
    source: []const u8,
    lexer: graphql_parser.Lexer,
    token: Token = undefined,
    renaming: *const Renaming,
    types: *const TypeSystem,
    edits: std.ArrayListUnmanaged(Edit) = .empty,
    changes: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    problems: std.ArrayListUnmanaged([]const u8) = .empty,
    depth: usize = 0,

    fn advance(self: *Walker) Error!Token {
        const current = self.token;
        self.token = self.lexer.next() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidDocument;
        return current;
    }

    fn expect(self: *Walker, kind: @TypeOf(self.token.type)) Error!Token {
        if (self.token.type != kind) return error.InvalidDocument;
        return self.advance();
    }

    /// Only for tokens that borrow from the source: names and punctuators.
    fn offset(self: *const Walker, token: Token) usize {
        return @intFromPtr(token.text.ptr) - @intFromPtr(self.source.ptr);
    }

    fn problem(self: *Walker, comptime format: []const u8, args: anytype) Error!void {
        try self.problems.append(self.arena, try std.fmt.allocPrint(self.arena, format, args));
    }

    fn replace(self: *Walker, token: Token, name: []const u8) Error!void {
        if (std.mem.eql(u8, token.text, name)) return;
        const start = self.offset(token);
        try self.edits.append(self.arena, .{ .start = start, .end = start + token.text.len, .text = name });
        try self.changes.put(self.arena, token.text, name);
    }

    fn rootName(self: *Walker, name: []const u8) Error!?[]const u8 {
        const bare = inner(name, self.renaming.root_prefix, self.renaming.root_suffix) orelse return null;
        for (variants) |variant| {
            const base = inner(bare, variant[0], variant[1]) orelse continue;
            const renamed = self.renaming.bases.get(base) orelse continue;
            return try std.mem.concat(self.arena, u8, &.{ variant[0], renamed, variant[1] });
        }
        return null;
    }

    fn typeName(self: *Walker, name: []const u8) Error![]const u8 {
        const bare = inner(name, self.renaming.type_prefix, self.renaming.type_suffix) orelse return name;
        var best: []const u8 = "";
        for (self.renaming.bases.keys()) |base| {
            const matches = std.mem.startsWith(u8, bare, base) and (bare.len == base.len or bare[base.len] == '_');
            if (matches and base.len > best.len) best = base;
        }
        if (best.len == 0) return name;
        return std.mem.concat(self.arena, u8, &.{ self.renaming.bases.get(best).?, bare[best.len..] });
    }

    /// A type name in a variable definition or a fragment condition.
    fn namedType(self: *Walker) Error![]const u8 {
        const token = try self.expect(.name);
        const name = try self.typeName(token.text);
        if (!self.types.types.contains(name) and !std.mem.eql(u8, name, self.types.query_type_name))
            try self.problem("no type {s}", .{token.text});
        try self.replace(token, name);
        return name;
    }

    fn field(self: *Walker, root: Root, token: Token) Error!void {
        if (root == .nested or std.mem.startsWith(u8, token.text, "__")) return;
        const name = try self.rootName(token.text) orelse token.text;
        const type_name = switch (root) {
            .query => self.types.query_type_name,
            .mutation => self.types.mutation_type_name orelse "",
            .subscription => self.types.subscription_type_name orelse "",
            .nested => unreachable,
        };
        const known = if (self.types.types.get(type_name)) |definition| for (definition.object.fields) |candidate| {
            if (std.mem.eql(u8, candidate.name, name)) break true;
        } else false else false;
        if (!known) {
            // A Relay client has to be changed by hand: no root here answers it.
            if (root == .query and (std.mem.eql(u8, token.text, "node") or std.mem.endsWith(u8, token.text, "_connection")))
                try self.problem("no root field {s}: Relay is not served, so refetch by global ID and page by cursor", .{token.text})
            else
                try self.problem("no root field {s}", .{token.text});
        }
        try self.replace(token, name);
    }

    /// Skips a bracketed group that starts at the current token.
    fn group(self: *Walker) Error!void {
        var open: usize = 0;
        while (true) {
            switch ((try self.advance()).type) {
                .paren_l, .brace_l, .bracket_l => open += 1,
                .paren_r, .brace_r, .bracket_r => open -= 1,
                .eof => return error.InvalidDocument,
                else => {},
            }
            if (open == 0) return;
        }
    }

    fn directives(self: *Walker) Error!void {
        while (self.token.type == .at) {
            _ = try self.advance();
            _ = try self.expect(.name);
            if (self.token.type == .paren_l) try self.group();
        }
    }

    fn selectionSet(self: *Walker, root: Root) Error!void {
        _ = try self.expect(.brace_l);
        try self.selections(root);
        _ = try self.expect(.brace_r);
    }

    fn selections(self: *Walker, root: Root) Error!void {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 64) return error.InvalidDocument;
        while (self.token.type != .brace_r) {
            if (self.token.type == .spread) {
                _ = try self.advance();
                if (self.token.type == .name and !std.mem.eql(u8, self.token.text, "on")) {
                    _ = try self.advance();
                    try self.directives();
                    continue;
                }
                if (self.token.type == .name) {
                    _ = try self.advance();
                    _ = try self.namedType();
                }
                try self.directives();
                try self.selectionSet(root);
                continue;
            }
            const first = try self.expect(.name);
            var name = first;
            if (self.token.type == .colon) {
                _ = try self.advance();
                name = try self.expect(.name);
            }
            const namespace = self.renaming.namespace;
            if (root != .nested and namespace.len != 0 and std.mem.eql(u8, name.text, namespace)) {
                if (first.text.ptr != name.text.ptr or self.token.type != .brace_l)
                    try self.problem("the namespace {s} has an alias or directive; remove it", .{namespace});
                try self.directives();
                const open = try self.expect(.brace_l);
                try self.edits.append(self.arena, .{ .start = self.offset(first), .end = self.offset(open) + 1, .text = "" });
                try self.changes.put(self.arena, namespace, "");
                try self.selections(root);
                const close = try self.expect(.brace_r);
                try self.edits.append(self.arena, .{ .start = self.offset(close), .end = self.offset(close) + 1, .text = "" });
                continue;
            }
            try self.field(root, name);
            if (self.token.type == .paren_l) try self.group();
            try self.directives();
            if (self.token.type == .brace_l) try self.selectionSet(.nested);
        }
    }

    fn variables(self: *Walker) Error!void {
        _ = try self.expect(.paren_l);
        while (self.token.type != .paren_r) {
            _ = try self.expect(.dollar);
            _ = try self.expect(.name);
            _ = try self.expect(.colon);
            while (self.token.type == .bracket_l) _ = try self.advance();
            _ = try self.namedType();
            while (self.token.type == .bang or self.token.type == .bracket_r) _ = try self.advance();
            if (self.token.type == .equals) {
                _ = try self.advance();
                switch (self.token.type) {
                    .brace_l, .bracket_l => try self.group(),
                    else => _ = try self.advance(),
                }
            }
            try self.directives();
        }
        _ = try self.advance();
    }

    fn document(self: *Walker) Error!void {
        _ = try self.advance();
        while (self.token.type != .eof) {
            if (self.token.type == .brace_l) {
                try self.selectionSet(.query);
                continue;
            }
            const keyword = (try self.expect(.name)).text;
            if (std.mem.eql(u8, keyword, "fragment")) {
                _ = try self.expect(.name);
                _ = try self.expect(.name);
                const on = try self.namedType();
                try self.directives();
                try self.selectionSet(for ([_]Root{ .query, .mutation, .subscription }, [_]?[]const u8{
                    self.types.query_type_name, self.types.mutation_type_name, self.types.subscription_type_name,
                }) |root, name| {
                    if (std.mem.eql(u8, on, name orelse continue)) break root;
                } else .nested);
                continue;
            }
            const root: Root = if (std.mem.eql(u8, keyword, "query"))
                .query
            else if (std.mem.eql(u8, keyword, "mutation"))
                .mutation
            else if (std.mem.eql(u8, keyword, "subscription"))
                .subscription
            else blk: {
                try self.problem("{s} operations are not provided", .{keyword});
                break :blk .nested;
            };
            if (self.token.type == .name) _ = try self.advance();
            if (self.token.type == .paren_l) try self.variables();
            try self.directives();
            try self.selectionSet(root);
        }
    }
};

pub fn rewrite(arena: Allocator, source: []const u8, renaming: *const Renaming, types: *const TypeSystem) Error!Result {
    var walker: Walker = .{ .arena = arena, .source = source, .lexer = .init(arena, source), .renaming = renaming, .types = types };
    try walker.document();

    var out: std.ArrayListUnmanaged(u8) = .empty;
    var done: usize = 0;
    // Edits were found in source order, except a namespace's closing brace.
    std.mem.sort(Edit, walker.edits.items, {}, struct {
        fn less(_: void, a: Edit, b: Edit) bool {
            return a.start < b.start;
        }
    }.less);
    for (walker.edits.items) |edit| {
        try out.appendSlice(arena, source[done..edit.start]);
        try out.appendSlice(arena, edit.text);
        done = edit.end;
    }
    try out.appendSlice(arena, source[done..]);

    const changes = try arena.alloc(Change, walker.changes.count());
    for (walker.changes.keys(), walker.changes.values(), changes) |from, to, *change| change.* = .{ .from = from, .to = to };
    return .{ .text = out.items, .changes = changes, .problems = walker.problems.items };
}

test "only roots and types are renamed, wherever they are written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var types: TypeSystem = .{ .mutation_type_name = "mutation_root", .subscription_type_name = "subscription_root" };
    const unused: graphql_schema.TypeRef = undefined;
    try types.types.put(a, "query_root", .{ .object = .{ .name = "query_root", .fields = &.{.{ .name = "orders", .type = unused }} } });
    try types.types.put(a, "mutation_root", .{ .object = .{ .name = "mutation_root", .fields = &.{.{ .name = "insert_orders_one", .type = unused }} } });
    try types.types.put(a, "subscription_root", .{ .object = .{ .name = "subscription_root", .fields = &.{.{ .name = "orders", .type = unused }} } });
    for ([_][]const u8{ "orders", "orders_order_by", "orders_insert_input", "Int" }) |name| try types.types.put(a, name, .{ .scalar = name });
    var renaming: Renaming = .{ .namespace = "shop", .type_prefix = "s_" };
    try renaming.bases.put(a, "shop_orders", "orders");

    const patched = try rewrite(a,
        \\# shop_orders stays in a comment
        \\query($by: [s_shop_orders_order_by!] = [{id: asc}], $n: Int) {
        \\  shop { a: shop_orders(order_by: $by, limit: $n) { shop_orders ...F } }
        \\}
        \\fragment F on s_shop_orders { id }
        \\mutation($o: s_shop_orders_insert_input!) { shop { insert_shop_orders_one(object: $o) { id } } }
    , &renaming, &types);
    try std.testing.expectEqual(0, patched.problems.len);
    try std.testing.expectEqualStrings(
        \\# shop_orders stays in a comment
        \\query($by: [orders_order_by!] = [{id: asc}], $n: Int) {
        \\   a: orders(order_by: $by, limit: $n) { shop_orders ...F } 
        \\}
        \\fragment F on orders { id }
        \\mutation($o: orders_insert_input!) {  insert_orders_one(object: $o) { id }  }
    , patched.text);

    const live = try rewrite(a, "subscription { shop { shop_orders { id } } }", &renaming, &types);
    try std.testing.expectEqual(0, live.problems.len);
    try std.testing.expectEqualStrings("subscription {  orders { id }  }", live.text);

    const unknown = try rewrite(a, "{ invoices { id } }", &renaming, &types);
    try std.testing.expectEqualStrings("no root field invoices", unknown.problems[0]);
    const relay = try rewrite(a, "{ node(id: 1) { id } orders_connection { edges { cursor } } }", &renaming, &types);
    try std.testing.expectEqual(2, relay.problems.len);
    for (relay.problems) |found| try std.testing.expect(std.mem.indexOf(u8, found, "Relay is not served") != null);
    try std.testing.expectError(error.InvalidDocument, rewrite(a, "{ orders { id }", &renaming, &types));
    const deep = try a.alloc(u8, 400);
    for (deep, 0..) |*byte, i| byte.* = if (i % 2 == 0) '{' else 'a';
    try std.testing.expectError(error.InvalidDocument, rewrite(a, deep, &renaming, &types));
}
