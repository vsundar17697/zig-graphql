const std = @import("std");

pub const TokenType = enum {
    name,
    int,
    float,
    string,
    brace_l,
    brace_r,
    paren_l,
    paren_r,
    bracket_l,
    bracket_r,
    colon,
    bang,
    dollar,
    at,
    spread,
    equals,
    eof,
};

pub const Token = struct {
    type: TokenType,
    /// For `.string`, this is the already-unescaped value; for everything
    /// else it borrows directly from the source text (see Lexer doc comment).
    text: []const u8,
};

pub const Error = error{ UnexpectedCharacter, UnterminatedString, InvalidEscape, InvalidNumber } || std.mem.Allocator.Error;

/// Tokenizes a GraphQL document. Tokens borrow directly from `src` wherever
/// possible (names, numbers, punctuators) rather than copying -- callers must
/// keep `src` alive for as long as any AST/IR built from these tokens is used.
/// Only string values may allocate (via `allocator`), and only when they
/// contain an escape sequence; the common escape-free case still borrows.
pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    /// Where the last token starts, also one that could not be read.
    start: usize = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, src: []const u8) Lexer {
        return .{ .src = src, .allocator = allocator };
    }

    pub const Position = struct {
        line: usize,
        column: usize,

        pub fn format(self: Position, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("at line {d}, column {d}", .{ self.line, self.column });
        }
    };

    /// Where `offset` is, both counted from 1.
    pub fn position(self: *const Lexer, offset: usize) Position {
        const before = self.src[0..offset];
        const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |end| end + 1 else 0;
        return .{ .line = std.mem.count(u8, before, "\n") + 1, .column = offset - line_start + 1 };
    }

    pub fn skipIgnored(self: *Lexer) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            switch (c) {
                ' ', '\t', '\n', '\r', ',' => self.pos += 1,
                '#' => while (self.pos < self.src.len and self.src[self.pos] != '\n') {
                    self.pos += 1;
                },
                else => return,
            }
        }
    }

    pub fn next(self: *Lexer) Error!Token {
        self.skipIgnored();
        self.start = self.pos;
        if (self.pos >= self.src.len) return .{ .type = .eof, .text = "" };

        const c = self.src[self.pos];
        switch (c) {
            '{' => return self.single(.brace_l),
            '}' => return self.single(.brace_r),
            '(' => return self.single(.paren_l),
            ')' => return self.single(.paren_r),
            '[' => return self.single(.bracket_l),
            ']' => return self.single(.bracket_r),
            ':' => return self.single(.colon),
            '!' => return self.single(.bang),
            '$' => return self.single(.dollar),
            '@' => return self.single(.at),
            '=' => return self.single(.equals),
            '.' => return self.readSpread(),
            '"' => return self.readString(),
            '-', '0'...'9' => return self.readNumber(),
            'a'...'z', 'A'...'Z', '_' => return self.readName(),
            else => return Error.UnexpectedCharacter,
        }
    }

    /// GraphQL only ever uses `.` as part of the three-dot spread operator
    /// (`...`) -- a lone or double dot is a lexical error.
    fn readSpread(self: *Lexer) Error!Token {
        if (self.pos + 3 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 3], "...")) {
            const text = self.src[self.pos .. self.pos + 3];
            self.pos += 3;
            return .{ .type = .spread, .text = text };
        }
        return Error.UnexpectedCharacter;
    }

    fn single(self: *Lexer, token_type: TokenType) Token {
        const text = self.src[self.pos .. self.pos + 1];
        self.pos += 1;
        return .{ .type = token_type, .text = text };
    }

    fn readName(self: *Lexer) Token {
        const start = self.pos;
        while (self.pos < self.src.len) : (self.pos += 1) {
            const c = self.src[self.pos];
            if (!(std.ascii.isAlphanumeric(c) or c == '_')) break;
        }
        return .{ .type = .name, .text = self.src[start..self.pos] };
    }

    fn readNumber(self: *Lexer) Error!Token {
        const start = self.pos;
        _ = self.skip("-");
        const whole = self.skipDigits();
        // As in JSON, a first zero stands alone.
        if (whole == 0 or (whole > 1 and self.src[self.pos - whole] == '0')) return Error.InvalidNumber;
        const fraction = self.skip(".");
        if (fraction and self.skipDigits() == 0) return Error.InvalidNumber;
        const exponent = self.skip("eE");
        if (exponent) {
            _ = self.skip("+-");
            if (self.skipDigits() == 0) return Error.InvalidNumber;
        }
        // `1x` is not a number with a name beside it.
        if (self.pos < self.src.len) switch (self.src[self.pos]) {
            'a'...'z', 'A'...'Z', '_', '.' => return Error.InvalidNumber,
            else => {},
        };
        return .{ .type = if (fraction or exponent) .float else .int, .text = self.src[start..self.pos] };
    }

    fn skip(self: *Lexer, any: []const u8) bool {
        if (self.pos == self.src.len or std.mem.indexOfScalar(u8, any, self.src[self.pos]) == null) return false;
        self.pos += 1;
        return true;
    }

    fn skipDigits(self: *Lexer) usize {
        const start = self.pos;
        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) self.pos += 1;
        return self.pos - start;
    }

    fn readString(self: *Lexer) Error!Token {
        std.debug.assert(self.src[self.pos] == '"');
        if (std.mem.startsWith(u8, self.src[self.pos..], block_quote)) return self.readBlockString();
        const start = self.pos;
        self.pos += 1;

        var has_escape = false;
        while (true) {
            if (self.pos >= self.src.len) return Error.UnterminatedString;
            const c = self.src[self.pos];
            if (c == '"') break;
            if (c == '\\') {
                has_escape = true;
                self.pos += 2;
                continue;
            }
            self.pos += 1;
        }
        const raw = self.src[start + 1 .. self.pos];
        self.pos += 1; // closing quote

        if (!has_escape) return .{ .type = .string, .text = raw };

        var out: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '\\' and i + 1 < raw.len) {
                if (raw[i + 1] == 'u') {
                    i += 2;
                    var bytes: [4]u8 = undefined;
                    const length = std.unicode.utf8Encode(try readCodepoint(raw, &i), &bytes) catch return Error.InvalidEscape;
                    try out.appendSlice(self.allocator, bytes[0..length]);
                    continue;
                }
                const escaped: u8 = switch (raw[i + 1]) {
                    '"' => '"',
                    '\\' => '\\',
                    '/' => '/',
                    'b' => 0x08,
                    'f' => 0x0c,
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    else => return Error.InvalidEscape,
                };
                try out.append(self.allocator, escaped);
                i += 2;
            } else {
                try out.append(self.allocator, raw[i]);
                i += 1;
            }
        }
        return .{ .type = .string, .text = try out.toOwnedSlice(self.allocator) };
    }

    /// What follows `\\u` at `at`: four hex digits, two such for a character
    /// beyond them, or any number in braces.
    fn readCodepoint(raw: []const u8, at: *usize) Error!u21 {
        if (at.* < raw.len and raw[at.*] == '{') {
            const end = std.mem.indexOfScalarPos(u8, raw, at.*, '}') orelse return Error.InvalidEscape;
            const digits = raw[at.* + 1 .. end];
            at.* = end + 1;
            return hex(digits);
        }
        const first = try hexUnit(raw, at);
        if (first < 0xd800 or first > 0xdbff) return first;
        if (!std.mem.startsWith(u8, raw[at.*..], "\\u")) return Error.InvalidEscape;
        at.* += 2;
        const second = try hexUnit(raw, at);
        if (second < 0xdc00 or second > 0xdfff) return Error.InvalidEscape;
        return 0x10000 + ((first - 0xd800) << 10) + (second - 0xdc00);
    }

    fn hexUnit(raw: []const u8, at: *usize) Error!u21 {
        if (at.* + 4 > raw.len) return Error.InvalidEscape;
        defer at.* += 4;
        return hex(raw[at.*..][0..4]);
    }

    fn hex(digits: []const u8) Error!u21 {
        // The integer parser would also take a sign and underscores.
        for (digits) |digit| if (!std.ascii.isHex(digit)) return Error.InvalidEscape;
        return std.fmt.parseInt(u21, digits, 16) catch Error.InvalidEscape;
    }

    /// Lines as written, without the indentation they share and the blank ones
    /// around them.
    fn readBlockString(self: *Lexer) Error!Token {
        self.pos += block_quote.len;
        var raw: std.ArrayListUnmanaged(u8) = .empty;
        while (!std.mem.startsWith(u8, self.src[self.pos..], block_quote)) {
            if (self.pos >= self.src.len) return Error.UnterminatedString;
            if (std.mem.startsWith(u8, self.src[self.pos..], "\\" ++ block_quote)) {
                try raw.appendSlice(self.allocator, block_quote);
                self.pos += 1 + block_quote.len;
                continue;
            }
            // Either kind of line ending is one new line.
            if (self.src[self.pos] == '\r') {
                try raw.append(self.allocator, '\n');
                self.pos += if (std.mem.startsWith(u8, self.src[self.pos..], "\r\n")) 2 else 1;
                continue;
            }
            try raw.append(self.allocator, self.src[self.pos]);
            self.pos += 1;
        }
        self.pos += block_quote.len;

        var shared: usize = std.math.maxInt(usize);
        var first: ?usize = null;
        var last: usize = 0;
        var lines = std.mem.splitScalar(u8, raw.items, '\n');
        var index: usize = 0;
        while (lines.next()) |line| : (index += 1) {
            const indent = std.mem.indexOfNone(u8, line, " \t") orelse continue;
            if (index != 0) shared = @min(shared, indent);
            if (first == null) first = index;
            last = index;
        }
        var out: std.ArrayListUnmanaged(u8) = .empty;
        const from = first orelse return .{ .type = .string, .text = "" };
        lines.reset();
        index = 0;
        while (lines.next()) |line| : (index += 1) {
            if (index < from or index > last) continue;
            if (index != from) try out.append(self.allocator, '\n');
            try out.appendSlice(self.allocator, if (index == 0) line else line[@min(shared, line.len)..]);
        }
        return .{ .type = .string, .text = try out.toOwnedSlice(self.allocator) };
    }
};

const block_quote = "\"\"\"";

/// Whether all of `text` is one number.
pub fn isNumber(text: []const u8) bool {
    // A number allocates nothing.
    var lexer: Lexer = .init(undefined, text);
    _ = lexer.readNumber() catch return false;
    return lexer.pos == text.len;
}

test "lexes punctuators, names, numbers and a simple string" {
    var lexer = Lexer.init(std.testing.allocator, "{ album(limit: 10) }");
    const expected = [_]TokenType{ .brace_l, .name, .paren_l, .name, .colon, .int, .paren_r, .brace_r, .eof };
    for (expected) |expected_type| {
        const tok = try lexer.next();
        try std.testing.expectEqual(expected_type, tok.type);
    }
}

test "lexes negative and floating point numbers" {
    var lexer = Lexer.init(std.testing.allocator, "-42 3.14 -0.5");
    const a = try lexer.next();
    try std.testing.expectEqual(TokenType.int, a.type);
    try std.testing.expectEqualStrings("-42", a.text);

    const b = try lexer.next();
    try std.testing.expectEqual(TokenType.float, b.type);
    try std.testing.expectEqualStrings("3.14", b.text);

    const c = try lexer.next();
    try std.testing.expectEqual(TokenType.float, c.type);
    try std.testing.expectEqualStrings("-0.5", c.text);
}

test "a number is written as the specification has it" {
    for ([_][]const u8{ "0", "-0", "10", "0.5", "1e3", "1E-3", "-1.5e+30" }) |text| {
        var lexer = Lexer.init(std.testing.allocator, text);
        try std.testing.expectEqualStrings(text, (try lexer.next()).text);
        try std.testing.expectEqual(TokenType.eof, (try lexer.next()).type);
        try std.testing.expect(isNumber(text));
    }
    for ([_][]const u8{ "", " 1", "1 ", "1_0", "+1", "NaN" }) |text| try std.testing.expect(!isNumber(text));
    for ([_][]const u8{ "-", "01", "-01", "1.", ".5", "1.e3", "1e", "1e+", "1x", "1.5.2", "0x1F" }) |text| {
        var lexer = Lexer.init(std.testing.allocator, text);
        try std.testing.expect(std.meta.isError(lexer.next()));
        try std.testing.expectEqual(0, lexer.start);
    }
}

test "lexes a string without escapes as a zero-copy slice into source" {
    const src = "\"AC/DC\"";
    var lexer = Lexer.init(std.testing.allocator, src);
    const tok = try lexer.next();
    try std.testing.expectEqual(TokenType.string, tok.type);
    try std.testing.expectEqualStrings("AC/DC", tok.text);
    // Confirm it's actually borrowed, not copied: same backing pointer.
    try std.testing.expectEqual(@intFromPtr(src.ptr) + 1, @intFromPtr(tok.text.ptr));
}

test "lexes a string with escapes into a freshly allocated buffer" {
    const allocator = std.testing.allocator;
    var lexer = Lexer.init(allocator, "\"line1\\nline2 say \\\"hi\\\"\"");
    const tok = try lexer.next();
    defer allocator.free(tok.text);
    try std.testing.expectEqualStrings("line1\nline2 say \"hi\"", tok.text);
}

test "skips comments" {
    var lexer = Lexer.init(std.testing.allocator, "# a comment\nalbum");
    const tok = try lexer.next();
    try std.testing.expectEqual(TokenType.name, tok.type);
    try std.testing.expectEqualStrings("album", tok.text);
}

test "rejects an unterminated string" {
    var lexer = Lexer.init(std.testing.allocator, "\"unterminated");
    try std.testing.expectError(Error.UnterminatedString, lexer.next());
}

test "lexes dollar, at, and spread tokens" {
    var lexer = Lexer.init(std.testing.allocator, "$foo @skip ...Frag");
    const dollar = try lexer.next();
    try std.testing.expectEqual(TokenType.dollar, dollar.type);
    const name1 = try lexer.next();
    try std.testing.expectEqualStrings("foo", name1.text);
    const at = try lexer.next();
    try std.testing.expectEqual(TokenType.at, at.type);
    const name2 = try lexer.next();
    try std.testing.expectEqualStrings("skip", name2.text);
    const spread = try lexer.next();
    try std.testing.expectEqual(TokenType.spread, spread.type);
    try std.testing.expectEqualStrings("...", spread.text);
}

test "rejects a lone or double dot" {
    var lexer = Lexer.init(std.testing.allocator, "..");
    try std.testing.expectError(Error.UnexpectedCharacter, lexer.next());
}

test "strings hold every escape and block form of the specification" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "\"\\u00e9\\b\\f\"", "é\x08\x0c" },
        .{ "\"\\uD83D\\uDE00 \\u{1F600}\"", "😀 😀" },
        .{ "\"\" ", "" },
        .{ "\"\"\"\"\"\"", "" },
        .{ "\"\"\"one \"two\" \\n\"\"\"", "one \"two\" \\n" },
        .{ "\"\"\"\r\n    a\r\n      b\n\n    \\\"\"\"\n  \"\"\"", "a\n  b\n\n\"\"\"" },
    }) |case| {
        var lexer = Lexer.init(arena.allocator(), case[0]);
        const token = try lexer.next();
        try std.testing.expectEqual(TokenType.string, token.type);
        try std.testing.expectEqualStrings(case[1], token.text);
        try std.testing.expectEqual(TokenType.eof, (try lexer.next()).type);
    }
    for ([_][]const u8{ "\"\\u12\"", "\"\\u+123\"", "\"\\uD83D\"", "\"\\uDE00\"", "\"\\uD83Dx\"", "\"\\u{110000}\"", "\"\\u{}\"", "\"\\u{1\"" }) |text| {
        var lexer = Lexer.init(arena.allocator(), text);
        try std.testing.expectError(Error.InvalidEscape, lexer.next());
    }
    var open = Lexer.init(arena.allocator(), "\"\"\"a\"\"");
    try std.testing.expectError(Error.UnterminatedString, open.next());
}
