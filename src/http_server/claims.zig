//! Where a provider puts the session in its token: under one key, at a path, or
//! claim by claim. These are v2's `claims_namespace`, `claims_namespace_path`,
//! `claims_format` and `claims_map`.
const std = @import("std");

pub const default_namespace = "https://hasura.io/jwt/claims";

pub const Refusal = error{ MissingClaims, InvalidClaims };
pub const Error = std.mem.Allocator.Error || Refusal;

const Step = union(enum) { key: []const u8, index: usize };
const Path = []const Step;

pub const Layout = union(enum) {
    /// The object holding every claim, under one key or at a path.
    block: struct { at: Path = &.{.{ .key = default_namespace }}, stringified: bool = false },
    /// Each session claim from a place of its own.
    map: []const Mapped,
};

const Mapped = struct {
    name: []const u8,
    from: union(enum) {
        /// The operator's value, whatever the token says.
        literal: std.json.Value,
        claim: struct { at: Path, default: ?std.json.Value, as_list: bool = false },
    },
};

/// What `PG_GQL_JWT_CLAIMS` says: `{"namespace": key}` or `{"path": "$.a.b"}`,
/// either with `"format": "stringified_json"`, or `{"map": {name: value or
/// {"path": ..., "default": value, "as": "list"}}}`. The result borrows from `arena`.
pub fn parse(arena: std.mem.Allocator, text: []const u8) (std.mem.Allocator.Error || error{InvalidClaimsConfiguration})!Layout {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidClaimsConfiguration,
    };
    if (value != .object or value.object.count() == 0) return error.InvalidClaimsConfiguration;
    for (value.object.keys()) |key| {
        for ([_][]const u8{ "namespace", "path", "format", "map" }) |known| {
            if (std.mem.eql(u8, key, known)) break;
        } else return error.InvalidClaimsConfiguration;
    }
    const namespace = value.object.get("namespace");
    const path = value.object.get("path");
    const format = value.object.get("format");
    if (value.object.get("map")) |map| {
        if (value.object.count() != 1 or map != .object) return error.InvalidClaimsConfiguration;
        return .{ .map = try parseMap(arena, map.object) };
    }
    if (namespace != null and path != null) return error.InvalidClaimsConfiguration;
    var layout: Layout = .{ .block = .{} };
    if (namespace) |key| {
        if (key != .string or key.string.len == 0) return error.InvalidClaimsConfiguration;
        layout.block.at = try arena.dupe(Step, &.{.{ .key = key.string }});
    }
    if (path) |written| {
        if (written != .string) return error.InvalidClaimsConfiguration;
        layout.block.at = try parsePath(arena, written.string);
    }
    if (format) |wanted| {
        if (wanted != .string) return error.InvalidClaimsConfiguration;
        if (std.mem.eql(u8, wanted.string, "stringified_json")) {
            layout.block.stringified = true;
        } else if (!std.mem.eql(u8, wanted.string, "json")) return error.InvalidClaimsConfiguration;
    }
    return layout;
}

fn parseMap(arena: std.mem.Allocator, map: std.json.ObjectMap) (std.mem.Allocator.Error || error{InvalidClaimsConfiguration})![]const Mapped {
    var mapped: std.ArrayList(Mapped) = .empty;
    var has_default = false;
    var has_allowed = false;
    for (map.keys(), map.values()) |name, value| {
        // Session variables are matched in lower case, as headers are.
        if (!std.mem.startsWith(u8, name, "x-hasura-")) return error.InvalidClaimsConfiguration;
        for (name) |byte| if (std.ascii.isUpper(byte)) return error.InvalidClaimsConfiguration;
        has_default = has_default or std.mem.eql(u8, name, "x-hasura-default-role");
        has_allowed = has_allowed or std.mem.eql(u8, name, "x-hasura-allowed-roles");
        var entry: Mapped = .{ .name = name, .from = .{ .literal = value } };
        if (value == .object) {
            const path = value.object.get("path") orelse return error.InvalidClaimsConfiguration;
            const default = value.object.get("default");
            const as = value.object.get("as");
            if (path != .string or value.object.count() != 1 + @as(usize, @intFromBool(default != null)) + @intFromBool(as != null))
                return error.InvalidClaimsConfiguration;
            if (as) |shape| if (shape != .string or !std.mem.eql(u8, shape.string, "list")) return error.InvalidClaimsConfiguration;
            entry.from = .{ .claim = .{ .at = try parsePath(arena, path.string), .default = default, .as_list = as != null } };
        }
        try mapped.append(arena, entry);
    }
    if (!has_default or !has_allowed) return error.InvalidClaimsConfiguration;
    return mapped.toOwnedSlice(arena);
}

/// `$`, then `.name`, `['name']` or `[0]` any number of times.
fn parsePath(arena: std.mem.Allocator, text: []const u8) (std.mem.Allocator.Error || error{InvalidClaimsConfiguration})!Path {
    if (text.len == 0 or text[0] != '$') return error.InvalidClaimsConfiguration;
    var steps: std.ArrayList(Step) = .empty;
    var rest = text[1..];
    while (rest.len != 0) {
        if (rest[0] == '.') {
            const end = std.mem.indexOfAny(u8, rest[1..], ".[") orelse rest.len - 1;
            if (end == 0) return error.InvalidClaimsConfiguration;
            try steps.append(arena, .{ .key = rest[1..][0..end] });
            rest = rest[1 + end ..];
        } else if (std.mem.startsWith(u8, rest, "['")) {
            const end = std.mem.indexOf(u8, rest[2..], "']") orelse return error.InvalidClaimsConfiguration;
            if (end == 0) return error.InvalidClaimsConfiguration;
            try steps.append(arena, .{ .key = rest[2..][0..end] });
            rest = rest[2 + end + 2 ..];
        } else if (rest[0] == '[') {
            const end = std.mem.indexOfScalar(u8, rest, ']') orelse return error.InvalidClaimsConfiguration;
            const index = std.fmt.parseInt(usize, rest[1..end], 10) catch return error.InvalidClaimsConfiguration;
            try steps.append(arena, .{ .index = index });
            rest = rest[end + 1 ..];
        } else return error.InvalidClaimsConfiguration;
    }
    return steps.toOwnedSlice(arena);
}

fn find(root: std.json.Value, path: Path) ?std.json.Value {
    var value = root;
    for (path) |step| switch (step) {
        .key => |key| value = if (value == .object) value.object.get(key) orelse return null else return null,
        .index => |index| value = if (value == .array and index < value.array.items.len) value.array.items[index] else return null,
    };
    return value;
}

/// The session object of a verified token's payload.
pub fn session(arena: std.mem.Allocator, layout: Layout, payload: std.json.ObjectMap) Error!std.json.ObjectMap {
    const root: std.json.Value = .{ .object = payload };
    switch (layout) {
        .block => |block| {
            var value = find(root, block.at) orelse return error.MissingClaims;
            if (block.stringified) {
                if (value != .string) return error.InvalidClaims;
                value = std.json.parseFromSliceLeaky(std.json.Value, arena, value.string, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidClaims,
                };
            }
            return if (value == .object) value.object else error.InvalidClaims;
        },
        .map => |mapped| {
            var claims: std.json.ObjectMap = .empty;
            for (mapped) |entry| switch (entry.from) {
                .literal => |value| try claims.put(arena, entry.name, value),
                // Absent without a default leaves the variable unset, and a
                // rule that needs it refuses.
                .claim => |claim| if (find(root, claim.at) orelse claim.default) |value| {
                    // For a provider that gives a person one role and names it bare.
                    const single = claim.as_list and value == .string;
                    var roles: std.json.Array = .init(arena);
                    if (single) try roles.append(value);
                    try claims.put(arena, entry.name, if (single) .{ .array = roles } else value);
                },
            };
            return claims;
        },
    }
}

test "claims: a path reads names and indices, and nothing else" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const steps = try parsePath(a, "$.a['b.c'][2].d");
    try std.testing.expectEqual(@as(usize, 4), steps.len);
    try std.testing.expectEqualStrings("b.c", steps[1].key);
    try std.testing.expectEqual(@as(usize, 2), steps[2].index);
    try std.testing.expectEqual(@as(usize, 0), (try parsePath(a, "$")).len);
    for ([_][]const u8{ "", "a", "$.", "$..a", "$a", "$['a", "$['']", "$[x]", "$[-1]" }) |wrong|
        try std.testing.expectError(error.InvalidClaimsConfiguration, parsePath(a, wrong));
}

test "claims: a value mapped as a list is one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout = try parse(a,
        \\{"map":{"x-hasura-allowed-roles":{"path":"$.role","as":"list"},"x-hasura-default-role":{"path":"$.role"}}}
    );
    const payload = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"role":"member"}
    , .{});
    const found = try session(a, layout, payload.object);
    try std.testing.expectEqualStrings("member", found.get("x-hasura-allowed-roles").?.array.items[0].string);
    try std.testing.expectEqualStrings("member", found.get("x-hasura-default-role").?.string);
    try std.testing.expectError(error.InvalidClaimsConfiguration, parse(a,
        \\{"map":{"x-hasura-allowed-roles":{"path":"$.role","as":"set"},"x-hasura-default-role":"a"}}
    ));
}
