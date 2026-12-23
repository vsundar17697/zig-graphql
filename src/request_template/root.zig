//! v2's request and response transforms, as far as substitution goes: a
//! template is JSON, or plain text, with `{{$path}}` in it. `?.` reads a step
//! that may be absent as null. Kriti's conditionals, loops and functions are
//! refused.
//!
//! A lone expression is its JSON value. Inside a string, a string is put in as
//! it is and anything else as JSON, as Kriti does.

const std = @import("std");
const schema = @import("schema");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Error = Allocator.Error || error{
    /// Not JSON with substitutions, or a construct beyond substitution.
    UnsupportedTemplate,
    /// A path the data does not have.
    MissingValue,
};

pub const Path = struct {
    root: enum { body, session_variables, base_url },
    steps: []const Step = &.{},

    pub const Step = struct {
        to: union(enum) { field: []const u8, index: usize },
        /// Written `?.` or `?[`: absent, the path is null.
        optional: bool = false,
    };
};

/// Text with substitutions in it.
pub const Part = union(enum) { text: []const u8, ref: Path };

pub const Node = union(enum) {
    literal: Value,
    ref: Path,
    string: []const Part,
    array: []const Node,
    object: []const Member,

    pub const Member = struct { key: []const Part, value: Node };
};

/// What a template's paths are read from.
pub const Variables = struct {
    body: Value,
    session_variables: Value,
    base_url: []const u8,
};

const max_depth = 32;

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    at: usize = 0,

    fn space(self: *Parser) void {
        while (self.at < self.source.len and std.ascii.isWhitespace(self.source[self.at])) self.at += 1;
    }

    fn eat(self: *Parser, expected: []const u8) bool {
        if (!std.mem.startsWith(u8, self.source[self.at..], expected)) return false;
        self.at += expected.len;
        return true;
    }

    fn name(self: *Parser) Error![]const u8 {
        const start = self.at;
        while (self.at < self.source.len and (std.ascii.isAlphanumeric(self.source[self.at]) or self.source[self.at] == '_')) self.at += 1;
        if (self.at == start or std.ascii.isDigit(self.source[start])) return error.UnsupportedTemplate;
        return self.source[start..self.at];
    }

    /// What follows `{{`, through `}}`.
    fn expression(self: *Parser) Error!Path {
        self.space();
        if (!self.eat("$")) return error.UnsupportedTemplate;
        const root = try self.name();
        var path: Path = .{
            .root = if (std.mem.eql(u8, root, "body"))
                .body
            else if (std.mem.eql(u8, root, "session_variables"))
                .session_variables
            else if (std.mem.eql(u8, root, "base_url"))
                .base_url
            else
                return error.UnsupportedTemplate,
        };
        var steps: std.ArrayListUnmanaged(Path.Step) = .empty;
        while (true) {
            const optional = self.eat("?");
            if (self.eat(".")) {
                try steps.append(self.arena, .{ .to = .{ .field = try self.name() }, .optional = optional });
            } else if (self.eat("[")) {
                if (self.eat("'")) {
                    const end = std.mem.indexOfScalarPos(u8, self.source, self.at, '\'') orelse return error.UnsupportedTemplate;
                    try steps.append(self.arena, .{ .to = .{ .field = self.source[self.at..end] }, .optional = optional });
                    self.at = end + 1;
                } else {
                    const start = self.at;
                    while (self.at < self.source.len and std.ascii.isDigit(self.source[self.at])) self.at += 1;
                    const index = std.fmt.parseInt(usize, self.source[start..self.at], 10) catch return error.UnsupportedTemplate;
                    try steps.append(self.arena, .{ .to = .{ .index = index }, .optional = optional });
                }
                if (!self.eat("]")) return error.UnsupportedTemplate;
            } else if (optional) {
                // `??` and a lone `?` are not read.
                return error.UnsupportedTemplate;
            } else break;
        }
        self.space();
        if (!self.eat("}}")) return error.UnsupportedTemplate;
        path.steps = steps.items;
        if (path.root == .base_url and path.steps.len != 0) return error.UnsupportedTemplate;
        return path;
    }

    /// Text with substitutions, to `end` or the end of the source. JSON escapes
    /// are read where `quoted`.
    fn parts(self: *Parser, quoted: bool) Error![]const Part {
        var out: std.ArrayListUnmanaged(Part) = .empty;
        var text: std.ArrayListUnmanaged(u8) = .empty;
        while (true) {
            if (self.at == self.source.len) {
                if (quoted) return error.UnsupportedTemplate;
                break;
            }
            const byte = self.source[self.at];
            if (quoted and byte == '"') {
                self.at += 1;
                break;
            }
            if (self.eat("{{")) {
                if (text.items.len != 0) try out.append(self.arena, .{ .text = try text.toOwnedSlice(self.arena) });
                try out.append(self.arena, .{ .ref = try self.expression() });
                continue;
            }
            if (quoted and byte == '\\') {
                // The escape as JSON reads it, a surrogate pair whole.
                var length: usize = 2;
                if (self.at + 1 < self.source.len and self.source[self.at + 1] == 'u') {
                    length = 6;
                    if (std.mem.startsWith(u8, self.source[@min(self.at + 2, self.source.len)..], "d") or
                        std.mem.startsWith(u8, self.source[@min(self.at + 2, self.source.len)..], "D"))
                    {
                        if (std.mem.startsWith(u8, self.source[@min(self.at + 6, self.source.len)..], "\\u")) length = 12;
                    }
                }
                if (self.at + length > self.source.len) return error.UnsupportedTemplate;
                const escaped = try std.fmt.allocPrint(self.arena, "\"{s}\"", .{self.source[self.at..][0..length]});
                const decoded = std.json.parseFromSliceLeaky([]const u8, self.arena, escaped, .{ .allocate = .alloc_always }) catch |err|
                    return if (err == error.OutOfMemory) error.OutOfMemory else error.UnsupportedTemplate;
                try text.appendSlice(self.arena, decoded);
                self.at += length;
                continue;
            }
            try text.append(self.arena, byte);
            self.at += 1;
        }
        if (text.items.len != 0) try out.append(self.arena, .{ .text = try text.toOwnedSlice(self.arena) });
        return out.items;
    }

    fn value(self: *Parser, depth: usize) Error!Node {
        if (depth > max_depth) return error.UnsupportedTemplate;
        self.space();
        if (self.eat("{{")) return .{ .ref = try self.expression() };
        if (self.eat("\"")) return .{ .string = try self.parts(true) };
        if (self.eat("[")) {
            var items: std.ArrayListUnmanaged(Node) = .empty;
            self.space();
            if (!self.eat("]")) while (true) {
                try items.append(self.arena, try self.value(depth + 1));
                self.space();
                if (self.eat("]")) break;
                if (!self.eat(",")) return error.UnsupportedTemplate;
            };
            return .{ .array = items.items };
        }
        // `{{` was taken above, so this `{` opens an object.
        if (self.eat("{")) {
            var members: std.ArrayListUnmanaged(Node.Member) = .empty;
            self.space();
            if (!self.eat("}")) while (true) {
                self.space();
                if (!self.eat("\"")) return error.UnsupportedTemplate;
                const key = try self.parts(true);
                self.space();
                if (!self.eat(":")) return error.UnsupportedTemplate;
                try members.append(self.arena, .{ .key = key, .value = try self.value(depth + 1) });
                self.space();
                if (self.eat("}")) break;
                if (!self.eat(",")) return error.UnsupportedTemplate;
            };
            return .{ .object = members.items };
        }
        for ([_]struct { []const u8, Value }{ .{ "true", .{ .bool = true } }, .{ "false", .{ .bool = false } }, .{ "null", .null } }) |word| {
            if (self.eat(word[0])) return .{ .literal = word[1] };
        }
        const start = self.at;
        while (self.at < self.source.len and std.mem.indexOfScalar(u8, "+-.eE0123456789", self.source[self.at]) != null) self.at += 1;
        const number = self.source[start..self.at];
        const valid = number.len != 0 and (std.json.validate(self.arena, number) catch false);
        if (!valid) return error.UnsupportedTemplate;
        return .{ .literal = .{ .number_string = number } };
    }
};

/// A JSON template, such as a body.
pub fn parseJson(arena: Allocator, source: []const u8) Error!Node {
    var parser: Parser = .{ .arena = arena, .source = source };
    const node = try parser.value(0);
    parser.space();
    if (parser.at != source.len) return error.UnsupportedTemplate;
    return node;
}

/// A text template, such as a URL or a header's value.
pub fn parseText(arena: Allocator, source: []const u8) Error![]const Part {
    var parser: Parser = .{ .arena = arena, .source = source };
    return parser.parts(false);
}

pub fn resolve(path: Path, variables: Variables) Error!Value {
    var at: Value = switch (path.root) {
        .body => variables.body,
        .session_variables => variables.session_variables,
        .base_url => .{ .string = variables.base_url },
    };
    for (path.steps) |step| {
        const found: ?Value = switch (step.to) {
            .field => |key| if (at == .object) at.object.get(key) else null,
            .index => |index| if (at == .array and index < at.array.items.len) at.array.items[index] else null,
        };
        at = found orelse return if (step.optional) .null else error.MissingValue;
    }
    return at;
}

/// A value as it reads inside a string.
pub fn asText(arena: Allocator, value: Value) Error![]const u8 {
    return switch (value) {
        .string => |text| text,
        else => try std.json.Stringify.valueAlloc(arena, value, .{}),
    };
}

pub fn renderText(arena: Allocator, parts: []const Part, variables: Variables) Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (parts) |part| switch (part) {
        .text => |text| try out.appendSlice(arena, text),
        .ref => |path| try out.appendSlice(arena, try asText(arena, try resolve(path, variables))),
    };
    return out.items;
}

pub fn render(arena: Allocator, node: Node, variables: Variables) Error!Value {
    switch (node) {
        .literal => |literal| return literal,
        .ref => |path| return resolve(path, variables),
        .string => |parts| return .{ .string = try renderText(arena, parts, variables) },
        .array => |items| {
            var out = std.json.Array.init(arena);
            for (items) |item| try out.append(try render(arena, item, variables));
            return .{ .array = out };
        },
        .object => |members| {
            var out: std.json.ObjectMap = .empty;
            for (members) |member|
                try out.put(arena, try renderText(arena, member.key, variables), try render(arena, member.value, variables));
            return .{ .object = out };
        },
    }
}

/// What an HTTP call becomes.
/// Inputs and identities leave the process, so only over TLS or loopback.
pub fn secureUrl(url: []const u8) bool {
    for ([_][]const u8{ "https://", "http://127.0.0.1:", "http://localhost:", "http://[::1]:" }) |prefix| {
        if (std.mem.startsWith(u8, url, prefix)) return true;
    }
    return false;
}

/// Headers an outgoing call may carry: each named, with one source of a value.
pub fn soundHeaders(headers: []const schema.metadata.Validation.Header) bool {
    for (headers) |header| {
        if ((header.value == null) == (header.value_from_env == null)) return false;
        if (header.name.len == 0) return false;
        // Otherwise metadata could send the server's own secrets anywhere.
        if (header.value_from_env) |name| if (name.len == 0 or std.mem.startsWith(u8, name, "PG")) return false;
        for (header.name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
        if (header.value) |value| if (std.mem.indexOfAny(u8, value, "\r\n") != null) return false;
    }
    return true;
}

pub const Request = struct {
    method: std.http.Method,
    url: []const u8,
    headers: []const std.http.Header,
    /// Null for a method that has none.
    body: ?[]const u8,
};

const Transform = schema.metadata.RequestTransform;

fn methodOf(declared: Transform) ?std.http.Method {
    const written = declared.method orelse return .POST;
    for ([_]std.http.Method{ .GET, .POST, .PUT, .PATCH, .DELETE }) |candidate| {
        if (std.ascii.eqlIgnoreCase(written, @tagName(candidate))) return candidate;
    }
    return null;
}

fn isHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    return true;
}

/// Refuses a transform whose templates do not parse, or that could send a call
/// somewhere other than the declared URL, or that HTTP here cannot make.
pub fn check(arena: Allocator, declared: Transform) Error!void {
    const method = methodOf(declared) orelse return error.UnsupportedTemplate;
    var bodies: usize = 0;
    for ([_]bool{ declared.body != null, declared.form != null, declared.remove_body }) |set| bodies += @intFromBool(set);
    if (bodies > 1) return error.UnsupportedTemplate;
    // A body cannot be sent with these.
    if (!method.requestHasBody() and !declared.remove_body) return error.UnsupportedTemplate;
    if (declared.url) |url| {
        const parts = try parseText(arena, url);
        if (parts.len == 0 or parts[0] != .ref or parts[0].ref.root != .base_url) return error.UnsupportedTemplate;
        // Anything else after it could name another host.
        if (parts.len > 1 and (parts[1] != .text or parts[1].text[0] != '/')) return error.UnsupportedTemplate;
        // A query belongs in `query_params`.
        for (parts) |part| if (part == .text and std.mem.indexOfScalar(u8, part.text, '?') != null)
            return error.UnsupportedTemplate;
    }
    for ([_]std.json.ArrayHashMap([]const u8){ declared.query_params orelse .{}, declared.add_headers, declared.form orelse .{} }) |map| {
        for (map.map.keys(), map.map.values()) |name, value| {
            _ = try parseText(arena, name);
            _ = try parseText(arena, value);
        }
    }
    for (declared.add_headers.map.keys()) |name| if (!isHeaderName(name)) return error.UnsupportedTemplate;
    if (declared.body) |body| _ = try parseJson(arena, body);
}

fn encode(arena: Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8) Allocator.Error!void {
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "-._~", byte) != null)
            try out.append(arena, byte)
        else
            try out.print(arena, "%{X:0>2}", .{byte});
    }
}

/// `name=value` pairs, percent-encoded. A value that is one missing-as-null
/// substitution leaves its pair out.
fn pairs(arena: Allocator, out: *std.ArrayListUnmanaged(u8), map: std.json.ArrayHashMap([]const u8), variables: Variables, lead: u8) Error!void {
    var first = true;
    for (map.map.keys(), map.map.values()) |name, template| {
        const parts = try parseText(arena, template);
        if (parts.len == 1 and parts[0] == .ref and try resolve(parts[0].ref, variables) == .null) continue;
        if (!first) try out.append(arena, '&') else if (lead != 0) try out.append(arena, lead);
        first = false;
        try encode(arena, out, try renderText(arena, try parseText(arena, name), variables));
        try out.append(arena, '=');
        try encode(arena, out, try renderText(arena, parts, variables));
    }
}

/// The call `declared` makes of the one that would have been made: a POST of
/// `body` to `url` with `headers`.
pub fn apply(arena: Allocator, declared: Transform, url: []const u8, headers: []const std.http.Header, body: []const u8) Error!Request {
    const payload = std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.UnsupportedTemplate;
    const variables: Variables = .{
        .body = payload,
        .session_variables = if (payload == .object) payload.object.get("session_variables") orelse .null else .null,
        .base_url = url,
    };
    const method = methodOf(declared) orelse return error.UnsupportedTemplate;

    var target: std.ArrayListUnmanaged(u8) = .empty;
    if (declared.url) |template| {
        for (try parseText(arena, template)) |part| switch (part) {
            .text => |text| try target.appendSlice(arena, text),
            // A value stays the segment or the parameter it was written into.
            .ref => |path| if (path.root == .base_url) try target.appendSlice(arena, url) else {
                const text = try asText(arena, try resolve(path, variables));
                // An empty one would join two segments into another path.
                if (text.len == 0) return error.UnsupportedTemplate;
                try encode(arena, &target, text);
            },
        };
    } else try target.appendSlice(arena, url);
    // Nor may what was put in, with what stands beside it, climb the path.
    if (declared.url != null) {
        var segments = std.mem.splitScalar(u8, target.items[url.len..], '/');
        while (segments.next()) |segment| {
            if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.UnsupportedTemplate;
        }
    }
    if (declared.query_params) |params| {
        if (std.mem.indexOfScalar(u8, target.items, '?')) |at| target.shrinkRetainingCapacity(at);
        try pairs(arena, &target, params, variables, '?');
    }

    var out: std.ArrayListUnmanaged(std.http.Header) = .empty;
    keep: for (headers) |header| {
        for (declared.remove_headers) |name| if (std.ascii.eqlIgnoreCase(header.name, name)) continue :keep;
        try out.append(arena, header);
    }
    for (declared.add_headers.map.keys(), declared.add_headers.map.values()) |name, template| {
        const value = try renderText(arena, try parseText(arena, template), variables);
        for (value) |byte| if (byte == '\r' or byte == '\n' or byte == 0) return error.UnsupportedTemplate;
        const found = for (out.items) |*header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) break header;
        } else null;
        if (found) |header| header.value = value else try out.append(arena, .{ .name = name, .value = value });
    }

    const sent: []const u8 = if (declared.remove_body)
        ""
    else if (declared.body) |template|
        try std.json.Stringify.valueAlloc(arena, try render(arena, try parseJson(arena, template), variables), .{})
    else if (declared.form) |fields| blk: {
        var form: std.ArrayListUnmanaged(u8) = .empty;
        try pairs(arena, &form, fields, variables, 0);
        break :blk form.items;
    } else body;
    return .{ .method = method, .url = target.items, .headers = out.items, .body = if (method.requestHasBody()) sent else null };
}

test "a value cannot move a call to another path or host" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const declared: Transform = .{ .url = "{{$base_url}}/u/{{$body.input.id}}", .method = "GET", .remove_body = true };
    try check(arena, declared);
    const made = try apply(arena, declared, "https://h.example/b", &.{}, "{\"input\":{\"id\":\"a/../x?y=1 #\"}}");
    try std.testing.expectEqualStrings("https://h.example/b/u/a%2F..%2Fx%3Fy%3D1%20%23", made.url);
    try std.testing.expect(made.body == null);
    try std.testing.expectError(error.UnsupportedTemplate, apply(arena, declared, "https://h.example", &.{}, "{\"input\":{\"id\":\"..\"}}"));
    for ([_][]const u8{ "{\"input\":{\"id\":\"\"}}", "{\"input\":{\"id\":\".\"}}" }) |payload|
        try std.testing.expectError(error.UnsupportedTemplate, apply(arena, declared, "https://h.example", &.{}, payload));
    const beside: Transform = .{ .url = "{{$base_url}}/.{{$body.input.id}}", .method = "GET", .remove_body = true };
    try std.testing.expectError(error.UnsupportedTemplate, apply(arena, beside, "https://h.example", &.{}, "{\"input\":{\"id\":\".\"}}"));
    const header: Transform = .{ .add_headers = .{ .map = try .init(arena, &.{"x-a"}, &.{"{{$body.input.id}}"}) } };
    try std.testing.expectError(error.UnsupportedTemplate, apply(arena, header, "https://h.example", &.{}, "{\"input\":{\"id\":\"a\\r\\nx: y\"}}"));
    for ([_]Transform{
        .{ .url = "https://elsewhere.example/" },
        .{ .url = "{{$base_url}}@elsewhere.example/" },
        .{ .url = "{{$base_url}}{{$body.input.id}}" },
        .{ .url = "{{$base_url}}?k=v" },
        .{ .method = "GET" },
        .{ .method = "TRACE", .remove_body = true },
        .{ .body = "{}", .remove_body = true },
    }) |refused| try std.testing.expectError(error.UnsupportedTemplate, check(arena, refused));
}

test "substitution reads as Kriti does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const variables: Variables = .{
        .body = try std.json.parseFromSliceLeaky(Value, arena, "{\"input\":{\"s\":\"a\\\"b\",\"n\":3,\"o\":{\"k\":[\"v\"]},\"z\":null}}", .{}),
        .session_variables = try std.json.parseFromSliceLeaky(Value, arena, "{\"x-hasura-user-id\":\"u1\"}", .{}),
        .base_url = "https://h.example/b",
    };
    const rendered = try render(arena, try parseJson(arena,
        \\ {"v": {{$body.input.o}}, "t": "s={{$body.input.s}} n={{ $body.input.n }} z={{$body.input.z}} o={{$body.input.o}}",
        \\  "who": {{$session_variables['x-hasura-user-id']}}, "first": {{$body.input.o.k[0]}}, "u": "{{$base_url}}\né", "l": [1.50, true, null, {}]}
    ), variables);
    try std.testing.expectEqualStrings(
        "{\"v\":{\"k\":[\"v\"]},\"t\":\"s=a\\\"b n=3 z=null o={\\\"k\\\":[\\\"v\\\"]}\",\"who\":\"u1\",\"first\":\"v\"," ++
            "\"u\":\"https://h.example/b\\n\u{e9}\",\"l\":[1.50,true,null,{}]}",
        try std.json.Stringify.valueAlloc(arena, rendered, .{}),
    );
    try std.testing.expectError(error.MissingValue, render(arena, try parseJson(arena, "{{$body.input.absent}}"), variables));
    try std.testing.expect(try render(arena, try parseJson(arena, "{{$body.input?.absent?.more}}"), variables) == .null);
    try std.testing.expect(try render(arena, try parseJson(arena, "{{$body.input.o?['k']?[5]}}"), variables) == .null);
    for ([_][]const u8{
        "{{if true}} 1 {{end}}",          "{{$body.input?}}",       "{{$body.input.s ?? \"x\"}}",
        "{\"a\": {{range $i := $body}}}", "{{upper($body.input)}}", "{{$query_params}}",
        "{\"a\": 1,}",                    "\"unterminated",         "{{$base_url.x}}",
        "[1] tail",
    }) |refused| try std.testing.expectError(error.UnsupportedTemplate, parseJson(arena, refused));
}
