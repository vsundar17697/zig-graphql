//! Pure reservation rules.

const std = @import("std");

pub const max_per_request = 4;

pub fn checkQuantity(quantity: i64) error{InvalidQuantity}!void {
    if (quantity < 1 or quantity > max_per_request) return error.InvalidQuantity;
}

test "a request takes between one and four seats" {
    for ([_]i64{ 1, max_per_request }) |quantity| try checkQuantity(quantity);
    for ([_]i64{ std.math.minInt(i64), 0, max_per_request + 1 }) |quantity|
        try std.testing.expectError(error.InvalidQuantity, checkQuantity(quantity));
}
