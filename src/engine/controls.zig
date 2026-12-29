//! Per-role API controls: which documents may run, whether the schema can be
//! read, and how large and how frequent requests may be. The administrator is
//! exempt. Request counts live in the database: see `rate_store`.
const std = @import("std");
const json = @import("json");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");
const roles = @import("roles.zig");

const ast = graphql_parser.ast;
pub const Limits = schema.metadata.Limits;

pub const Error = std.mem.Allocator.Error || error{InvalidApiControls};

/// A role's budget, and what this process knows of it.
pub const Rate = struct {
    role: []const u8,
    limit: u32,
    outage: Outage,
    /// Session variables, or `ip`, whose values each have a budget; empty for
    /// one the whole role shares.
    key: []const []const u8 = &.{},
    /// The database said nothing is left before this, on the monotonic clock.
    spent_until_ms: std.atomic.Value(i64) = .init(0),
    /// The last monotonic minute in which dead counters were removed.
    pruned: std.atomic.Value(i64) = .init(-1),

    pub const Outage = @FieldType(@FieldType(schema.metadata.Metadata, "limits"), "outage");
};

pub const Controls = struct {
    /// The documents the role may run, in canonical form; null is any.
    allowed: ?std.StringArrayHashMapUnmanaged(void) = null,
    introspection: bool = true,
    limits: Limits = .{},
    rate: ?*Rate = null,

    pub fn allows(self: Controls, arena: std.mem.Allocator, document: *const ast.Document) std.mem.Allocator.Error!bool {
        const allowed = self.allowed orelse return true;
        return allowed.contains(try canonical(arena, document));
    }

    pub const Refusal = enum { introspection, depth, nodes, objects };

    /// What the resolved operation breaks, if anything. Fragments are spread,
    /// so every alias and repeat counts.
    pub fn check(self: Controls, fields: []const ast.Field) ?Refusal {
        var nodes: u64 = 0;
        var selected: u64 = 0;
        for (fields) |field| {
            if (std.mem.eql(u8, field.name, "__schema") or std.mem.eql(u8, field.name, "__type")) {
                if (!self.introspection) return .introspection;
                continue;
            }
            // Federation's `_service` answers the whole schema as text.
            if (std.mem.eql(u8, field.name, "_service") and !self.introspection) return .introspection;
            if (self.limits.depth) |limit| if (depth(field) > limit) return .depth;
            nodes +|= count(field) *| batched(field);
            selected +|= objects(field) *| batched(field);
        }
        if (self.limits.nodes) |limit| if (nodes > limit) return .nodes;
        if (self.limits.objects) |limit| if (selected > limit) return .objects;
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

/// Fields with a selection, which answer objects.
fn objects(field: ast.Field) u64 {
    var total: u64 = @intFromBool(field.selection_set.len != 0);
    for (field.selection_set) |child| total += objects(child);
    return total;
}

/// A document as the allowlist compares it: its structure, without layout and
/// without `__typename`, which clients add on their own.
pub fn canonical(arena: std.mem.Allocator, document: *const ast.Document) std.mem.Allocator.Error![]const u8 {
    const operations = try arena.dupe(ast.Operation, document.operations);
    for (operations) |*operation| operation.selection_set = try stripped(arena, operation.selection_set);
    const fragments = try arena.dupe(ast.FragmentDefinition, document.fragments);
    for (fragments) |*fragment| fragment.selection_set = try stripped(arena, fragment.selection_set);
    return json.text(arena, ast.Document{ .operations = operations, .fragments = fragments });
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
            if (comptime !std.mem.eql(u8, name_, "rate_key")) {
                const value = @field(own, name_) orelse @field(metadata.limits.global, name_);
                if (value == 0) return error.InvalidApiControls;
                @field(controls.limits, name_) = value;
            }
        }
        for ([_]Limits{ own, metadata.limits.global }) |given| if (given.rate_key != null and given.requests_per_minute == null)
            return error.InvalidApiControls;
        // The key is that of the number it stands beside.
        controls.limits.rate_key = try rateKey(arena, if (own.requests_per_minute != null) own.rate_key else metadata.limits.global.rate_key);
        if (controls.limits.requests_per_minute) |limit| {
            controls.rate = try arena.create(Rate);
            controls.rate.?.* = .{ .role = name, .limit = limit, .outage = metadata.limits.outage, .key = controls.limits.rate_key orelse &.{} };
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

/// In lower case, as session variables are read.
fn rateKey(arena: std.mem.Allocator, declared: ?[]const []const u8) Error!?[]const []const u8 {
    const names = declared orelse return null;
    if (names.len == 0) return error.InvalidApiControls;
    const out = try arena.alloc([]const u8, names.len);
    for (names, out) |name, *lower| {
        lower.* = try std.ascii.allocLowerString(arena, name);
        if (!std.mem.eql(u8, lower.*, "ip") and !std.mem.startsWith(u8, lower.*, "x-hasura-")) return error.InvalidApiControls;
    }
    return out;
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
