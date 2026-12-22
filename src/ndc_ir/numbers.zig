//! Numbers that keep every digit through JSON and GraphQL, so exact decimals
//! reach PostgreSQL and clients unrounded.
const std = @import("std");

/// Whether a double keeps every digit of the number `text` spells: any decimal
/// of fifteen significant digits survives the round trip.
pub fn fitsDouble(text: []const u8) bool {
    var significant: usize = 0;
    var zeros: usize = 0;
    for (text) |byte| {
        if (byte == 'e' or byte == 'E') break;
        if (byte < '0' or byte > '9') continue;
        if (byte == '0') {
            if (significant != 0) zeros += 1;
        } else {
            significant += zeros + 1;
            zeros = 0;
        }
    }
    return significant <= 15;
}

/// Parses JSON so that no number loses a digit: each becomes an integer or a
/// double where that holds it, and otherwise stays as written.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) std.json.ParseError(std.json.Scanner)!std.json.Value {
    var value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{ .allocate = .alloc_always, .parse_numbers = false });
    restore(&value);
    return value;
}

/// Applies the same rule to a document parsed with `parse_numbers` off.
pub fn restore(value: *std.json.Value) void {
    switch (value.*) {
        .number_string => |text| {
            if (std.fmt.parseInt(i64, text, 10)) |integer| {
                value.* = .{ .integer = integer };
            } else |_| if (fitsDouble(text)) {
                if (std.fmt.parseFloat(f64, text)) |number| {
                    value.* = .{ .float = number };
                } else |_| {}
            }
        },
        .array => |array| for (array.items) |*item| restore(item),
        .object => |object| for (object.values()) |*item| restore(item),
        else => {},
    }
}

test "fitsDouble counts significant digits" {
    for ([_][]const u8{ "0.1", "-12.5", "100000000000000000000", "0.00000000000000000000001", "1.5e300" }) |text| {
        try std.testing.expect(fitsDouble(text));
    }
    for ([_][]const u8{ "12345678901234567890.123456789", "1.00000000000000000001" }) |text| {
        try std.testing.expect(!fitsDouble(text));
    }
}

test "parse keeps digits a double would drop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = "{\"a\":1.5,\"b\":7,\"c\":[1.00000000000000000001]}";
    const value = try parse(arena.allocator(), text);
    try std.testing.expectEqualStrings(text, try std.json.Stringify.valueAlloc(arena.allocator(), value, .{}));
    try std.testing.expect(value.object.get("a").? == .float);
    try std.testing.expect(value.object.get("b").? == .integer);
}
