//! The YAML that Hasura's CLI writes, parsed strictly: block and flow
//! collections, quoted, plain and block scalars. Anchors, aliases, other tags,
//! several documents and scalars that YAML versions read differently are
//! errors, never guesses.

const std = @import("std");
const json = @import("json");
const Value = std.json.Value;

pub const Error = std.mem.Allocator.Error || error{InvalidYaml};

const max_depth = 64;

const Line = struct { indent: usize, text: []const u8, number: usize };

const Parser = struct {
    arena: std.mem.Allocator,
    lines: []Line,
    next: usize = 0,
    /// Where the last error was.
    line: usize = 0,
    reason: []const u8 = "",

    fn fail(self: *Parser, number: usize, reason: []const u8) Error {
        self.line = number;
        self.reason = reason;
        return error.InvalidYaml;
    }

    /// The next line that is not blank or a comment.
    fn peek(self: *Parser) ?*Line {
        while (self.next < self.lines.len) : (self.next += 1) {
            const line = &self.lines[self.next];
            if (line.text.len == 0 or line.text[0] == '#') continue;
            return line;
        }
        return null;
    }

    fn node(self: *Parser, depth: usize) Error!Value {
        const line = self.peek() orelse return .null;
        if (depth >= max_depth) return self.fail(line.number, "nested too deeply");
        if (isItem(line.text)) return self.sequence(line.indent, depth);
        if (keyEnd(line.text) != null) return self.mapping(line.indent, depth);
        self.next += 1;
        return self.inlineValue(line.text, line.indent, line.number, depth);
    }

    fn sequence(self: *Parser, indent: usize, depth: usize) Error!Value {
        var items = std.json.Array.init(self.arena);
        while (self.peek()) |line| {
            if (line.indent != indent or !isItem(line.text)) {
                if (line.indent > indent) return self.fail(line.number, "unexpected indentation");
                break;
            }
            const rest = std.mem.trimStart(u8, line.text[1..], " ");
            if (rest.len == 0 or rest[0] == '#') {
                self.next += 1;
                const child = self.peek();
                try items.append(if (child != null and child.?.indent > indent) try self.node(depth + 1) else .null);
            } else {
                // The item starts on this line: read it as a line of its own.
                line.indent += line.text.len - rest.len;
                line.text = rest;
                try items.append(try self.node(depth + 1));
            }
        }
        return .{ .array = items };
    }

    fn mapping(self: *Parser, indent: usize, depth: usize) Error!Value {
        var object: std.json.ObjectMap = .empty;
        while (self.peek()) |line| {
            if (line.indent != indent) {
                if (line.indent > indent) return self.fail(line.number, "unexpected indentation");
                break;
            }
            if (isItem(line.text)) break;
            const end = keyEnd(line.text) orelse return self.fail(line.number, "expected a key");
            const raw = std.mem.trimEnd(u8, line.text[0..end], " ");
            const key = if (raw.len > 0 and (raw[0] == '"' or raw[0] == '\'')) blk: {
                var position: usize = 0;
                const text = try self.quoted(raw, &position, line.number);
                if (position != raw.len) return self.fail(line.number, "text after a quoted key");
                break :blk text;
            } else raw;
            if (key.len == 0 or std.mem.indexOfScalar(u8, "&*!?{[|>%@`", key[0]) != null or std.mem.eql(u8, key, "<<"))
                return self.fail(line.number, "unsupported key");

            const rest = std.mem.trimStart(u8, line.text[end + 1 ..], " ");
            self.next += 1;
            const value: Value = if (rest.len == 0 or rest[0] == '#') blk: {
                const child = self.peek() orelse break :blk .null;
                if (child.indent > indent) break :blk try self.node(depth + 1);
                if (child.indent == indent and isItem(child.text)) break :blk try self.sequence(indent, depth + 1);
                break :blk .null;
            } else try self.inlineValue(rest, indent, line.number, depth + 1);

            const entry = try object.getOrPut(self.arena, key);
            if (entry.found_existing) return self.fail(line.number, "duplicate key");
            entry.value_ptr.* = value;
        }
        return .{ .object = object };
    }

    /// A value that begins on its key's or item's line and may continue on
    /// lines indented further than `indent`.
    fn inlineValue(self: *Parser, first: []const u8, indent: usize, number: usize, depth: usize) Error!Value {
        switch (first[0]) {
            '|', '>' => return .{ .string = try self.blockScalar(first, indent, number) },
            '"', '\'', '{', '[' => {
                var text = first;
                while (!closed(text)) {
                    const line = self.peek() orelse return self.fail(number, "unterminated value");
                    if (line.indent <= indent) return self.fail(line.number, "unterminated value");
                    text = try std.mem.concat(self.arena, u8, &.{ text, " ", line.text });
                    self.next += 1;
                }
                var position: usize = 0;
                const value = try self.flow(text, &position, number, depth);
                const tail = std.mem.trimStart(u8, text[position..], " ");
                if (tail.len != 0 and tail[0] != '#') return self.fail(number, "text after a value");
                return value;
            },
            else => {
                var text = withoutComment(first);
                while (self.peek()) |line| {
                    if (line.indent <= indent) break;
                    if (isItem(line.text) or keyEnd(line.text) != null) return self.fail(line.number, "unexpected indentation");
                    text = try std.mem.concat(self.arena, u8, &.{ text, " ", withoutComment(line.text) });
                    self.next += 1;
                }
                return self.plain(text, number);
            },
        }
    }

    fn blockScalar(self: *Parser, header: []const u8, indent: usize, number: usize) Error![]const u8 {
        const style = header[0];
        const chomp = std.mem.trimEnd(u8, withoutComment(header[1..]), " ");
        const strip = std.mem.eql(u8, chomp, "-");
        if (!strip and chomp.len != 0) return self.fail(number, "unsupported block scalar header");
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var content: ?usize = null;
        var blank: usize = 0;
        while (self.next < self.lines.len) : (self.next += 1) {
            const line = self.lines[self.next];
            if (line.text.len == 0) {
                blank += 1;
                continue;
            }
            if (line.indent <= indent) break;
            const base = content orelse line.indent;
            content = base;
            if (line.indent < base) return self.fail(line.number, "block scalar indentation");
            if (out.items.len != 0) {
                if (style == '|' or blank == 0) try out.append(self.arena, if (style == '|') '\n' else ' ');
            }
            try out.appendNTimes(self.arena, '\n', blank);
            blank = 0;
            try out.appendNTimes(self.arena, ' ', line.indent - base);
            try out.appendSlice(self.arena, line.text);
        }
        if (!strip and out.items.len != 0) try out.append(self.arena, '\n');
        return out.items;
    }

    fn flow(self: *Parser, text: []const u8, position: *usize, number: usize, depth: usize) Error!Value {
        if (depth >= max_depth) return self.fail(number, "nested too deeply");
        skipSpaces(text, position);
        if (position.* >= text.len) return self.fail(number, "missing value");
        switch (text[position.*]) {
            '"', '\'' => return .{ .string = try self.quoted(text, position, number) },
            '[' => {
                position.* += 1;
                var items = std.json.Array.init(self.arena);
                while (true) {
                    skipSpaces(text, position);
                    if (take(text, position, ']')) return .{ .array = items };
                    try items.append(try self.flow(text, position, number, depth + 1));
                    skipSpaces(text, position);
                    if (!take(text, position, ',') and (position.* >= text.len or text[position.*] != ']'))
                        return self.fail(number, "expected , or ]");
                }
            },
            '{' => {
                position.* += 1;
                var object: std.json.ObjectMap = .empty;
                while (true) {
                    skipSpaces(text, position);
                    if (take(text, position, '}')) return .{ .object = object };
                    const key = switch (try self.flow(text, position, number, depth + 1)) {
                        .string => |string| string,
                        else => return self.fail(number, "a key must be a string"),
                    };
                    skipSpaces(text, position);
                    if (!take(text, position, ':')) return self.fail(number, "expected :");
                    const value = try self.flow(text, position, number, depth + 1);
                    const entry = try object.getOrPut(self.arena, key);
                    if (entry.found_existing) return self.fail(number, "duplicate key");
                    entry.value_ptr.* = value;
                    skipSpaces(text, position);
                    if (!take(text, position, ',') and (position.* >= text.len or text[position.*] != '}'))
                        return self.fail(number, "expected , or }");
                }
            },
            else => {
                const start = position.*;
                while (position.* < text.len) : (position.* += 1) {
                    const byte = text[position.*];
                    if (byte == ',' or byte == ']' or byte == '}') break;
                    if (byte == ':' and (position.* + 1 >= text.len or text[position.* + 1] == ' ')) break;
                }
                return self.plain(std.mem.trimEnd(u8, text[start..position.*], " "), number);
            },
        }
    }

    fn quoted(self: *Parser, text: []const u8, position: *usize, number: usize) Error![]const u8 {
        const quote = text[position.*];
        position.* += 1;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        while (position.* < text.len) : (position.* += 1) {
            const byte = text[position.*];
            if (byte == quote) {
                if (quote == '\'' and position.* + 1 < text.len and text[position.* + 1] == '\'') {
                    try out.append(self.arena, '\'');
                    position.* += 1;
                    continue;
                }
                position.* += 1;
                return out.items;
            }
            if (byte == '\\' and quote == '"') {
                position.* += 1;
                if (position.* >= text.len) break;
                try out.append(self.arena, switch (text[position.*]) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '"', '\\', '/', ' ' => |same| same,
                    else => return self.fail(number, "unsupported escape"),
                });
                continue;
            }
            try out.append(self.arena, byte);
        }
        return self.fail(number, "unterminated quoted scalar");
    }

    fn plain(self: *Parser, text: []const u8, number: usize) Error!Value {
        if (text.len == 0 or std.mem.eql(u8, text, "~")) return .null;
        if (std.mem.startsWith(u8, text, "!include ")) return .{ .string = text };
        if (std.mem.indexOfScalar(u8, "&*!%@`?,]}", text[0]) != null) return self.fail(number, "unsupported YAML feature");
        if (std.mem.indexOf(u8, text, ": ") != null) return self.fail(number, "unquoted colon");
        for ([_][]const u8{ "null", "Null", "NULL" }) |word| if (std.mem.eql(u8, text, word)) return .null;
        for ([_][]const u8{ "true", "True", "TRUE" }) |word| if (std.mem.eql(u8, text, word)) return .{ .bool = true };
        for ([_][]const u8{ "false", "False", "FALSE" }) |word| if (std.mem.eql(u8, text, word)) return .{ .bool = false };
        // YAML 1.1 reads these as booleans and 1.2 as strings.
        for ([_][]const u8{ "y", "n", "yes", "no", "on", "off" }) |word|
            if (std.ascii.eqlIgnoreCase(text, word)) return self.fail(number, "ambiguous scalar; quote it");
        const digits = if (text[0] == '-' or text[0] == '+') text[1..] else text;
        if (digits.len != 0 and (std.ascii.isDigit(digits[0]) or digits[0] == '.')) {
            if (std.fmt.parseInt(i64, text, 10)) |integer| {
                if (text[0] == '+' or (digits.len > 1 and digits[0] == '0')) return self.fail(number, "ambiguous number; quote it");
                return .{ .integer = integer };
            } else |_| {}
            if (std.mem.indexOfAny(u8, text, "_xXoO:") == null) {
                if (std.fmt.parseFloat(f64, text)) |float| return .{ .float = float } else |_| {}
            }
        }
        return .{ .string = text };
    }
};

fn isItem(text: []const u8) bool {
    return text[0] == '-' and (text.len == 1 or text[1] == ' ');
}

/// The index of the `:` ending a mapping key, if the line has one.
fn keyEnd(text: []const u8) ?usize {
    var index: usize = 0;
    if (text[0] == '"' or text[0] == '\'') {
        index = 1 + (std.mem.indexOfScalar(u8, text[1..], text[0]) orelse return null) + 1;
    } else if (text[0] == '{' or text[0] == '[') return null;
    while (index < text.len) : (index += 1) {
        if (text[index] == '#' and index > 0 and text[index - 1] == ' ') return null;
        if (text[index] == ':' and (index + 1 == text.len or text[index + 1] == ' ')) return index;
    }
    return null;
}

fn withoutComment(text: []const u8) []const u8 {
    const end = std.mem.indexOf(u8, text, " #") orelse text.len;
    return std.mem.trimEnd(u8, text[0..end], " ");
}

/// Whether a quoted or flow value has its closing delimiter.
fn closed(text: []const u8) bool {
    var depth: usize = 0;
    var quote: u8 = 0;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (quote != 0) {
            if (byte == '\\' and quote == '"') {
                index += 1;
            } else if (byte == quote) {
                if (quote == '\'' and index + 1 < text.len and text[index + 1] == '\'') {
                    index += 1;
                    continue;
                }
                quote = 0;
                if (depth == 0) return true;
            }
        } else if (byte == '"' or byte == '\'') {
            quote = byte;
        } else if (byte == '[' or byte == '{') {
            depth += 1;
        } else if (byte == ']' or byte == '}') {
            if (depth <= 1) return true;
            depth -= 1;
        }
    }
    return false;
}

fn skipSpaces(text: []const u8, position: *usize) void {
    while (position.* < text.len and text[position.*] == ' ') position.* += 1;
}

fn take(text: []const u8, position: *usize, byte: u8) bool {
    if (position.* >= text.len or text[position.*] != byte) return false;
    position.* += 1;
    return true;
}

/// Where and why a document was refused.
pub const Diagnostic = struct { line: usize = 0, reason: []const u8 = "" };

/// The result borrows from `text` and `arena`.
pub fn parse(arena: std.mem.Allocator, text: []const u8, diagnostic: ?*Diagnostic) Error!Value {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidYaml;
    var lines: std.ArrayListUnmanaged(Line) = .empty;
    var source = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    var parser: Parser = .{ .arena = arena, .lines = &.{} };
    errdefer if (diagnostic) |out| {
        out.* = .{ .line = parser.line, .reason = parser.reason };
    };
    while (source.next()) |raw| {
        number += 1;
        const line = std.mem.trimEnd(u8, raw, " \r");
        const body = std.mem.trimStart(u8, line, " ");
        if (body.len != 0 and body[0] == '\t') return parser.fail(number, "tab indentation");
        if (std.mem.eql(u8, line, "---")) {
            for (lines.items) |previous|
                if (previous.text.len != 0 and previous.text[0] != '#') return parser.fail(number, "several documents");
            continue;
        }
        if (std.mem.eql(u8, line, "...")) return parser.fail(number, "document end marker");
        try lines.append(arena, .{ .indent = line.len - body.len, .text = body, .number = number });
    }
    parser.lines = lines.items;
    const value = try parser.node(0);
    if (parser.peek()) |line| return parser.fail(line.number, "unexpected content");
    return value;
}

fn expectJson(yaml: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostic: Diagnostic = .{};
    const value = parse(arena.allocator(), yaml, &diagnostic) catch |err| {
        std.debug.print("line {d}: {s}\n", .{ diagnostic.line, diagnostic.reason });
        return err;
    };
    const actual = try json.text(arena.allocator(), value);
    try std.testing.expectEqualStrings(expected, actual);
}

test "the shapes Hasura writes" {
    try expectJson(
        \\# exported
        \\---
        \\- table:
        \\    schema: public
        \\    name: album   # trailing comment
        \\  object_relationships:
        \\  - name: artist
        \\    using:
        \\      foreign_key_constraint_on: artist_id
        \\  select_permissions:
        \\    - role: user
        \\      permission:
        \\        columns: ['id', "na:me", title]
        \\        filter: {owner: {_eq: X-Hasura-User-Id}}
        \\        limit: 10
        \\        allow_aggregations: true
        \\        comment: ""
        \\- '!include public_artist.yaml'
    , "[{\"table\":{\"schema\":\"public\",\"name\":\"album\"},\"object_relationships\":[{\"name\":\"artist\",\"using\":{\"foreign_key_constraint_on\":\"artist_id\"}}],\"select_permissions\":[{\"role\":\"user\",\"permission\":{\"columns\":[\"id\",\"na:me\",\"title\"],\"filter\":{\"owner\":{\"_eq\":\"X-Hasura-User-Id\"}},\"limit\":10,\"allow_aggregations\":true,\"comment\":\"\"}}]},\"!include public_artist.yaml\"]");
    try expectJson("a: |-\n  SELECT 1\n\n    FROM t\nb: >\n  one\n  two\nc: a long plain\n   value\nd: 'it''s\n  folded'\ne:\nf: []\ng: -3\nh: 1.5\ni: 2024-01-01\n", "{\"a\":\"SELECT 1\\n\\n  FROM t\",\"b\":\"one two\\n\",\"c\":\"a long plain value\",\"d\":\"it's folded\",\"e\":null,\"f\":[],\"g\":-3,\"h\":1.5,\"i\":\"2024-01-01\"}");
    try expectJson("[]\n", "[]");
}

test "anything read two ways is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "a: &x 1\n",           "a: *x\n",      "a: !!str 1\n",      "a: 1\na: 2\n", "a: yes\n", "a: 010\n",
        "\ta: 1\n",            "a: 1\n---\n",  "<<: *x\n",          "a: {b: 1\n",   "a: \"x\n", "a: b: c\n",
        "a:\n  b: 1\n c: 2\n", "- a\n  - b\n", "a: {b: 1, b: 2}\n", "a: [1] 2\n",
    }) |text| {
        std.testing.expectError(error.InvalidYaml, parse(arena.allocator(), text, null)) catch |err| {
            std.debug.print("accepted: {s}\n", .{text});
            return err;
        };
    }
}
