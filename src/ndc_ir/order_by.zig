const expression = @import("expression.zig");

pub const OrderDirection = enum { asc, desc, asc_nulls_first, asc_nulls_last, desc_nulls_first, desc_nulls_last };

pub const OrderAggregate = enum {
    count,
    column_count,
    min,
    max,
    sum,
    avg,
    stddev,
    stddev_pop,
    stddev_samp,
    variance,
    var_pop,
    var_samp,

    pub fn requiresNumeric(self: OrderAggregate) bool {
        return switch (self) {
            .count, .column_count, .min, .max => false,
            else => true,
        };
    }
};

pub const OrderByElement = struct {
    target: expression.ComparisonTarget,
    direction: OrderDirection,
    aggregate: ?OrderAggregate = null,
    distinct: bool = false,
    aggregate_limit: ?u32 = null,
    /// Arena-owned policy predicates for each hop, applied before reading its sort key.
    path_predicates: []const ?expression.Expression = &.{},
};

const std = @import("std");

test "OrderByElement is a plain value type, no cleanup needed" {
    const element = OrderByElement{
        .target = .{ .name = "Title" },
        .direction = .asc,
    };
    try std.testing.expectEqual(OrderDirection.asc, element.direction);
}
