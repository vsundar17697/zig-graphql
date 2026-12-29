const std = @import("std");

pub const BinaryOperator = enum {
    eq,
    neq,
    gt,
    gte,
    lt,
    lte,
    in,
    nin,
    like,
    nlike,
    ilike,
    nilike,
    regex,
    nregex,
    iregex,
    niregex,
    similar,
    nsimilar,
    contains,
    contained_in,
    has_key,
    has_keys_any,
    has_keys_all,
    jsonb_path_exists,
    jsonb_path_match,
    ancestor,
    ancestor_any,
    descendant,
    descendant_any,
    matches,
    matches_any,
    matches_fulltext,
    st_contains,
    st_crosses,
    st_equals,
    st_intersects,
    st_overlaps,
    st_touches,
    st_within,
    st_d_within,
    st_3d_d_within,
    st_3d_intersects,

    /// v2's operators on `geometry`, and on `geography`, which has two.
    pub const geometry_operators = [_]BinaryOperator{ .st_contains, .st_crosses, .st_equals, .st_intersects, .st_overlaps, .st_touches, .st_within, .st_d_within, .st_3d_d_within, .st_3d_intersects };
    pub const geography_operators = [_]BinaryOperator{ .st_intersects, .st_d_within };
    pub const spatial_operators = geometry_operators;

    pub const ltree_operators = [_]BinaryOperator{ .ancestor, .ancestor_any, .descendant, .descendant_any, .matches, .matches_any, .matches_fulltext };

    pub const jsonb_operators = [_]BinaryOperator{ .contains, .contained_in, .has_key, .has_keys_any, .has_keys_all, .jsonb_path_exists, .jsonb_path_match };

    pub const text_patterns = [_]BinaryOperator{ .like, .nlike, .ilike, .nilike, .regex, .nregex, .iregex, .niregex, .similar, .nsimilar };
};
/// `holds`: the target's `measured` filter is true.
pub const UnaryOperator = enum { is_null, holds };

/// What an extension computes from a column and a value: one of the column's
/// measures or filters, by the name the schema publishes it under.
pub const Measured = struct {
    name: []const u8,
    /// The measure's method; its first when empty.
    method: []const u8 = "",
    /// Null for a measure that takes none.
    value: std.json.Value = .null,
};

/// Both GraphQL and the NDC wire format use underscore-prefixed operator names.
pub fn binaryOperatorFromName(name: []const u8) ?BinaryOperator {
    if (name.len < 2 or name[0] != '_') return null;
    return std.meta.stringToEnum(BinaryOperator, name[1..]);
}

test "binaryOperatorFromName maps known names and rejects unknown ones" {
    try std.testing.expectEqual(BinaryOperator.eq, binaryOperatorFromName("_eq").?);
    try std.testing.expectEqual(BinaryOperator.in, binaryOperatorFromName("_in").?);
    try std.testing.expectEqual(@as(?BinaryOperator, null), binaryOperatorFromName("_bogus"));
}

/// A column, or the related row's that `path` leads to where an order names one.
pub const ComparisonTarget = struct {
    name: []const u8,
    /// The scalar to compare it as in place of its own, as v2's `_cast`: a
    /// `jsonb` as a `String`, a `geometry` as a `geography`, or the reverse.
    cast_to: []const u8 = "",
    /// Not the column itself but this of it.
    measured: ?Measured = null,
    path: []const []const u8 = &.{},
};

/// Reuses std.json.Value rather than inventing a parallel scalar-value type:
/// GraphQL literals and query-builder literals both collapse to JSON-shaped
/// values before reaching sql_gen, and `_in`'s list argument is naturally a
/// JSON array.
pub const ScalarValue = std.json.Value;

pub const ComparisonValue = union(enum) {
    scalar: ScalarValue,
    /// Of a permission rule. No SQL is made of it: what the caller's session
    /// holds is put in first, which leaves a `scalar`.
    session: SessionValue,
    /// One of the `variables` of an NDC query, which runs once for each set of them.
    variable: []const u8,
    /// Of a permission rule: another column.
    column: OtherColumn,
};

/// A column of the same row, or of the row that is being looked at in the table
/// `out` levels further out, where each `exists` is one.
pub const OtherColumn = struct { name: []const u8, out: usize = 0 };

/// A value with session variables in it.
pub const SessionValue = union(enum) {
    variable: SessionVariable,
    /// A part that is every caller's alike.
    fixed: ScalarValue,
    list: []const SessionValue,
    object: []const Member,

    pub const Member = struct { name: []const u8, value: SessionValue };
};

/// What the caller's session holds under `name`: a value of this type, or a `list` of them.
pub const SessionVariable = struct { name: []const u8, scalar: []const u8, list: bool = false };

pub const BinaryComparison = struct {
    column: ComparisonTarget,
    operator: BinaryOperator,
    value: ComparisonValue,
};

pub const UnaryComparison = struct {
    column: ComparisonTarget,
    operator: UnaryOperator,
};

/// Which collection an `exists` expression checks: `related` follows a named
/// relationship from the current collection (the common case, and the only
/// one that needs a join-condition fold in sql_gen); `unrelated` checks an
/// arbitrary collection with no join at all (a bare correlated-or-uncorrelated
/// existence check, predicate-only).
pub const ExistsInCollection = union(enum) {
    related: struct { relationship: []const u8 },
    unrelated: struct { collection: []const u8 },
};

pub const ExistsExpression = struct {
    in_collection: ExistsInCollection,
    /// Absent means "any row exists at all" with no further filtering.
    predicate: ?*Expression,
};

/// A comparison with an aggregate over the rows a relationship reaches.
pub const AggregateExists = struct {
    relationship: []const u8,
    function: enum { count, bool_and, bool_or },
    /// Empty counts rows.
    columns: []const []const u8 = &.{},
    distinct: bool = false,
    /// Which related rows are aggregated.
    filter: ?*Expression = null,
    /// Compares the result, which it names `aggregate_value`.
    condition: *Expression,
};

pub const aggregate_value = "pg_gql_value";

/// Both, and which is which: `asked` may fail on a value, and must then not have
/// been tried on a row that `rule` hides.
pub const Ruled = struct { rule: *Expression, asked: *Expression };

/// The rows that `rule` admits and `asked` keeps, where null is all of them.
pub fn ruled(arena: std.mem.Allocator, rule: ?Expression, asked: ?Expression) std.mem.Allocator.Error!?Expression {
    const both = try arena.dupe(Expression, &.{ rule orelse return asked, asked orelse return rule });
    return .{ .ruled = .{ .rule = &both[0], .asked = &both[1] } };
}

/// Recursive boolean expression tree (predicate / filter). `and_`/`or_`/`not_`
/// own their child expressions (and the `and_`/`or_` slice itself); `exists`
/// owns its boxed predicate the same way `not_` owns its child; leaf nodes
/// own nothing since ComparisonTarget/ComparisonValue only ever borrow slices
/// from an arena the caller controls.
pub const Expression = union(enum) {
    and_: []Expression,
    or_: []Expression,
    not_: *Expression,
    binary_op: BinaryComparison,
    unary_op: UnaryComparison,
    exists: ExistsExpression,
    aggregate: AggregateExists,
    ruled: Ruled,

    pub fn deinit(self: *Expression, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .and_, .or_ => |list| {
                for (list) |*child| child.deinit(allocator);
                allocator.free(list);
            },
            .not_ => |child| {
                child.deinit(allocator);
                allocator.destroy(child);
            },
            .exists => |*e| {
                if (e.predicate) |child| {
                    child.deinit(allocator);
                    allocator.destroy(child);
                }
            },
            .aggregate => |*a| {
                if (a.filter) |child| {
                    child.deinit(allocator);
                    allocator.destroy(child);
                }
                a.condition.deinit(allocator);
                allocator.destroy(a.condition);
            },
            .ruled => |both| for ([_]*Expression{ both.rule, both.asked }) |child| {
                child.deinit(allocator);
                allocator.destroy(child);
            },
            .binary_op, .unary_op => {},
        }
    }
};

test "binary_op leaf needs no cleanup" {
    var expr = Expression{ .binary_op = .{
        .column = .{ .name = "Title" },
        .operator = .eq,
        .value = .{ .scalar = .{ .string = "Foo" } },
    } };
    expr.deinit(std.testing.allocator); // must not touch the allocator at all
}

test "not_ frees its boxed child" {
    const allocator = std.testing.allocator;
    const child = try allocator.create(Expression);
    child.* = .{ .unary_op = .{ .column = .{ .name = "ArtistId" }, .operator = .is_null } };

    var expr = Expression{ .not_ = child };
    expr.deinit(allocator); // leak-checked by std.testing.allocator
}

test "and_ frees the slice and recursively frees each child" {
    const allocator = std.testing.allocator;
    const children = try allocator.alloc(Expression, 2);
    children[0] = .{ .binary_op = .{
        .column = .{ .name = "AlbumId" },
        .operator = .gt,
        .value = .{ .scalar = .{ .integer = 1 } },
    } };
    const nested_child = try allocator.create(Expression);
    nested_child.* = .{ .unary_op = .{ .column = .{ .name = "Title" }, .operator = .is_null } };
    children[1] = .{ .not_ = nested_child };

    var expr = Expression{ .and_ = children };
    expr.deinit(allocator);
}

test "exists with no predicate needs no cleanup" {
    var expr = Expression{ .exists = .{
        .in_collection = .{ .related = .{ .relationship = "albums" } },
        .predicate = null,
    } };
    expr.deinit(std.testing.allocator);
}

test "exists frees its boxed predicate" {
    const allocator = std.testing.allocator;
    const predicate = try allocator.create(Expression);
    predicate.* = .{ .binary_op = .{
        .column = .{ .name = "Title" },
        .operator = .eq,
        .value = .{ .scalar = .{ .string = "Foo" } },
    } };

    var expr = Expression{ .exists = .{
        .in_collection = .{ .unrelated = .{ .collection = "album" } },
        .predicate = predicate,
    } };
    expr.deinit(allocator);
}

test "_in operator carries a JSON array scalar value" {
    var array = std.json.Array.init(std.testing.allocator);
    defer array.deinit();
    try array.append(.{ .string = "Album1" });
    try array.append(.{ .string = "Album2" });

    const expr = Expression{ .binary_op = .{
        .column = .{ .name = "Title" },
        .operator = .in,
        .value = .{ .scalar = .{ .array = array } },
    } };
    try std.testing.expectEqual(@as(usize, 2), expr.binary_op.value.scalar.array.items.len);
}
