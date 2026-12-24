//! Turns the text PostgreSQL answered for one root field into the text a
//! client is sent, in one pass and without a tree between them: on large
//! results the tree was most of the server's work.
//!
//! What it writes is what `envelope.reshapeRootField` and `std.json` would.
//! Whatever is not ordinary, a mistake included, it leaves to them by
//! answering null, so it need not know every rule, only never write what it
//! is not sure of.
const std = @import("std");
const schema = @import("schema");
const ndc_ir = @import("ndc_ir");
const ast = @import("graphql_parser");

const Error = std.mem.Allocator.Error || error{Unusual};

/// What is written for one row set.
pub const Plan = struct {
    fields: []const Field,
    /// Its rows, or its only one.
    many: bool,

    const Field = struct {
        /// The key in quotes.
        key: []const u8,
        value: union(enum) {
            stored,
            /// Not in the row: the type's name, in quotes.
            typename: []const u8,
            rows: Plan,
        },
    };
};

/// Null for a field this does not write: one with an aggregate in it.
pub fn plan(a: std.mem.Allocator, model: *const schema.SchemaModel, field: ast.Field) std.mem.Allocator.Error!?Plan {
    if (model.functionRoot(field.name)) |found| {
        if (found.aggregate) return null;
        return rowSet(a, model, found.function.collection, field.selection_set, found.function.returns_set);
    }
    if (schema.aggregateCollection(model, field.name) != null) return null;
    if (schema.primaryKeyCollection(model, field.name)) |name| return rowSet(a, model, name, field.selection_set, false);
    return rowSet(a, model, field.name, field.selection_set, true);
}

fn rowSet(a: std.mem.Allocator, model: *const schema.SchemaModel, collection: []const u8, selections: []const ast.Field, many: bool) std.mem.Allocator.Error!?Plan {
    const fields = try a.alloc(Plan.Field, selections.len);
    for (selections, fields) |selection, *out| {
        out.* = .{ .key = try std.json.Stringify.valueAlloc(a, selection.responseKey(), .{}), .value = .stored };
        if (std.mem.eql(u8, selection.name, "__typename")) {
            out.value = .{ .typename = try std.json.Stringify.valueAlloc(a, collection, .{}) };
        } else if (selection.hasSelection()) {
            out.value = .{ .rows = try nested(a, model, collection, selection) orelse return null };
        }
    }
    return .{ .fields = fields, .many = many };
}

fn nested(a: std.mem.Allocator, model: *const schema.SchemaModel, collection: []const u8, field: ast.Field) std.mem.Allocator.Error!?Plan {
    if (model.collections.get(collection)) |found| if (found.computedField(field.name)) |computed|
        return rowSet(a, model, computed.rows orelse return null, field.selection_set, true);
    const relationships = model.relationships.get(collection) orelse return null;
    const relationship = relationships.get(field.name) orelse return null;
    return rowSet(a, model, relationship.target_collection, field.selection_set, relationship.relationship_type == .array);
}

pub const Shaped = struct {
    text: []const u8,
    /// At every level.
    rows: usize,
};

/// `text` is one row set. The answer is allocated in `a`, an arena.
pub fn write(a: std.mem.Allocator, planned: *const Plan, text: []const u8) std.mem.Allocator.Error!?Shaped {
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    var self: Writer = .{ .a = a, .text = text, .out = try .initCapacity(a, text.len) };
    const whole = self.document(planned) catch |err| switch (err) {
        error.Unusual => false,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return if (whole) .{ .text = self.out.items, .rows = self.rows } else null;
}

const Writer = struct {
    /// Recursion stops here; the other way keeps its stack on the heap.
    const max_depth = 64;
    /// Each key of a stored object is looked for among those before it.
    const max_keys = 64;

    a: std.mem.Allocator,
    text: []const u8,
    at: usize = 0,
    out: std.ArrayListUnmanaged(u8),
    rows: usize = 0,
    /// The keys of the stored objects being written, outermost first.
    keys: std.ArrayListUnmanaged([]const u8) = .empty,

    fn document(self: *Writer, planned: *const Plan) Error!bool {
        try self.rowSetAt(planned, max_depth);
        self.space();
        return self.at == self.text.len;
    }

    fn rowSetAt(self: *Writer, planned: *const Plan, depth: usize) Error!void {
        if (depth == 0) return error.Unusual;
        try self.expect("{");
        try self.expect("\"rows\"");
        try self.expect(":");
        try self.expect("[");
        if (planned.many) try self.out.append(self.a, '[');
        self.space();
        var count: usize = 0;
        if (self.peek() != ']') while (true) {
            if (count > 0) {
                if (!planned.many) return error.Unusual;
                try self.out.append(self.a, ',');
            }
            try self.row(planned, depth - 1);
            count += 1;
            self.space();
            if (self.peek() != ',') break;
            self.at += 1;
        };
        try self.expect("]");
        try self.expect("}");
        self.rows += count;
        if (planned.many) try self.out.append(self.a, ']') else if (count == 0) try self.out.appendSlice(self.a, "null");
    }

    fn row(self: *Writer, planned: *const Plan, depth: usize) Error!void {
        if (depth == 0) return error.Unusual;
        try self.expect("{");
        try self.out.append(self.a, '{');
        var stored: usize = 0;
        for (planned.fields, 0..) |*field, i| {
            if (i > 0) try self.out.append(self.a, ',');
            try self.out.appendSlice(self.a, field.key);
            try self.out.append(self.a, ':');
            if (field.value == .typename) {
                try self.out.appendSlice(self.a, field.value.typename);
                continue;
            }
            if (stored > 0) try self.expect(",");
            stored += 1;
            try self.expect(field.key);
            try self.expect(":");
            switch (field.value) {
                .stored => try self.value(depth - 1),
                .rows => |*inner| try self.rowSetAt(inner, depth - 1),
                .typename => unreachable,
            }
        }
        try self.expect("}");
        try self.out.append(self.a, '}');
    }

    /// Any value, without its white space.
    fn value(self: *Writer, depth: usize) Error!void {
        self.space();
        switch (self.peek()) {
            '"' => _ = try self.string(),
            '-', '0'...'9' => try self.number(),
            't' => try self.literal("true"),
            'f' => try self.literal("false"),
            'n' => try self.literal("null"),
            '{' => try self.object(depth),
            '[' => try self.array(depth),
            else => return error.Unusual,
        }
    }

    fn object(self: *Writer, depth: usize) Error!void {
        if (depth == 0) return error.Unusual;
        self.at += 1;
        try self.out.append(self.a, '{');
        const first = self.keys.items.len;
        defer self.keys.shrinkRetainingCapacity(first);
        self.space();
        if (self.peek() != '}') while (true) {
            self.space();
            if (self.peek() != '"') return error.Unusual;
            const key = try self.string();
            // One key may be spelled in two ways, and the last of two counts.
            if (std.mem.findScalar(u8, key, '\\') != null) return error.Unusual;
            const before = self.keys.items[first..];
            if (before.len == max_keys) return error.Unusual;
            for (before) |other| if (std.mem.eql(u8, other, key)) return error.Unusual;
            try self.keys.append(self.a, key);
            try self.expect(":");
            try self.out.append(self.a, ':');
            try self.value(depth - 1);
            self.space();
            if (self.peek() != ',') break;
            self.at += 1;
            try self.out.append(self.a, ',');
        };
        try self.expect("}");
        try self.out.append(self.a, '}');
    }

    fn array(self: *Writer, depth: usize) Error!void {
        if (depth == 0) return error.Unusual;
        self.at += 1;
        try self.out.append(self.a, '[');
        self.space();
        if (self.peek() != ']') while (true) {
            try self.value(depth - 1);
            self.space();
            if (self.peek() != ',') break;
            self.at += 1;
            try self.out.append(self.a, ',');
        };
        try self.expect("]");
        try self.out.append(self.a, ']');
    }

    /// Copied as it stands, so an escape must be the one `std.json` would write.
    /// Returns what is between the quotes.
    fn string(self: *Writer) Error![]const u8 {
        const start = self.at;
        var end = start + 1;
        while (end < self.text.len) : (end += 1) switch (self.text[end]) {
            '"' => {
                self.at = end + 1;
                try self.out.appendSlice(self.a, self.text[start..self.at]);
                return self.text[start + 1 .. end];
            },
            '\\' => {
                end += 1;
                if (end == self.text.len) return error.Unusual;
                switch (self.text[end]) {
                    '"', '\\', 'b', 'f', 'n', 'r', 't' => {},
                    'u' => {
                        if (!control(self.text[end + 1 ..])) return error.Unusual;
                        end += 4;
                    },
                    else => return error.Unusual,
                }
            },
            0...0x1f => return error.Unusual,
            else => {},
        };
        return error.Unusual;
    }

    /// Four digits for a control character that has no escape of its own.
    fn control(hex: []const u8) bool {
        if (hex.len < 4 or hex[0] != '0' or hex[1] != '0') return false;
        return switch (hex[2]) {
            '0' => switch (hex[3]) {
                '0'...'7', 'b', 'e', 'f' => true,
                else => false,
            },
            '1' => switch (hex[3]) {
                '0'...'9', 'a'...'f' => true,
                else => false,
            },
            else => false,
        };
    }

    fn number(self: *Writer) Error!void {
        const start = self.at;
        if (self.peek() == '-') self.at += 1;
        const whole = self.at;
        const length = self.digits();
        if (length == 0 or (length > 1 and self.text[whole] == '0')) return error.Unusual;
        var plain = length <= 18 and !(whole > start and self.text[whole] == '0');
        if (self.peek() == '.') {
            plain = false;
            self.at += 1;
            if (self.digits() == 0) return error.Unusual;
        }
        if (self.peek() == 'e' or self.peek() == 'E') {
            plain = false;
            self.at += 1;
            if (self.peek() == '+' or self.peek() == '-') self.at += 1;
            if (self.digits() == 0) return error.Unusual;
        }
        const spelled = self.text[start..self.at];
        if (plain) return self.out.appendSlice(self.a, spelled);
        var parsed: std.json.Value = .{ .number_string = spelled };
        ndc_ir.numbers.restore(&parsed);
        if (parsed == .number_string) return self.out.appendSlice(self.a, spelled);
        // Room for any double written out.
        var buffer: [512]u8 = undefined;
        var fixed: std.Io.Writer = .fixed(&buffer);
        std.json.Stringify.value(parsed, .{}, &fixed) catch return error.Unusual;
        try self.out.appendSlice(self.a, fixed.buffered());
    }

    fn digits(self: *Writer) usize {
        const start = self.at;
        while (std.ascii.isDigit(self.peek())) self.at += 1;
        return self.at - start;
    }

    fn literal(self: *Writer, word: []const u8) Error!void {
        try self.expect(word);
        try self.out.appendSlice(self.a, word);
    }

    fn expect(self: *Writer, word: []const u8) Error!void {
        self.space();
        if (!std.mem.startsWith(u8, self.text[self.at..], word)) return error.Unusual;
        self.at += word.len;
    }

    /// The next byte, or one no document has there.
    fn peek(self: *const Writer) u8 {
        return if (self.at < self.text.len) self.text[self.at] else 0;
    }

    fn space(self: *Writer) void {
        while (true) switch (self.peek()) {
            ' ', '\n', '\r', '\t' => self.at += 1,
            else => return,
        };
    }
};

const envelope = @import("envelope.zig");

const Example = struct {
    model: schema.SchemaModel,
    field: ast.Field,
    planned: ?Plan,

    fn init(a: std.mem.Allocator, document: []const u8) !Example {
        const model = try envelope.testSchema(a);
        const field = try envelope.resolvedField(a, document);
        return .{ .model = model, .field = field, .planned = try plan(a, &model, field) };
    }

    /// Whether `text` was written here, and then the same as by the tree.
    fn compare(self: *const Example, a: std.mem.Allocator, text: []const u8) !bool {
        const shaped = try write(a, &self.planned.?, text) orelse return false;
        const stored = try ndc_ir.numbers.parseStored(a, text);
        const tree = try envelope.reshapeRootField(a, &self.model, self.field, stored);
        try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, tree, .{}), shaped.text);
        return true;
    }
};

const nesting = "{ album { __typename album_id t: title artist { name __typename albums: album_by_artist_id { title } } } }";

fn nestingRows(a: std.mem.Allocator, stored: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"rows" : [{{"album_id" : 1, "t" : {s}, "artist" : {{"rows":[{{"name":"A","albums":{{"rows":[{{"title":"x"}},{{"title":null}}]}}}}]}}}}, {{"album_id":2,"t":"","artist":{{"rows":[]}}}}]}}
    , .{stored});
}

test "ordinary rows are written here as the tree writes them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const example: Example = try .init(a, nesting);
    for ([_][]const u8{
        "\"plain\"",
        "\"é \\\" \\\\ \\b\\f\\n\\r\\t \\u0000\\u000b\\u001f \x7f\"",
        "0",
        "-0",
        "-7",
        "999999999999999999",
        "9223372036854775807",
        "-9223372036854775808",
        "9223372036854775808",
        "1.50",
        "-0.0",
        "1e3",
        "1E-7",
        "1e300",
        "1.5e-300",
        "5e-324",
        "1e999",
        "123456789012345678901234567890",
        "0.1234567890123456789",
        "true",
        "false",
        "null",
        "[ ]",
        "{ }",
        "[1 , [2], {\"a\" : [ ]}]",
        "{\"a\":1,\"b\":{\"a\":{\"b\":2}}}",
    }) |stored| {
        const text = try nestingRows(a, stored);
        std.testing.expect(try example.compare(a, text)) catch |err| {
            std.debug.print("{s}\n", .{stored});
            return err;
        };
        try std.testing.expectEqual(@as(usize, 5), (try write(a, &example.planned.?, text)).?.rows);
    }
    try std.testing.expect(try example.compare(a, "{\"rows\":[]}"));
}

test "oddities are left to the tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const example: Example = try .init(a, nesting);
    for ([_][]const u8{
        "\"\\/\"",           "\"\\u00e9\"", "\"\\u0008\"", "\"\\u001F\"", "\"\\u00\"",  "\"\\u\"", "\"\\x\"", "\"\n\"", "\"\xff\"", "01", "1.", "-", "+1", "tru", "",
        "{\"a\":1,\"a\":2}", "{\"\\n\":1}", "[1,]",        "{\"a\"}",     "{\"a\":1,}", "[1 2]",   "[1}",
    }) |stored| {
        std.testing.expect(!try example.compare(a, try nestingRows(a, stored))) catch |err| {
            std.debug.print("{s}\n", .{stored});
            return err;
        };
    }
    for ([_][]const u8{
        "",                                                               "null",                                                  "{}",                                                                        "{\"rows\":null}", "{\"rows\":[]} 1", "{\"rows\":[{}]}", "{\"rows\":[],\"aggregates\":{}}",
        "{\"rows\":[{\"t\":1,\"album_id\":1,\"artist\":{\"rows\":[]}}]}", "{\"rows\":[{\"album_id\":1,\"t\":1,\"artist\":null}]}", "{\"rows\":[{\"album_id\":1,\"t\":1,\"artist\":{\"rows\":[]},\"more\":1}]}",
    }) |text| try std.testing.expect(!try example.compare(a, text));
    // More than one row where one belongs.
    const one: Example = try .init(a, "{ album { artist { name } } }");
    for ([_][]const u8{ "", "{\"name\":\"x\"}", "{\"name\":\"x\"},{\"name\":\"y\"}" }, 0..) |rows, count|
        try std.testing.expectEqual(count < 2, try one.compare(a, try std.fmt.allocPrint(a, "{{\"rows\":[{{\"artist\":{{\"rows\":[{s}]}}}}]}}", .{rows})));
    const aggregated: Example = try .init(a, "{ artist { album_by_artist_id_aggregate { aggregate { count } } } }");
    try std.testing.expect(aggregated.planned == null);
}

test "a document damaged at any byte is never written differently" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = arena.allocator();
    const example: Example = try .init(a, nesting);
    const text = try nestingRows(a, "{\"k\":[1.50,-2,\"a\\n\\u001f\"],\"l\":true}");
    const damaged = try a.dupe(u8, text);
    for (0..text.len) |i| {
        for ("\"\\{}[]:,.-+0179eEutn/ \n\x00k\xc3") |byte| {
            _ = scratch.reset(.retain_capacity);
            damaged[i] = byte;
            _ = try example.compare(scratch.allocator(), damaged);
            _ = try example.compare(scratch.allocator(), try std.mem.concat(scratch.allocator(), u8, &.{ text[0..i], &.{byte}, text[i..] }));
        }
        damaged[i] = text[i];
        _ = try example.compare(scratch.allocator(), try std.mem.concat(scratch.allocator(), u8, &.{ text[0..i], text[i + 1 ..] }));
        _ = try example.compare(scratch.allocator(), text[0..i]);
    }
}

test "fuzz: a stored value is written as the tree writes it" {
    try std.testing.fuzz({}, fuzzStored, .{ .corpus = &.{ "{\"k\":[1.50,-2,\"a\\n\\u001f\"],\"l\":true}", "\"\\u000b\"", "-12.5E-2" } });
}

fn fuzzStored(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buffer: [512]u8 = undefined;
    const example: Example = try .init(a, "{ album { title } }");
    _ = try example.compare(a, try std.fmt.allocPrint(a, "{{\"rows\":[{{\"title\":{s}}}]}}", .{buffer[0..smith.slice(&buffer)]}));
}
