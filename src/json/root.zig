//! JSON in and out.
//!
//! Numbers keep every digit, so exact decimals reach PostgreSQL and clients
//! unrounded. And no nesting ends the process: `std.json.Stringify` panics past
//! 256 levels, and whatever walks a tree calls itself for each of its levels.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The most lists and objects one inside the other in a tree: more than rows nest,
/// which is 64 selections deep at three levels each. What lies deeper stays text,
/// as a `number_string`, and is written again as it was read.
pub const max_depth = 200;

pub const Error = Allocator.Error || error{ SyntaxError, DuplicateField };

pub const Reading = struct {
    /// A key given twice in one object is refused, or its last value counts.
    repeated: enum { refused, last } = .refused,
    /// A number is the integer or the double that holds all of it and otherwise
    /// its text, or always its text.
    numbers: enum { held, text } = .held,
};

/// What a caller or another service sent.
pub fn parse(arena: Allocator, source: []const u8) Error!Value {
    return read(arena, source, .{});
}

/// What PostgreSQL answered. A `json` column keeps a key given twice, and one
/// such value must not fail the rows around it: the last one counts, as it does
/// in `jsonb`.
pub fn parseStored(arena: Allocator, source: []const u8) Error!Value {
    return read(arena, source, .{ .repeated = .last });
}

/// `source` as a `T`. What `T` holds of any kind is a tree no deeper than others.
pub fn parseInto(comptime T: type, arena: Allocator, source: []const u8, reading: Reading) (Error || std.json.ParseFromValueError)!T {
    return std.json.parseFromValueLeaky(T, arena, try read(arena, source, reading), .{});
}

/// The tree borrows nothing from `source`.
pub fn read(arena: Allocator, source: []const u8, reading: Reading) Error!Value {
    if (!std.unicode.utf8ValidateSlice(source)) return error.SyntaxError;
    var parser: Parser = .{ .arena = arena, .text = try arena.dupe(u8, source), .reading = reading };
    const value = try parser.value();
    parser.space();
    return if (parser.at == source.len) value else error.SyntaxError;
}

/// How many values a JSON text holds, and how deep they nest, without reading
/// them: each takes far more memory than its text. Counts at least as many as
/// there are, for each follows a comma or opens a list or an object.
pub fn measure(source: []const u8) struct { values: usize, depth: usize } {
    var values: usize = 0;
    var deepest: usize = 0;
    var depth: usize = 0;
    var quoted = false;
    var at: usize = 0;
    while (at < source.len) : (at += 1) switch (source[at]) {
        '"' => quoted = !quoted,
        '\\' => at += 1,
        ',' => values += @intFromBool(!quoted),
        '[', '{' => if (!quoted) {
            values += 1;
            depth += 1;
            deepest = @max(deepest, depth);
        },
        ']', '}' => if (!quoted) {
            depth -|= 1;
        },
        else => {},
    };
    return .{ .values = values, .depth = deepest };
}

/// Whether a double keeps every digit of the number `spelled`: any decimal of
/// fifteen significant digits survives the round trip.
pub fn fitsDouble(spelled: []const u8) bool {
    var significant: usize = 0;
    var zeros: usize = 0;
    for (spelled) |byte| {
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

/// The double a number spells, where one keeps all of it. None does beyond a
/// double's range, where it would read as infinity or zero.
pub fn double(spelled: []const u8) ?f64 {
    if (!fitsDouble(spelled)) return null;
    const held = std.fmt.parseFloat(f64, spelled) catch return null;
    if (!std.math.isFinite(held)) return null;
    if (held == 0) for (spelled) |byte| switch (byte) {
        '1'...'9' => return null,
        'e', 'E' => break,
        else => {},
    };
    return held;
}

/// The number `spelled` as an integer or a double where that holds it, and
/// otherwise as written.
pub fn number(spelled: []const u8) Value {
    if (std.fmt.parseInt(i64, spelled, 10)) |integer| return .{ .integer = integer } else |_| {}
    return if (double(spelled)) |held| .{ .float = held } else .{ .number_string = spelled };
}

/// Several times sooner than `std.json`: large results spend most of the
/// server's time here.
const Parser = struct {
    arena: Allocator,
    /// A copy, which the document's strings point into.
    text: []u8,
    at: usize = 0,
    reading: Reading,

    /// The lists and objects being read, the outermost first. They are not kept
    /// on the stack, of which a C caller's thread may have little.
    open: std.ArrayListUnmanaged(Open) = .empty,

    const Open = struct {
        holds: union(enum) { object: std.json.ObjectMap, array: std.json.Array },
        /// Where an object keeps the value that is read next.
        slot: *Value = undefined,
        /// How many keys the object before had in here: the rows of a result have
        /// the same keys, so each map is allocated once.
        keys: usize = 0,
    };

    fn value(self: *Parser) Error!Value {
        while (true) {
            self.space();
            var whole: Value = switch (self.peek()) {
                '{', '[' => try self.begin() orelse continue,
                '"' => .{ .string = try self.string() },
                't' => try self.literal("true", .{ .bool = true }),
                'f' => try self.literal("false", .{ .bool = false }),
                'n' => try self.literal("null", .null),
                '-', '0'...'9' => try self.number(),
                else => return error.SyntaxError,
            };
            // It goes into what is open, and closes what it is the last of.
            while (self.open.items.len != 0) {
                const around = &self.open.items[self.open.items.len - 1];
                switch (around.holds) {
                    .object => around.slot.* = whole,
                    .array => |*items| try items.append(whole),
                }
                self.space();
                const next = self.peek();
                self.at += 1;
                if (next == ',') {
                    if (around.holds == .object) try self.key(around);
                    break;
                }
                switch (around.holds) {
                    .object => |map| {
                        if (next != '}') return error.SyntaxError;
                        whole = .{ .object = map };
                        self.open.items.len -= 1;
                        if (self.open.items.len != 0) self.open.items[self.open.items.len - 1].keys = map.count();
                    },
                    .array => |items| {
                        if (next != ']') return error.SyntaxError;
                        whole = .{ .array = items };
                        self.open.items.len -= 1;
                    },
                }
            } else return whole;
        }
    }

    /// Opens a list or an object, unless it is read at once: an empty one, or one
    /// nested too deep for the tree.
    fn begin(self: *Parser) Error!?Value {
        if (self.open.items.len == max_depth) return try self.unread();
        const is_list = self.peek() == '[';
        self.at += 1;
        self.space();
        if (self.peek() == @as(u8, if (is_list) ']' else '}')) {
            self.at += 1;
            return if (is_list) .{ .array = .init(self.arena) } else .{ .object = .empty };
        }
        const keys = if (self.open.items.len == 0) 0 else self.open.items[self.open.items.len - 1].keys;
        const opened = try self.open.addOne(self.arena);
        opened.* = .{ .holds = if (is_list) .{ .array = .init(self.arena) } else .{ .object = .empty } };
        if (is_list) return null;
        // Exactly: the usual growth would leave room for as many again. A large
        // map gains little by it.
        if (keys > 0 and keys <= 8) try opened.holds.object.entries.setCapacity(self.arena, keys);
        try self.key(opened);
        return null;
    }

    /// Reads a key of `object`. The map does not move until the next one.
    fn key(self: *Parser, object: *Open) Error!void {
        self.space();
        if (self.peek() != '"') return error.SyntaxError;
        const entry = try object.holds.object.getOrPut(self.arena, try self.string());
        if (entry.found_existing and self.reading.repeated == .refused) return error.DuplicateField;
        self.space();
        if (self.peek() != ':') return error.SyntaxError;
        self.at += 1;
        object.slot = entry.value_ptr;
    }

    /// A list or an object nested too deep for the tree, as its text without
    /// white space. The scanner that looks it over keeps its stack on the heap.
    fn unread(self: *Parser) Error!Value {
        const start = self.at;
        var scanner: std.json.Scanner = .initCompleteInput(self.arena, self.text[start..]);
        scanner.skipValue() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.SyntaxError;
        self.at += scanner.cursor;
        var end = start;
        var quoted = false;
        var from = start;
        while (from < self.at) : (from += 1) {
            const byte = self.text[from];
            if (!quoted and std.ascii.isWhitespace(byte)) continue;
            self.text[end] = byte;
            end += 1;
            if (byte == '"') quoted = !quoted;
            if (byte == '\\') {
                from += 1;
                self.text[end] = self.text[from];
                end += 1;
            }
        }
        return .{ .number_string = self.text[start..end] };
    }

    fn string(self: *Parser) Error![]const u8 {
        const start = self.at + 1;
        var end = start;
        while (end < self.text.len) : (end += 1) switch (self.text[end]) {
            '"' => {
                self.at = end + 1;
                return self.text[start..end];
            },
            '\\' => return self.escaped(end),
            0...0x1f => return error.SyntaxError,
            else => {},
        };
        return error.SyntaxError;
    }

    /// A string with an escape at `from`: found here, read by `std.json`.
    fn escaped(self: *Parser, from: usize) Error![]const u8 {
        const start = self.at;
        var end = from;
        while (end < self.text.len and self.text[end] != '"') end += if (self.text[end] == '\\') 2 else 1;
        if (end >= self.text.len) return error.SyntaxError;
        self.at = end + 1;
        return std.json.parseFromSliceLeaky([]const u8, self.arena, self.text[start..self.at], .{ .allocate = .alloc_always }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.SyntaxError;
    }

    fn number(self: *Parser) Error!Value {
        const start = self.at;
        if (self.peek() == '-') self.at += 1;
        const whole = self.at;
        const length = self.digits();
        if (length == 0 or (length > 1 and self.text[whole] == '0')) return error.SyntaxError;
        if (self.peek() == '.') {
            self.at += 1;
            if (self.digits() == 0) return error.SyntaxError;
        }
        if (self.peek() == 'e' or self.peek() == 'E') {
            self.at += 1;
            if (self.peek() == '+' or self.peek() == '-') self.at += 1;
            if (self.digits() == 0) return error.SyntaxError;
        }
        const spelled = self.text[start..self.at];
        return if (self.reading.numbers == .held) module.number(spelled) else .{ .number_string = spelled };
    }

    fn digits(self: *Parser) usize {
        const start = self.at;
        while (std.ascii.isDigit(self.peek())) self.at += 1;
        return self.at - start;
    }

    fn literal(self: *Parser, word: []const u8, parsed: Value) Error!Value {
        if (!std.mem.startsWith(u8, self.text[self.at..], word)) return error.SyntaxError;
        self.at += word.len;
        return parsed;
    }

    /// The next byte, or one no document has there.
    fn peek(self: *const Parser) u8 {
        return if (self.at < self.text.len) self.text[self.at] else 0;
    }

    fn space(self: *Parser) void {
        while (true) switch (self.peek()) {
            ' ', '\n', '\r', '\t' => self.at += 1,
            else => return,
        };
    }
};

const module = @This();

pub const Layout = struct {
    /// The spaces before each level's entries, each on a line of its own. None
    /// leaves out all white space.
    indent: usize = 0,
    /// Whether a struct's field that is null is written.
    nulls: bool = true,
};

/// `value` as JSON, as `std.json.Stringify` writes it but however deep.
pub fn text(allocator: Allocator, value: anytype) Allocator.Error![]u8 {
    return textAs(allocator, value, .{});
}

pub fn textAs(allocator: Allocator, value: anytype, layout: Layout) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    write(&out.writer, value, layout) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn write(out: *std.Io.Writer, value: anytype, layout: Layout) std.Io.Writer.Error!void {
    var writer: Writer = .{ .out = out, .layout = layout };
    try writer.write(value);
}

/// Has the methods of `std.json.Stringify` that a type's own `jsonStringify` calls.
pub const Writer = struct {
    out: *std.Io.Writer,
    layout: Layout = .{},
    level: usize = 0,
    /// What stands before the next entry.
    before: enum { nothing, bracket, entry } = .nothing,

    const Failure = std.Io.Writer.Error;

    pub fn beginObject(self: *Writer) Failure!void {
        try self.open('{');
    }

    pub fn endObject(self: *Writer) Failure!void {
        try self.close('}');
    }

    pub fn beginArray(self: *Writer) Failure!void {
        try self.open('[');
    }

    pub fn endArray(self: *Writer) Failure!void {
        try self.close(']');
    }

    pub fn objectField(self: *Writer, key: []const u8) Failure!void {
        try self.entry();
        try quote(self.out, key);
        try self.out.writeAll(if (self.layout.indent == 0) ":" else ": ");
        self.before = .nothing;
    }

    /// Any value whose type says how it reads as JSON.
    pub fn write(self: *Writer, value: anytype) Failure!void {
        const T = @TypeOf(value);
        if (T == Value) return self.tree(value);
        if (comptime switch (@typeInfo(T)) {
            .@"struct", .@"union", .@"enum" => std.meta.hasFn(T, "jsonStringify"),
            else => false,
        }) return value.jsonStringify(self);
        switch (@typeInfo(T)) {
            .null => try self.word("null"),
            .bool => try self.word(if (value) "true" else "false"),
            .int, .comptime_int => {
                try self.entry();
                try self.out.print("{}", .{value});
            },
            .float, .comptime_float => {
                try self.entry();
                try self.out.print("{}", .{@as(f64, value)});
            },
            .enum_literal => try self.string(@tagName(value)),
            .@"enum" => if (std.enums.tagName(T, value)) |name| try self.string(name) else try self.write(@backingInt(value)),
            .optional => if (value) |held| try self.write(held) else try self.word("null"),
            .@"union" => {
                try self.beginObject();
                switch (value) {
                    inline else => |held, tag| {
                        try self.objectField(@tagName(tag));
                        if (@TypeOf(held) == void) {
                            try self.beginObject();
                            try self.endObject();
                        } else try self.write(held);
                    },
                }
                try self.endObject();
            },
            .@"struct" => |of| {
                try if (of.is_tuple) self.beginArray() else self.beginObject();
                inline for (of.field_names) |name| {
                    const field = @field(value, name);
                    if (of.is_tuple) {
                        try self.write(field);
                    } else if (@typeInfo(@TypeOf(field)) != .optional or self.layout.nulls or field != null) {
                        try self.objectField(name);
                        try self.write(field);
                    }
                }
                try if (of.is_tuple) self.endArray() else self.endObject();
            },
            .pointer => |to| if (to.size == .one and @typeInfo(to.child) != .array) {
                try self.write(value.*);
            } else {
                const items: []const std.meta.Elem(T) = value;
                // Bytes that are no text are numbers.
                if (std.meta.Elem(T) == u8 and std.unicode.utf8ValidateSlice(items)) return self.string(items);
                try self.beginArray();
                for (items) |item| try self.write(item);
                try self.endArray();
            },
            .array => try self.write(@as([]const std.meta.Elem(T), &value)),
            else => @compileError("no JSON for " ++ @typeName(T)),
        }
    }

    fn tree(self: *Writer, value: Value) Failure!void {
        switch (value) {
            .null => try self.word("null"),
            .number_string => |spelled| try self.word(spelled),
            .array => |list| {
                try self.beginArray();
                for (list.items) |item| try self.tree(item);
                try self.endArray();
            },
            .object => |object| {
                try self.beginObject();
                for (object.keys(), object.values()) |key, item| {
                    try self.objectField(key);
                    try self.tree(item);
                }
                try self.endObject();
            },
            inline else => |held| try self.write(held),
        }
    }

    fn string(self: *Writer, held: []const u8) Failure!void {
        try self.entry();
        try quote(self.out, held);
    }

    fn word(self: *Writer, held: []const u8) Failure!void {
        try self.entry();
        try self.out.writeAll(held);
    }

    fn open(self: *Writer, bracket: u8) Failure!void {
        try self.entry();
        try self.out.writeByte(bracket);
        self.level += 1;
        self.before = .bracket;
    }

    fn close(self: *Writer, bracket: u8) Failure!void {
        self.level -= 1;
        if (self.before == .entry) try self.line();
        try self.out.writeByte(bracket);
        self.before = .entry;
    }

    /// What parts the next entry from the one before it.
    fn entry(self: *Writer) Failure!void {
        if (self.before == .entry) try self.out.writeByte(',');
        if (self.before != .nothing) try self.line();
        self.before = .entry;
    }

    fn line(self: *Writer) Failure!void {
        if (self.layout.indent == 0) return;
        try self.out.writeByte('\n');
        try self.out.splatByteAll(' ', self.level * self.layout.indent);
    }
};

/// Writes `held` as a JSON string.
pub fn quote(out: *std.Io.Writer, held: []const u8) std.Io.Writer.Error!void {
    try std.json.Stringify.encodeJsonString(held, .{}, out);
}

test "fitsDouble counts significant digits" {
    for ([_][]const u8{ "0.1", "-12.5", "100000000000000000000", "0.00000000000000000000001", "1.5e300" }) |spelled| {
        try std.testing.expect(fitsDouble(spelled));
    }
    for ([_][]const u8{ "12345678901234567890.123456789", "1.00000000000000000001" }) |spelled| {
        try std.testing.expect(!fitsDouble(spelled));
    }
}

test "parse keeps digits a double would drop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "{\"a\":1.5,\"b\":7,\"c\":[1.00000000000000000001]}";
    const value = try parse(a, source);
    try std.testing.expectEqualStrings(source, try text(a, value));
    try std.testing.expect(value.object.get("a").? == .float);
    try std.testing.expect(value.object.get("b").? == .integer);
    // Asked to, it leaves every number as it was written.
    const written = "[1.50,1e2,-0,7]";
    try std.testing.expectEqualStrings(written, try text(a, try read(a, written, .{ .numbers = .text })));
    try std.testing.expectEqualStrings("[1.5,100,0,7]", try text(a, try parse(a, written)));
}

test "a number beyond a double's range stays as written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "1e999", "-1e999", "1e-999", "1" ++ &@as([400]u8, @splat('0')) }) |spelled| {
        try std.testing.expectEqualStrings(spelled, try text(a, try parse(a, spelled)));
    }
    try std.testing.expectEqual(0, (try parse(a, "0.0e5")).float);
}

fn expectSame(expected: Value, found: Value) !void {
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

/// Reads `source` here and with `std.json`, which must take and refuse the same,
/// and writes it with both. Answers whether they took it. Of two mistakes in one
/// document, each may name another.
fn compare(source: []const u8, repeated: @FieldType(Reading, "repeated")) !bool {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const expected = std.json.parseFromSliceLeaky(Value, a, source, .{
        .parse_numbers = false,
        .duplicate_field_behavior = if (repeated == .refused) .@"error" else .use_last,
    }) catch {
        try std.testing.expect(std.meta.isError(read(a, source, .{ .repeated = repeated })));
        return false;
    };
    const found = try read(a, source, .{ .repeated = repeated, .numbers = .text });
    try expectSame(expected, found);
    for ([_]Layout{ .{}, .{ .indent = 1 }, .{ .indent = 2 } }, [_]std.json.Stringify.Options{ .{}, .{ .whitespace = .indent_1 }, .{ .whitespace = .indent_2 } }) |ours, theirs|
        try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, expected, theirs), try textAs(a, found, ours));
    return true;
}

test "every document reads and writes as with the standard library" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        \\{"rows":[{"id":1,"n":-0,"t":"é\u00e9\n\"\\","j":{}},{"id":2,"n":1.50,"t":"","j":[]}],"aggregates":{"count":2}}
        ,
        " [ 1e3 , -12.5E-2 , 9223372036854775807 , 9223372036854775808 , 0.1234567890123456789 , true , false , null ] ",
        \\"\ud83d\ude00"
        ,
        "0",
        &(@as([65]u8, @splat('[')) ++ @as([65]u8, @splat(']'))),
    }) |source| try std.testing.expect(try compare(source, .refused));
    for ([_][]const u8{
        "",         " ",      "{",     "[1,]",  "{\"a\":1,}", "{\"a\"}", "01",            "-",      "1.",      "1e",
        "+1",       ".5",     "tru",   "nullx", "[1 2]",      "1 1",     "\"a",           "\"\n\"", "\"\\x\"", "\"\\ud800\"",
        "\"\xff\"", "[\x00]", "{a:1}", "[1}",   "{1:1}",      "[,1]",    "\xef\xbb\xbf1", "\"\\\"", "[]]",     "{,}",
    }) |source| {
        try std.testing.expect(!try compare(source, .refused));
        try std.testing.expectError(error.SyntaxError, parse(arena.allocator(), source));
    }
}

test "a key stored twice is refused from a client and read from the database" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "[{\"j\":{\"a\":1,\"b\":3,\"a\":2}},{\"j\":1.5}]";
    try std.testing.expect(!try compare(source, .refused));
    try std.testing.expect(try compare(source, .last));
    try std.testing.expectError(error.DuplicateField, parse(a, source));
    try std.testing.expectEqualStrings("[{\"j\":{\"a\":2,\"b\":3}},{\"j\":1.5}]", try text(a, try parseStored(a, source)));
}

test "rows of any width find every key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source: std.Io.Writer.Allocating = .init(a);
    // Each width after itself, after a narrower one and after a wider one.
    try source.writer.writeByte('[');
    for ([_]usize{ 1, 1, 2, 4, 4, 5, 5, 8, 8, 9, 9, 20, 20, 3, 8, 4, 0, 5 }, 0..) |width, row| {
        if (row > 0) try source.writer.writeByte(',');
        try source.writer.writeByte('{');
        for (0..width) |i| try source.writer.print("{s}\"k{d}\":{d}", .{ if (i > 0) "," else "", i, i });
        try source.writer.writeByte('}');
    }
    try source.writer.writeByte(']');
    try std.testing.expect(try compare(source.written(), .refused));
    const rows = (try parse(a, source.written())).array.items;
    for (rows) |*row| {
        for (0..row.object.count()) |i| {
            const key = try std.fmt.allocPrint(a, "k{d}", .{i});
            try std.testing.expectEqual(@as(i64, @intCast(i)), row.object.get(key).?.integer);
        }
        try row.object.put(a, "more", .null);
        try std.testing.expect(row.object.contains("more"));
    }
}

test "a document of any depth is read and written again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two levels a time, with what white space, quotes and brackets in a string may do.
    const opening = " { \"a b\" : [ \"]} \\\" \\\\\" ,\n";
    const compact = "{\"a b\":[\"]} \\\" \\\\\",";
    for ([_]usize{ 1, max_depth / 2 - 1, max_depth / 2, max_depth / 2 + 1, 3000, 50_000 }) |pairs| {
        var source: std.ArrayListUnmanaged(u8) = .empty;
        var expected: std.ArrayListUnmanaged(u8) = .empty;
        for (0..pairs) |_| try source.appendSlice(a, opening);
        for (0..pairs) |_| try expected.appendSlice(a, compact);
        try source.appendSlice(a, "1.5");
        try expected.appendSlice(a, "1.5");
        for (0..pairs) |_| try source.appendSlice(a, " ] }\t");
        for (0..pairs) |_| try expected.appendSlice(a, "]}");
        try std.testing.expectEqual(2 * pairs, measure(source.items).depth);
        var value = try parse(a, source.items);
        try std.testing.expectEqualStrings(expected.items, try text(a, value));
        // The tree itself ends where it may be walked no further.
        var depth: usize = 0;
        while (value == .object or value == .array) : (depth += 1) value = if (value == .object) value.object.values()[0] else value.array.items[1];
        try std.testing.expectEqual(@min(2 * pairs, max_depth), depth);
        // A mistake down there is one all the same.
        source.items[std.mem.findScalar(u8, source.items, '1').?] = '?';
        try std.testing.expectError(error.SyntaxError, parse(a, source.items));
    }
}

test "a tree deeper than any that is read is written whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var value: Value = .null;
    for (0..2 * max_depth) |_| {
        var list: std.json.Array = .init(a);
        try list.append(value);
        value = .{ .array = list };
    }
    const depth = 2 * max_depth;
    try std.testing.expectEqualStrings(&(@as([depth]u8, @splat('[')) ++ "null".* ++ @as([depth]u8, @splat(']'))), try text(a, value));
}

test "values of any type are written as with the standard library" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Kind = enum { plain, fancy };
    const Part = union(enum) { none, held: []const u8, nested: struct { a: ?u8 } };
    var map: std.json.ArrayHashMap([]const u8) = .{};
    try map.map.put(a, "x-key", "v\"\n\x01é");
    try map.map.put(a, "other", "");
    const value = .{
        .name = "a \\ b",
        .bytes = @as([]const u8, "\xff\x00"),
        .none = @as(?u32, null),
        .some = @as(?u32, 7),
        .empty = .{ .list = &[_]u32{}, .object = Value{ .object = .empty } },
        .numbers = .{ -1, 1.5, @as(f64, 1e300), @as(f32, 0.1), std.math.maxInt(u64), true },
        .kinds = [_]Kind{ .plain, .fancy },
        .status = [_]std.http.Status{ .ok, @fromBackingInt(599) },
        .parts = &[_]Part{ .none, .{ .held = "h" }, .{ .nested = .{ .a = null } } },
        .map = map,
        .pointer = &Part{ .held = "p" },
        .digest = @as([4]u8, "abcd".*),
        .literal = .word,
        .tree = try parse(a, "{\"a\":[1,{\"b\":null}],\"c\":[]}"),
    };
    for ([_]Layout{ .{}, .{ .indent = 1 }, .{ .nulls = false }, .{ .indent = 2, .nulls = false } }, [_]std.json.Stringify.Options{
        .{}, .{ .whitespace = .indent_1 }, .{ .emit_null_optional_fields = false }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false },
    }) |ours, theirs| try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, value, theirs), try textAs(a, value, ours));
}

test "values are counted outside strings, side by side or inside" {
    try std.testing.expectEqual(4, measure("{\"a\": [1, 2, 3]}").values);
    try std.testing.expectEqual(2, measure("{\"a\": [1, 2, 3]}").depth);
    try std.testing.expectEqual(0, measure("\"\\\"[[,\\\\\"").values);
    try std.testing.expectEqual(1, measure("[][][]").depth);
    try std.testing.expectEqual(1, measure("]]][").depth);
}

test "fuzz: every document reads and writes as with the standard library" {
    try std.testing.fuzz({}, fuzz, .{ .corpus = &.{
        \\{"rows":[{"id":1,"n":-1.5e3,"t":"\u00e9\\","j":{"k":[true,false,null]}}]}
    } });
}

fn fuzz(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [512]u8 = undefined;
    const source = buffer[0..smith.slice(&buffer)];
    _ = try compare(source, .refused);
    _ = try compare(source, .last);
}
