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

/// The double `text` spells, where one keeps all of it. None does beyond a
/// double's range, where it would read as infinity or zero.
pub fn double(text: []const u8) ?f64 {
    if (!fitsDouble(text)) return null;
    const number = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(number)) return null;
    if (number == 0) for (text) |byte| switch (byte) {
        '1'...'9' => return null,
        'e', 'E' => break,
        else => {},
    };
    return number;
}

/// Parses JSON so that no number loses a digit: each becomes an integer or a
/// double where that holds it, and otherwise stays as written.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) std.json.ParseError(std.json.Scanner)!std.json.Value {
    if (try Fast.document(allocator, text)) |value| return value;
    return parseSlowly(allocator, text, .@"error");
}

/// `parse` for what PostgreSQL answers. A `json` column keeps a key given
/// twice, and one such value must not fail the rows around it: the last one
/// counts, as it does in `jsonb`.
pub fn parseStored(allocator: std.mem.Allocator, text: []const u8) std.json.ParseError(std.json.Scanner)!std.json.Value {
    if (try Fast.document(allocator, text)) |value| return value;
    return parseSlowly(allocator, text, .use_last);
}

fn parseSlowly(allocator: std.mem.Allocator, text: []const u8, repeated: @FieldType(std.json.ParseOptions, "duplicate_field_behavior")) std.json.ParseError(std.json.Scanner)!std.json.Value {
    var value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{
        .allocate = .alloc_always,
        .parse_numbers = false,
        .duplicate_field_behavior = repeated,
    });
    restore(&value);
    return value;
}

/// The same answers as `parseSlowly` for ordinary documents, several times
/// sooner: large results spend most of the server's time here. Whatever is
/// not ordinary, a mistake included, is `Unusual` and left to that one, so
/// this need not know every rule, only never accept what it does not know.
const Fast = struct {
    const Error = std.mem.Allocator.Error || error{Unusual};
    const Value = std.json.Value;
    /// Recursion stops here; the other parser keeps its stack on the heap.
    const max_depth = 64;

    allocator: std.mem.Allocator,
    /// A copy the document's strings point into.
    text: []const u8,
    at: usize = 0,

    fn document(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?Value {
        if (!std.unicode.utf8ValidateSlice(text)) return null;
        var self: Fast = .{ .allocator = allocator, .text = try allocator.dupe(u8, text) };
        var shape: Shape = .{};
        const parsed = self.value(max_depth, &shape) catch |err| switch (err) {
            error.Unusual => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.space();
        return if (self.at == text.len) parsed else null;
    }

    /// How large the value before this one was, in the same place: the rows
    /// of a result have the same keys, so each map is allocated once.
    const Shape = struct { fields: usize = 0 };

    fn value(self: *Fast, depth: usize, shape: *Shape) Error!Value {
        self.space();
        return switch (self.peek()) {
            '{' => self.object(depth, shape),
            '[' => self.array(depth),
            '"' => .{ .string = try self.string() },
            't' => self.literal("true", .{ .bool = true }),
            'f' => self.literal("false", .{ .bool = false }),
            'n' => self.literal("null", .null),
            '-', '0'...'9' => self.number(),
            else => error.Unusual,
        };
    }

    fn object(self: *Fast, depth: usize, shape: *Shape) Error!Value {
        if (depth == 0) return error.Unusual;
        self.at += 1;
        var map: std.json.ObjectMap = .empty;
        self.space();
        if (self.peek() == '}') {
            self.at += 1;
            return .{ .object = map };
        }
        // Exactly: the usual growth would leave room for as many again. A large
        // map gains little by it.
        if (shape.fields > 0 and shape.fields <= 8) try map.entries.setCapacity(self.allocator, shape.fields);
        var inner: Shape = .{};
        while (true) {
            self.space();
            if (self.peek() != '"') return error.Unusual;
            const entry = try map.getOrPut(self.allocator, try self.string());
            if (entry.found_existing) return error.Unusual;
            self.space();
            if (self.peek() != ':') return error.Unusual;
            self.at += 1;
            // Parsed apart from the map, which does not move meanwhile.
            entry.value_ptr.* = try self.value(depth - 1, &inner);
            self.space();
            switch (self.peek()) {
                ',' => self.at += 1,
                '}' => break,
                else => return error.Unusual,
            }
        }
        self.at += 1;
        shape.fields = map.count();
        return .{ .object = map };
    }

    fn array(self: *Fast, depth: usize) Error!Value {
        if (depth == 0) return error.Unusual;
        self.at += 1;
        var items: std.json.Array = .init(self.allocator);
        self.space();
        if (self.peek() == ']') {
            self.at += 1;
            return .{ .array = items };
        }
        var shape: Shape = .{};
        while (true) {
            try items.append(try self.value(depth - 1, &shape));
            self.space();
            switch (self.peek()) {
                ',' => self.at += 1,
                ']' => break,
                else => return error.Unusual,
            }
        }
        self.at += 1;
        return .{ .array = items };
    }

    fn string(self: *Fast) Error![]const u8 {
        const start = self.at + 1;
        var end = start;
        while (end < self.text.len) : (end += 1) switch (self.text[end]) {
            '"' => {
                self.at = end + 1;
                return self.text[start..end];
            },
            '\\' => return self.escaped(end),
            0...0x1f => return error.Unusual,
            else => {},
        };
        return error.Unusual;
    }

    /// A string with an escape at `from`: found here, read by the other parser.
    fn escaped(self: *Fast, from: usize) Error![]const u8 {
        const start = self.at;
        var end = from;
        while (end < self.text.len and self.text[end] != '"') end += if (self.text[end] == '\\') 2 else 1;
        if (end >= self.text.len) return error.Unusual;
        self.at = end + 1;
        return std.json.parseFromSliceLeaky([]const u8, self.allocator, self.text[start..self.at], .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unusual,
        };
    }

    fn number(self: *Fast) Error!Value {
        const start = self.at;
        if (self.peek() == '-') self.at += 1;
        const whole = self.at;
        const length = self.digits();
        if (length == 0 or (length > 1 and self.text[whole] == '0')) return error.Unusual;
        if (self.peek() == '.') {
            self.at += 1;
            if (self.digits() == 0) return error.Unusual;
        }
        if (self.peek() == 'e' or self.peek() == 'E') {
            self.at += 1;
            if (self.peek() == '+' or self.peek() == '-') self.at += 1;
            if (self.digits() == 0) return error.Unusual;
        }
        var parsed: Value = .{ .number_string = self.text[start..self.at] };
        restore(&parsed);
        return parsed;
    }

    fn digits(self: *Fast) usize {
        const start = self.at;
        while (std.ascii.isDigit(self.peek())) self.at += 1;
        return self.at - start;
    }

    fn literal(self: *Fast, word: []const u8, parsed: Value) Error!Value {
        if (!std.mem.startsWith(u8, self.text[self.at..], word)) return error.Unusual;
        self.at += word.len;
        return parsed;
    }

    /// The next byte, or one no document has there.
    fn peek(self: *const Fast) u8 {
        return if (self.at < self.text.len) self.text[self.at] else 0;
    }

    fn space(self: *Fast) void {
        while (true) switch (self.peek()) {
            ' ', '\n', '\r', '\t' => self.at += 1,
            else => return,
        };
    }
};

/// Applies the same rule to a document parsed with `parse_numbers` off.
pub fn restore(value: *std.json.Value) void {
    switch (value.*) {
        .number_string => |text| {
            if (std.fmt.parseInt(i64, text, 10)) |integer| {
                value.* = .{ .integer = integer };
            } else |_| if (double(text)) |number| {
                value.* = .{ .float = number };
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

fn expectSame(expected: std.json.Value, found: std.json.Value) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(found));
    switch (expected) {
        .null => {},
        .bool => |value| try std.testing.expectEqual(value, found.bool),
        .integer => |value| try std.testing.expectEqual(value, found.integer),
        .float => |value| try std.testing.expectEqual(@as(u64, @bitCast(value)), @as(u64, @bitCast(found.float))),
        .number_string => |value| try std.testing.expectEqualStrings(value, found.number_string),
        .string => |value| try std.testing.expectEqualStrings(value, found.string),
        .array => |value| {
            try std.testing.expectEqual(value.items.len, found.array.items.len);
            for (value.items, found.array.items) |one, other| try expectSame(one, other);
        },
        .object => |value| {
            try std.testing.expectEqual(value.count(), found.object.count());
            for (value.keys(), found.object.keys()) |one, other| try std.testing.expectEqualStrings(one, other);
            for (value.values(), found.object.values()) |one, other| try expectSame(one, other);
        },
    }
}

/// The fast parser may leave a document to the other, never answer otherwise.
fn compareParsers(text: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fast = try Fast.document(a, text) orelse return false;
    try expectSame(try parseSlowly(a, text, .@"error"), fast);
    return true;
}

test "a number beyond a double's range stays as written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "1e999", "-1e999", "1e-999", "1" ++ &@as([400]u8, @splat('0')) }) |text| {
        const written = try std.json.Stringify.valueAlloc(a, try parse(a, text), .{});
        try std.testing.expectEqualStrings(text, written);
    }
    try std.testing.expectEqual(0, (try parse(a, "0.0e5")).float);
}

test "ordinary documents take the fast parser and read the same" {
    for ([_][]const u8{
        \\{"rows":[{"id":1,"n":-0,"t":"é\u00e9\n\"\\","j":{}},{"id":2,"n":1.50,"t":"","j":[]}],"aggregates":{"count":2}}
        ,
        " [ 1e3 , -12.5E-2 , 9223372036854775807 , 9223372036854775808 , 0.1234567890123456789 , true , false , null ] ",
        \\"\ud83d\ude00"
        ,
        "0",
    }) |text| try std.testing.expect(try compareParsers(text));
}

test "rows of any width find every key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.Io.Writer.Allocating = .init(a);
    // Each width after itself, after a narrower one and after a wider one.
    try text.writer.writeByte('[');
    for ([_]usize{ 1, 1, 2, 4, 4, 5, 5, 8, 8, 9, 9, 20, 20, 3, 8, 4, 0, 5 }, 0..) |width, row| {
        if (row > 0) try text.writer.writeByte(',');
        try text.writer.writeByte('{');
        for (0..width) |i| try text.writer.print("{s}\"k{d}\":{d}", .{ if (i > 0) "," else "", i, i });
        try text.writer.writeByte('}');
    }
    try text.writer.writeByte(']');
    try std.testing.expect(try compareParsers(text.written()));
    const rows = (try parse(a, text.written())).array.items;
    for (rows) |*row| {
        for (0..row.object.count()) |i| {
            const key = try std.fmt.allocPrint(a, "k{d}", .{i});
            try std.testing.expectEqual(@as(i64, @intCast(i)), row.object.get(key).?.integer);
        }
        try row.object.put(a, "more", .null);
        try std.testing.expect(row.object.contains("more"));
    }
}

test "mistakes and oddities are left to the standard parser" {
    for ([_][]const u8{
        "",         " ",      "{",     "[1,]",  "{\"a\":1,}",        "{\"a\"}",       "01",     "-",                                                     "1.",      "1e",
        "+1",       ".5",     "tru",   "nullx", "[1 2]",             "1 1",           "\"a",    "\"\n\"",                                                "\"\\x\"", "\"\\ud800\"",
        "\"\xff\"", "[\x00]", "{a:1}", "[1}",   "{\"a\":1,\"a\":2}", "\xef\xbb\xbf1", "\"\\\"", &(@as([65]u8, @splat('[')) ++ @as([65]u8, @splat(']'))),
    }) |text| try std.testing.expect(!try compareParsers(text));
}

test "a key stored twice is refused from a client and read from the database" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = "[{\"j\":{\"a\":1,\"b\":3,\"a\":2}},{\"j\":1.5}]";
    try std.testing.expectError(error.DuplicateField, parse(arena.allocator(), text));
    const stored = try parseStored(arena.allocator(), text);
    try std.testing.expectEqualStrings("[{\"j\":{\"a\":2,\"b\":3}},{\"j\":1.5}]", try std.json.Stringify.valueAlloc(arena.allocator(), stored, .{}));
}

test "fuzz: both parsers read every document alike" {
    try std.testing.fuzz({}, fuzzParsers, .{ .corpus = &.{
        \\{"rows":[{"id":1,"n":-1.5e3,"t":"\u00e9\\","j":{"k":[true,false,null]}}]}
    } });
}

fn fuzzParsers(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [512]u8 = undefined;
    _ = try compareParsers(buffer[0..smith.slice(&buffer)]);
}
