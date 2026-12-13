//! Roles composed of other roles, as v2's inherited roles.
//!
//! Where the parents scope a table's rows alike, their grants simply add up.
//! Where they differ, reads see a row any parent admits, and a column only on
//! the rows of a parent that grants it; writes stay those of the one write
//! grant, with its own columns and scope.
const std = @import("std");
const schema = @import("schema");
const Grant = schema.metadata.SelectGrant;
const Declaration = schema.metadata.Role;
const Inherited = schema.metadata.InheritedRole;

pub const Error = std.mem.Allocator.Error || error{ InvalidRole, DuplicateRole, InvalidGrant };

/// `declared` followed by one declaration per inherited role.
pub fn expand(arena: std.mem.Allocator, declared: []const Declaration, inherited: []const Inherited) Error![]const Declaration {
    // Only composition may state what a role reads through its parents.
    for (declared) |role| for (role.select) |grant| if (grant.reads != null) return error.InvalidGrant;
    if (inherited.len == 0) return declared;
    var out: std.ArrayListUnmanaged(Declaration) = .empty;
    try out.appendSlice(arena, declared);
    for (inherited) |role| {
        var leaves: std.StringArrayHashMapUnmanaged(Declaration) = .empty;
        try collect(arena, &leaves, declared, inherited, role, 0);
        var tables: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(Grant)) = .empty;
        var functions: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (leaves.values()) |leaf| {
            for (leaf.select) |grant| {
                const entry = try tables.getOrPut(arena, grant.collection);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(arena, grant);
            }
            for (leaf.functions) |name| try functions.put(arena, name, {});
        }
        const grants = try arena.alloc(Grant, tables.count());
        for (tables.values(), grants) |parents, *grant| grant.* = try merge(arena, parents.items);
        try out.append(arena, .{ .name = role.name, .select = grants, .functions = functions.keys() });
    }
    return out.items;
}

fn collect(
    arena: std.mem.Allocator,
    leaves: *std.StringArrayHashMapUnmanaged(Declaration),
    declared: []const Declaration,
    inherited: []const Inherited,
    role: Inherited,
    depth: usize,
) Error!void {
    if (depth > 16 or role.roles.len == 0) return error.InvalidRole;
    for (declared) |other| if (std.mem.eql(u8, other.name, role.name)) return error.DuplicateRole;
    next: for (role.roles) |parent| {
        for (declared) |other| if (std.mem.eql(u8, other.name, parent)) {
            try leaves.put(arena, parent, other);
            continue :next;
        };
        for (inherited) |other| if (std.mem.eql(u8, other.name, parent)) {
            try collect(arena, leaves, declared, inherited, other, depth + 1);
            continue :next;
        };
        return error.InvalidRole;
    }
}

fn writes(grant: Grant) bool {
    return grant.insert_columns != null or grant.update_columns != null or grant.allow_delete;
}

fn text(arena: std.mem.Allocator, value: anytype) Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{}) catch return error.OutOfMemory;
}

/// Which rows a grant reaches.
fn scope(arena: std.mem.Allocator, grant: Grant) Error![]const u8 {
    return text(arena, .{ grant.row_filter, grant.predicate, grant.owner });
}

/// What a grant writes, and on which rows.
fn writing(arena: std.mem.Allocator, grant: Grant) Error![]const u8 {
    var copy = grant;
    copy.columns = &.{};
    copy.relationships = &.{};
    copy.allow_aggregates = false;
    copy.limit = null;
    return text(arena, copy);
}

fn merge(arena: std.mem.Allocator, parents: []const Grant) Error!Grant {
    if (parents.len == 1) return parents[0];
    // Writes come from the parents that have them, only if they agree.
    var writer: ?Grant = null;
    for (parents) |parent| {
        if (!writes(parent)) continue;
        if (writer) |found| {
            if (!std.mem.eql(u8, try writing(arena, found), try writing(arena, parent))) {
                writer = null;
                break;
            }
        } else writer = parent;
    }
    var readers: std.ArrayListUnmanaged(Grant) = .empty;
    for (parents) |parent| if (parent.columns.len != 0) try readers.append(arena, parent);
    if (readers.items.len == 0) return writer orelse parents[0];

    const rows = try scope(arena, writer orelse readers.items[0]);
    for (readers.items) |reader| {
        if (!std.mem.eql(u8, rows, try scope(arena, reader))) break;
    } else {
        // One row scope: every column is visible on every row the role reaches.
        var merged = writer orelse readers.items[0];
        const added = try addUp(arena, readers.items);
        merged.columns = added.columns;
        merged.relationships = added.relationships;
        merged.allow_aggregates = added.allow_aggregates;
        merged.limit = added.limit;
        return merged;
    }
    // Writes keep their own columns, so a caller's filter cannot probe a
    // column it sees on only some rows.
    var out: Grant = writer orelse .{ .collection = parents[0].collection, .columns = &.{} };
    out.reads = readers.items;
    return out;
}

/// The union of what grants allow to be read. The largest row limit stated
/// wins, as in v2.
pub fn addUp(arena: std.mem.Allocator, grants: []const Grant) std.mem.Allocator.Error!Grant {
    var columns: std.StringArrayHashMapUnmanaged(void) = .empty;
    var relationships: std.StringArrayHashMapUnmanaged(void) = .empty;
    var out: Grant = .{ .collection = grants[0].collection, .columns = &.{} };
    for (grants) |grant| {
        for (grant.columns) |name| try columns.put(arena, name, {});
        for (grant.relationships) |name| try relationships.put(arena, name, {});
        out.allow_aggregates = out.allow_aggregates or grant.allow_aggregates;
        if (grant.limit) |limit| out.limit = @max(out.limit orelse 0, limit);
    }
    out.columns = columns.keys();
    out.relationships = relationships.keys();
    return out;
}

test "grants on one row scope add up, and differing ones are read through" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const titles: Declaration = .{ .name = "titles", .select = &.{.{ .collection = "doc", .columns = &.{"title"}, .limit = 3 }} };
    const bodies: Declaration = .{ .name = "bodies", .select = &.{.{ .collection = "doc", .columns = &.{"body"} }} };
    const scoped: Declaration = .{ .name = "scoped", .select = &.{.{ .collection = "doc", .columns = &.{"id"}, .row_filter = .{ .map = try .init(a, &.{"open"}, &.{.{ .bool = true }}) } }} };
    const out = try expand(a, &.{ titles, bodies, scoped }, &.{
        .{ .name = "both", .roles = &.{ "titles", "bodies" } },
        .{ .name = "mixed", .roles = &.{ "both", "scoped" } },
    });
    const both = out[3].select[0];
    try std.testing.expect(both.reads == null and both.columns.len == 2 and both.limit.? == 3);
    const mixed = out[4].select[0];
    try std.testing.expect(mixed.reads.?.len == 3 and mixed.columns.len == 0);
    try std.testing.expectError(error.InvalidRole, expand(a, &.{titles}, &.{.{ .name = "loop", .roles = &.{"loop"} }}));
    try std.testing.expectError(error.InvalidRole, expand(a, &.{titles}, &.{.{ .name = "x", .roles = &.{"missing"} }}));
    try std.testing.expectError(error.DuplicateRole, expand(a, &.{titles}, &.{.{ .name = "titles", .roles = &.{"titles"} }}));
}
