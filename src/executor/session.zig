//! A caller's session variables, and what permission rules say once they are put in.

const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Error = Allocator.Error || error{ MissingSessionClaim, InvalidSessionClaim };

pub const Claims = union(enum) {
    /// Vouched for by a token, a webhook or the host.
    signed: std.json.ObjectMap,
    /// Those of a request that holds the admin secret.
    headers: std.StringHashMapUnmanaged([]const u8),

    /// The variable, which has to be there and hold something.
    pub fn get(self: Claims, name: []const u8) error{ MissingSessionClaim, InvalidSessionClaim }!Value {
        const held: Value = switch (self) {
            .signed => |claims| claims.get(name) orelse return error.MissingSessionClaim,
            .headers => |headers| .{ .string = headers.get(name) orelse return error.MissingSessionClaim },
        };
        if (held == .null or (held == .string and held.string.len == 0)) return error.InvalidSessionClaim;
        return held;
    }

    /// The variable as text: what a string holds, or the JSON of anything else.
    pub fn text(self: Claims, arena: Allocator, name: []const u8) Error![]const u8 {
        return textOf(arena, try self.get(name));
    }

    /// The session variables a function's session argument receives.
    pub fn document(self: Claims, arena: Allocator, role: []const u8) Allocator.Error!Value {
        var out: std.json.ObjectMap = .empty;
        switch (self) {
            .signed => |claims| for (claims.keys(), claims.values()) |name, value| {
                if (std.mem.startsWith(u8, name, "x-hasura-")) try out.put(arena, name, value);
            },
            .headers => |headers| {
                var entries = headers.iterator();
                while (entries.next()) |entry| if (std.mem.startsWith(u8, entry.key_ptr.*, "x-hasura-"))
                    try out.put(arena, entry.key_ptr.*, .{ .string = entry.value_ptr.* });
            },
        }
        _ = out.orderedRemove("x-hasura-admin-secret");
        try out.put(arena, "x-hasura-role", .{ .string = role });
        return .{ .object = out };
    }

    /// `rule` for this caller. Null is every row.
    pub fn bind(self: Claims, arena: Allocator, rule: ?ndc_ir.Expression) Error!?ndc_ir.Expression {
        const given = rule orelse return null;
        return try self.bound(arena, given) orelse given;
    }

    /// `given` with what the session holds in the place of each variable.
    pub fn fill(self: Claims, arena: Allocator, given: ndc_ir.SessionValue) Error!Value {
        switch (given) {
            .variable => |variable| return self.read(arena, variable),
            .fixed => |value| return value,
            .list => |items| {
                var out: std.json.Array = try .initCapacity(arena, items.len);
                for (items) |item| out.appendAssumeCapacity(try self.fill(arena, item));
                return .{ .array = out };
            },
            .object => |members| {
                var out: std.json.ObjectMap = .empty;
                for (members) |member| try out.put(arena, member.name, try self.fill(arena, member.value));
                return .{ .object = out };
            },
        }
    }

    /// Null where no variable is in `rule`, which then serves every caller as it is.
    fn bound(self: Claims, arena: Allocator, rule: ndc_ir.Expression) Error!?ndc_ir.Expression {
        switch (rule) {
            .and_, .or_ => |terms| {
                var out: ?[]ndc_ir.Expression = null;
                for (terms, 0..) |term, index| {
                    const filled = try self.bound(arena, term) orelse continue;
                    if (out == null) out = try arena.dupe(ndc_ir.Expression, terms);
                    out.?[index] = filled;
                }
                const given = out orelse return null;
                return if (rule == .and_) .{ .and_ = given } else .{ .or_ = given };
            },
            .not_ => |term| {
                const child = try arena.create(ndc_ir.Expression);
                child.* = try self.bound(arena, term.*) orelse return null;
                return .{ .not_ = child };
            },
            .exists => |exists| {
                const child = try arena.create(ndc_ir.Expression);
                child.* = try self.bound(arena, (exists.predicate orelse return null).*) orelse return null;
                return .{ .exists = .{ .in_collection = exists.in_collection, .predicate = child } };
            },
            .ruled => |both| {
                const own = try self.bound(arena, both.rule.*);
                const asked = try self.bound(arena, both.asked.*);
                if (own == null and asked == null) return null;
                return ndc_ir.ruled(arena, own orelse both.rule.*, asked orelse both.asked.*);
            },
            .binary_op => |comparison| {
                if (comparison.value != .session) return null;
                var out = comparison;
                out.value = .{ .scalar = try self.fill(arena, comparison.value.session) };
                return .{ .binary_op = out };
            },
            // A rule asks for no aggregate.
            .unary_op, .aggregate => return null,
        }
    }

    /// The text of any type is PostgreSQL's to read, a list's `{1,2}` too. JSON has to be
    /// what a literal of that type may be.
    fn read(self: Claims, arena: Allocator, wanted: ndc_ir.SessionVariable) Error!Value {
        const held = try self.get(wanted.name);
        const value = if (held != .string)
            held
        else if (if (wanted.list) held.string[0] == '[' else schema.isJsonScalar(wanted.scalar))
            try parsed(arena, held.string)
        else
            return held;
        if (wanted.list and value == .array) for (value.array.items) |item| if (item == .null) return error.InvalidSessionClaim;
        const field: schema.ObjectField = .{ .scalar_type = wanted.scalar, .array = wanted.list, .nullable = false };
        return if (schema.takes(field, value)) value else error.InvalidSessionClaim;
    }
};

/// What a string holds, or the JSON of anything else.
pub fn textOf(arena: Allocator, held: Value) Allocator.Error![]const u8 {
    return if (held == .string) held.string else std.json.Stringify.valueAlloc(arena, held, .{});
}

fn parsed(arena: Allocator, text: []const u8) Error!Value {
    const value = ndc_ir.numbers.parse(arena, text) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidSessionClaim;
    return if (value == .null) error.InvalidSessionClaim else value;
}

test "a session variable has to be what it stands for" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const signed = (try parsed(arena,
        \\{"x-hasura-id": 7, "x-hasura-name": "ann", "x-hasura-ids": [1, 2], "x-hasura-text": "[1, 2]",
        \\ "x-hasura-own": "{1,2}", "x-hasura-doc": "{\"a\": 0.12345678901234567890}", "x-hasura-holes": [1, null],
        \\ "x-hasura-place": {"type": "Point"}, "x-hasura-null": null, "x-hasura-empty": "", "x-hasura-yes": true}
    )).object;
    const claims: Claims = .{ .signed = signed };
    const invalid = error.InvalidSessionClaim;
    for ([_]struct { []const u8, []const u8, bool, Error![]const u8 }{
        .{ "id", "Int", false, "7" },
        .{ "id", "numeric", false, "7" },
        .{ "yes", "Boolean", false, "true" },
        .{ "place", "geography", false, "{\"type\":\"Point\"}" },
        // Text is any type's.
        .{ "name", "String", false, "\"ann\"" },
        .{ "name", "Int", false, "\"ann\"" },
        .{ "doc", "geography", false, "\"{\\\"a\\\": 0.12345678901234567890}\"" },
        // Nothing else is text, or a type that it is not of.
        .{ "id", "String", false, invalid },
        .{ "id", "uuid", false, invalid },
        .{ "id", "Boolean", false, invalid },
        .{ "yes", "Int", false, invalid },
        .{ "place", "String", false, invalid },
        .{ "ids", "Int", false, invalid },
        // Text of JSON is JSON where that is wanted, with every digit.
        .{ "doc", "jsonb", false, "{\"a\":0.12345678901234567890}" },
        .{ "ids", "jsonb", false, "[1,2]" },
        .{ "name", "jsonb", false, invalid },
        .{ "ids", "Int", true, "[1,2]" },
        .{ "text", "Int", true, "[1,2]" },
        .{ "own", "Int", true, "\"{1,2}\"" },
        .{ "ids", "String", true, invalid },
        .{ "holes", "Int", true, invalid },
        .{ "id", "Int", true, invalid },
        .{ "null", "String", false, invalid },
        .{ "empty", "String", false, invalid },
        .{ "other", "String", false, error.MissingSessionClaim },
    }) |case| {
        errdefer std.debug.print("{s} for {s}\n", .{ case[0], case[1] });
        const variable: ndc_ir.SessionVariable = .{ .name = try std.fmt.allocPrint(arena, "x-hasura-{s}", .{case[0]}), .scalar = case[1], .list = case[2] };
        const found = claims.fill(arena, .{ .variable = variable });
        if (case[3]) |expected|
            try std.testing.expectEqualStrings(expected, try std.json.Stringify.valueAlloc(arena, try found, .{}))
        else |err|
            try std.testing.expectError(err, found);
    }
    // In its place among what is every caller's.
    const id: ndc_ir.SessionValue = .{ .variable = .{ .name = "x-hasura-id", .scalar = "Float" } };
    const one: ndc_ir.SessionValue = .{ .fixed = .{ .integer = 1 } };
    const nested = try claims.fill(arena, .{ .list = &.{ one, .{ .object = &.{ .{ .name = "distance", .value = id }, .{ .name = "from", .value = one } } } } });
    try std.testing.expectEqualStrings("[1,{\"distance\":7,\"from\":1}]", try std.json.Stringify.valueAlloc(arena, nested, .{}));
}

test "only what holds a session variable is made anew for a caller" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var headers: std.StringHashMapUnmanaged([]const u8) = .empty;
    try headers.put(arena, "x-hasura-user-id", "7");
    const claims: Claims = .{ .headers = headers };

    const fixed: ndc_ir.Expression = .{ .binary_op = .{ .column = .{ .name = "open" }, .operator = .eq, .value = .{ .scalar = .{ .bool = true } } } };
    var own = fixed;
    own.binary_op.value = .{ .session = .{ .variable = .{ .name = "x-hasura-user-id", .scalar = "Int" } } };

    var alike = [_]ndc_ir.Expression{ fixed, fixed };
    const same = (try claims.bind(arena, .{ .or_ = &alike })).?;
    try std.testing.expect(same.or_.ptr == &alike);

    var denied = own;
    const owned: ndc_ir.Expression = .{ .exists = .{ .in_collection = .{ .related = .{ .relationship = "owner" } }, .predicate = &denied } };
    var mixed = [_]ndc_ir.Expression{ fixed, owned, .{ .not_ = &own } };
    const bound = (try claims.bind(arena, .{ .and_ = &mixed })).?;
    try std.testing.expectEqualStrings("7", bound.and_[1].exists.predicate.?.binary_op.value.scalar.string);
    try std.testing.expectEqualStrings("7", bound.and_[2].not_.binary_op.value.scalar.string);
    // The rule itself is every caller's, and stays as it was.
    try std.testing.expect(mixed[1].exists.predicate.?.binary_op.value == .session);
    try std.testing.expectEqual(null, try claims.bind(arena, null));
    try std.testing.expectError(error.MissingSessionClaim, (Claims{ .headers = .empty }).bind(arena, owned));
}
