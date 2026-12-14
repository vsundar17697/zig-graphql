//! Per-role API controls: which documents may run, whether the schema can be
//! read, and how large and how frequent requests may be. The administrator is
//! exempt. Counters live in this process.
const std = @import("std");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");
const roles = @import("roles.zig");

const ast = graphql_parser.ast;
pub const Limits = schema.metadata.Limits;

pub const Error = std.mem.Allocator.Error || error{InvalidApiControls};

/// Requests admitted in the current minute.
pub const Window = struct {
    state: std.atomic.Value(u64) = .init(0),

    pub fn take(self: *Window, minute: u32, limit: u32) bool {
        var current = self.state.load(.monotonic);
        while (true) {
            const used: u32 = if (@as(u32, @truncate(current >> 32)) == minute) @truncate(current) else 0;
            if (used >= limit) return false;
            const next = (@as(u64, minute) << 32) | (used + 1);
            current = self.state.cmpxchgWeak(current, next, .monotonic, .monotonic) orelse return true;
        }
    }
};

pub const Controls = struct {
    /// The documents the role may run, in canonical form; null is any.
    allowed: ?std.StringArrayHashMapUnmanaged(void) = null,
    introspection: bool = true,
    limits: Limits = .{},
    window: ?*Window = null,

    pub fn allows(self: Controls, arena: std.mem.Allocator, document: *const ast.Document) std.mem.Allocator.Error!bool {
        const allowed = self.allowed orelse return true;
        return allowed.contains(try canonical(arena, document));
    }

    /// Counts one operation against the role's rate.
    pub fn admit(self: Controls, now_ms: i64) bool {
        const limit = self.limits.requests_per_minute orelse return true;
        const window = self.window orelse return true;
        return window.take(@truncate(@as(u64, @intCast(@divFloor(now_ms, 60_000)))), limit);
    }

    pub const Refusal = enum { introspection, depth, nodes };

    /// What the resolved operation breaks, if anything. Fragments are spread,
    /// so every alias and repeat counts.
    pub fn check(self: Controls, fields: []const ast.Field) ?Refusal {
        var nodes: u64 = 0;
        for (fields) |field| {
            if (std.mem.eql(u8, field.name, "__schema") or std.mem.eql(u8, field.name, "__type")) {
                if (!self.introspection) return .introspection;
                continue;
            }
            // Federation's `_service` answers the whole schema as text.
            if (std.mem.eql(u8, field.name, "_service") and !self.introspection) return .introspection;
            if (self.limits.depth) |limit| if (depth(field) > limit) return .depth;
            nodes +|= count(field) *| batched(field);
        }
        if (self.limits.nodes) |limit| if (nodes > limit) return .nodes;
        return null;
    }
};

/// `_entities` reads a row for each representation, as so many aliases would.
fn batched(field: ast.Field) u64 {
    if (!std.mem.eql(u8, field.name, "_entities")) return 1;
    for (field.arguments) |argument| if (argument.value == .list) return @max(1, argument.value.list.len);
    return 1;
}

fn depth(field: ast.Field) u32 {
    var below: u32 = 0;
    for (field.selection_set) |child| below = @max(below, depth(child));
    return below + 1;
}

fn count(field: ast.Field) u64 {
    var total: u64 = 1;
    for (field.selection_set) |child| total += count(child);
    return total;
}

/// A document as the allowlist compares it: its structure, without layout and
/// without `__typename`, which clients add on their own.
pub fn canonical(arena: std.mem.Allocator, document: *const ast.Document) std.mem.Allocator.Error![]const u8 {
    const operations = try arena.dupe(ast.Operation, document.operations);
    for (operations) |*operation| operation.selection_set = try stripped(arena, operation.selection_set);
    const fragments = try arena.dupe(ast.FragmentDefinition, document.fragments);
    for (fragments) |*fragment| fragment.selection_set = try stripped(arena, fragment.selection_set);
    return std.json.Stringify.valueAlloc(arena, ast.Document{ .operations = operations, .fragments = fragments }, .{});
}

fn stripped(arena: std.mem.Allocator, selections: []const ast.Selection) std.mem.Allocator.Error![]const ast.Selection {
    var out: std.ArrayListUnmanaged(ast.Selection) = .empty;
    for (selections) |selection| {
        var copy = selection;
        switch (copy) {
            .field => |*field| {
                if (std.mem.eql(u8, field.name, "__typename")) continue;
                field.selection_set = try stripped(arena, field.selection_set);
            },
            .inline_fragment => |*fragment| fragment.selection_set = try stripped(arena, fragment.selection_set),
            .fragment_spread => {},
        }
        try out.append(arena, copy);
    }
    return out.items;
}

/// Gives each role its controls. A name no role has is a mistake, not a rule
/// that never applies.
pub fn apply(arena: std.mem.Allocator, registry: *roles.Registry, metadata: schema.metadata.Metadata) Error!void {
    for (metadata.introspection_disabled) |name| if (!registry.contains(name)) return error.InvalidApiControls;
    for (metadata.limits.roles.map.keys()) |name| if (!registry.contains(name)) return error.InvalidApiControls;
    var documents: std.ArrayListUnmanaged(struct { text: []const u8, roles: ?[]const []const u8 }) = .empty;
    for (metadata.allowlist orelse &.{}) |entry| {
        const document = graphql_parser.parse(arena, entry.query) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidApiControls;
        for (entry.roles orelse &.{}) |name| if (!registry.contains(name)) return error.InvalidApiControls;
        try documents.append(arena, .{ .text = try canonical(arena, &document), .roles = entry.roles });
    }
    var iterator = registry.iterator();
    while (iterator.next()) |found| {
        const name = found.key_ptr.*;
        var controls: Controls = .{};
        for (metadata.introspection_disabled) |disabled| {
            if (std.mem.eql(u8, disabled, name)) controls.introspection = false;
        }
        const own = metadata.limits.roles.map.get(name) orelse Limits{};
        inline for (comptime std.meta.fieldNames(Limits)) |name_| {
            const value = @field(own, name_) orelse @field(metadata.limits.global, name_);
            if (value == 0) return error.InvalidApiControls;
            @field(controls.limits, name_) = value;
        }
        if (controls.limits.requests_per_minute != null) {
            controls.window = try arena.create(Window);
            controls.window.?.* = .{};
        }
        if (metadata.allowlist != null) {
            controls.allowed = .empty;
            for (documents.items) |document| {
                const listed = if (document.roles) |named| for (named) |other| {
                    if (std.mem.eql(u8, other, name)) break true;
                } else false else true;
                if (listed) try controls.allowed.?.put(arena, document.text, {});
            }
        }
        found.value_ptr.controls = controls;
        if (found.value_ptr.backend) |backend| {
            const copy = try arena.create(roles.Role);
            copy.* = backend.*;
            copy.controls = controls;
            found.value_ptr.backend = copy;
        }
    }
}

test "a document matches by structure, and __typename is not part of it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listed = try graphql_parser.parse(a, "query All { item(limit: 2) { id name } }");
    const cases = [_]struct { []const u8, bool }{
        .{ "query All{item(limit:2){id,name}}", true },
        .{ "query All { item(limit: 2) { __typename id name } }", true },
        .{ "query Other { item(limit: 2) { id name } }", false },
        .{ "query All { item(limit: 2) { name id } }", false },
        .{ "query All { item(limit: 2) { x: id name } }", false },
        .{ "query All { item(limit: 3) { id name } }", false },
    };
    const want = try canonical(a, &listed);
    for (cases) |case| {
        const found = try graphql_parser.parse(a, case[0]);
        try std.testing.expectEqual(case[1], std.mem.eql(u8, want, try canonical(a, &found)));
    }
}

test "a rate window admits its limit each minute" {
    var window: Window = .{};
    try std.testing.expect(window.take(7, 2) and window.take(7, 2) and !window.take(7, 2));
    try std.testing.expect(window.take(8, 2));
}
