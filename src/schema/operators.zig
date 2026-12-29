//! Which operators compare a column and with what, and which JSON it takes. The
//! published types, the SQL generator and permission rules all read this one
//! table, so none of them can know an operator that another does not.
const std = @import("std");
const json = @import("json");
const ndc_ir = @import("ndc_ir");
const model = @import("model.zig");

const Operator = ndc_ir.BinaryOperator;
const ObjectField = model.ObjectField;

/// What an operator compares a column with.
pub const Operand = union(enum) {
    /// A value of this type.
    value: ObjectField,
    /// A list of values of this type.
    any_of: ObjectField,
    /// `{distance, from, use_spheroid}`, with `from` of this type.
    within: ObjectField,
};

const comparisons = [_]Operator{ .eq, .neq, .gt, .gte, .lt, .lte, .in, .nin };

/// Those of the values of an enum table, which have no order to rely on.
pub const unordered = [_]Operator{ .eq, .neq, .in, .nin };

/// The operators of a column, as v2 publishes them.
pub fn operators(column: ObjectField) []const Operator {
    const scalar = column.scalar_type;
    if (column.array) return &(comparisons ++ .{ .contains, .contained_in });
    if (model.isTextScalar(scalar)) return &(comparisons ++ Operator.text_patterns);
    if (std.mem.eql(u8, scalar, "jsonb")) return &(comparisons ++ Operator.jsonb_operators);
    if (std.mem.eql(u8, scalar, "ltree")) return &(comparisons ++ Operator.ltree_operators);
    if (std.mem.eql(u8, scalar, "geometry")) return &(comparisons ++ Operator.geometry_operators);
    if (std.mem.eql(u8, scalar, "geography")) return &(comparisons ++ Operator.geography_operators);
    return &comparisons;
}

/// Null where the column has no such operator.
pub fn operand(column: ObjectField, operator: Operator) ?Operand {
    if (std.mem.indexOfScalar(Operator, operators(column), operator) == null) return null;
    return switch (operator) {
        .in, .nin => .{ .any_of = column },
        .has_key, .jsonb_path_exists, .jsonb_path_match => .{ .value = of("String", false) },
        .has_keys_any, .has_keys_all, .matches_any => .{ .value = of("String", true) },
        .ancestor_any, .descendant_any => .{ .value = of("ltree", true) },
        .matches => .{ .value = of("lquery", false) },
        .matches_fulltext => .{ .value = of("ltxtquery", false) },
        .st_d_within, .st_3d_d_within => .{ .within = column },
        else => .{ .value = column },
    };
}

/// The column as `_cast` reads it, or null where it cannot be read so.
pub fn castTo(column: ObjectField, scalar: []const u8) ?ObjectField {
    if (column.array or std.mem.eql(u8, column.scalar_type, scalar)) return null;
    const text = std.mem.eql(u8, scalar, "String") and std.mem.eql(u8, column.scalar_type, "jsonb");
    const place = model.isGeoScalar(scalar) and model.isGeoScalar(column.scalar_type);
    return if (text or place) of(scalar, false) else null;
}

/// Whether a column may be given this value, which is not null. Only its kind
/// counts: PostgreSQL reads the text of each type, and says what it cannot.
pub fn takes(column: ObjectField, value: std.json.Value) bool {
    const scalar = column.scalar_type;
    if (column.array) return switch (value) {
        // PostgreSQL's own notation, such as `{1,2}`.
        .string => true,
        .array => |items| for (items.items) |item| {
            if (item != .null and !takes(of(scalar, false), item)) break false;
        } else true,
        else => false,
    };
    if (model.isJsonScalar(scalar)) return true;
    if (model.isGeoScalar(scalar)) return value == .object;
    return switch (value) {
        .string => true,
        .bool => std.mem.eql(u8, scalar, "Boolean"),
        .integer => |number| if (std.mem.eql(u8, scalar, "Int"))
            std.math.cast(i32, number) != null
        else if (std.mem.eql(u8, scalar, "smallint"))
            std.math.cast(i16, number) != null
        else
            model.isNumberScalar(scalar),
        .float, .number_string => model.isNumberScalar(scalar) and !model.isIntegerScalar(scalar),
        // An extension's type that is written as a list, such as a `vector`.
        .array => model.isEnumScalar(scalar),
        .null, .object => false,
    };
}

fn of(scalar: []const u8, array: bool) ObjectField {
    return .{ .scalar_type = scalar, .array = array, .nullable = false };
}

test "an operator belongs to a type, and says what it takes" {
    const text = of("String", false);
    const document = of("jsonb", false);
    try std.testing.expectEqual(null, operand(of("Int", false), .like));
    try std.testing.expectEqual(null, operand(text, .has_key));
    try std.testing.expectEqual(null, operand(of("String", true), .like));
    try std.testing.expectEqualStrings("String", operand(document, .has_key).?.value.scalar_type);
    try std.testing.expect(operand(document, .has_keys_any).?.value.array);
    try std.testing.expectEqualStrings("jsonb", operand(document, .contains).?.value.scalar_type);
    try std.testing.expect(operand(of("Int", true), .contains).?.value.array);
    try std.testing.expect(operand(of("Int", true), .in).?.any_of.array);
    try std.testing.expectEqualStrings("geometry", operand(of("geometry", false), .st_d_within).?.within.scalar_type);
}

test "only jsonb is read as text, and only a place as the other kind of place" {
    try std.testing.expectEqualStrings("String", castTo(of("jsonb", false), "String").?.scalar_type);
    try std.testing.expectEqualStrings("geography", castTo(of("geometry", false), "geography").?.scalar_type);
    for ([_][2][]const u8{ .{ "Int", "String" }, .{ "jsonb", "geometry" }, .{ "geometry", "String" }, .{ "geometry", "geometry" } }) |pair|
        try std.testing.expectEqual(null, castTo(of(pair[0], false), pair[1]));
}

test "a column takes JSON of its kind, and text is left for PostgreSQL to read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { []const u8, bool, []const u8, bool };
    for ([_]Case{
        .{ "Int", false, "5", true },           .{ "Int", false, "3000000000", false }, .{ "bigint", false, "3000000000", true },
        .{ "smallint", false, "40000", false }, .{ "Int", false, "1.5", false },        .{ "numeric", false, "1.5", true },
        .{ "Int", false, "\"5\"", true },       .{ "Int", false, "true", false },       .{ "Boolean", false, "true", true },
        .{ "date", false, "5", false },         .{ "date", false, "\"today\"", true },  .{ "uuid", false, "{}", false },
        .{ "jsonb", false, "[1, {}]", true },   .{ "geometry", false, "{}", true },     .{ "geometry", false, "\"POINT(1 2)\"", false },
        .{ "Int", true, "[1, null]", true },    .{ "Int", true, "[1, true]", false },   .{ "Int", true, "\"{1,2}\"", true },
        .{ "Int", true, "1", false },           .{ "vector", false, "[1, 2]", true },   .{ "uuid", false, "[1]", false },
    }) |case| {
        const scalar, const array, const text, const taken = case;
        errdefer std.debug.print("{s} {s}\n", .{ scalar, text });
        try std.testing.expectEqual(taken, takes(of(scalar, array), try json.parse(arena.allocator(), text)));
    }
}
