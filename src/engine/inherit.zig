//! Roles composed of other roles, as v2's inherited roles.
//!
//! Where the parents scope a table's rows alike, their reads simply add up.
//! Where they differ, reads see a row any parent admits, and a column only on
//! the rows of a parent that grants it. A role gets an insert, update or delete
//! when every parent that has it states it alike, as in v2.
const std = @import("std");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");
const Place = graphql_parser.Place;
const Reasons = graphql_parser.Reasons;
const Grant = schema.metadata.SelectGrant;
const Declaration = schema.metadata.Role;
const Inherited = schema.metadata.InheritedRole;

pub const Error = std.mem.Allocator.Error || error{ InvalidRole, DuplicateRole, InvalidGrant };

/// Of roles that inherit from roles that inherit.
const max_depth = 16;

/// `declared` followed by one declaration per inherited role.
pub fn expand(arena: std.mem.Allocator, declared: []const Declaration, inherited: []const Inherited, reasons: Reasons) Error![]const Declaration {
    const top: Place = .{};
    const roles = top.field("roles");
    // Only composition may state what a role reads through its parents.
    for (declared) |role| for (role.select) |grant| if (grant.reads != null) {
        const at = roles.field(role.name);
        const here = at.field(grant.collection);
        return reasons.refuse(error.InvalidGrant, &here.field("reads"), "there is no such key", .{});
    };
    if (inherited.len == 0) return declared;
    var out: std.ArrayListUnmanaged(Declaration) = .empty;
    try out.appendSlice(arena, declared);
    const listed = top.field("inherited_roles");
    for (inherited, 0..) |role, index| {
        for (inherited[0..index]) |earlier| if (std.mem.eql(u8, earlier.name, role.name)) {
            const at = listed.item(index);
            return reasons.refuse(error.DuplicateRole, &at.field("name"), "'{s}' is declared twice", .{role.name});
        };
        var leaves: std.StringArrayHashMapUnmanaged(Declaration) = .empty;
        try collect(arena, &leaves, declared, inherited, index, 0, reasons);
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
        var grants: std.ArrayListUnmanaged(Grant) = .empty;
        for (tables.values()) |parents| if (try merge(arena, parents.items)) |grant| try grants.append(arena, grant);
        try out.append(arena, .{ .name = role.name, .select = grants.items, .functions = functions.keys() });
    }
    return out.items;
}

fn collect(
    arena: std.mem.Allocator,
    leaves: *std.StringArrayHashMapUnmanaged(Declaration),
    declared: []const Declaration,
    inherited: []const Inherited,
    index: usize,
    depth: usize,
    reasons: Reasons,
) Error!void {
    const role = inherited[index];
    const top: Place = .{};
    const listed = top.field("inherited_roles");
    const at = listed.item(index);
    const parents = at.field("roles");
    if (role.roles.len == 0) return reasons.refuse(error.InvalidRole, &parents, "expected at least one role", .{});
    if (depth > max_depth) return reasons.refuse(error.InvalidRole, &parents, "they lead back to '{s}', or through more than {d} others", .{ role.name, max_depth });
    for (declared) |other| if (std.mem.eql(u8, other.name, role.name))
        return reasons.refuse(error.DuplicateRole, &at.field("name"), "'{s}' is declared in 'roles' too", .{role.name});
    next: for (role.roles) |parent| {
        for (declared) |other| if (std.mem.eql(u8, other.name, parent)) {
            try leaves.put(arena, parent, other);
            continue :next;
        };
        for (inherited, 0..) |other, position| if (std.mem.eql(u8, other.name, parent)) {
            try collect(arena, leaves, declared, inherited, position, depth + 1, reasons);
            continue :next;
        };
        return reasons.refuse(error.InvalidRole, &parents, "'{s}' is no role", .{parent});
    }
}

fn text(arena: std.mem.Allocator, value: anytype) Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{}) catch return error.OutOfMemory;
}

/// Which rows a grant reads.
fn scope(arena: std.mem.Allocator, grant: Grant) Error![]const u8 {
    return text(arena, .{ grant.predicate, grant.owner });
}

/// A grant's rows and nothing it writes.
fn reading(grant: Grant) Grant {
    return .{ .collection = grant.collection, .columns = &.{}, .predicate = grant.predicate, .owner = grant.owner };
}

const Operation = enum { insert, update, delete };

fn has(grant: Grant, operation: Operation) bool {
    return switch (operation) {
        .insert => grant.insert_columns != null,
        .update => grant.update_columns != null,
        .delete => grant.allow_delete,
    };
}

/// The write's own rows, where stated.
fn own(grant: Grant, operation: Operation) ?std.json.Value {
    return switch (operation) {
        .insert => grant.insert_scope,
        .update => grant.update_filter,
        .delete => grant.delete_filter,
    };
}

fn sorted(arena: std.mem.Allocator, names: []const []const u8) Error![]const []const u8 {
    const out = try arena.dupe([]const u8, names);
    std.mem.sort([]const u8, out, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return out;
}

/// Everything that decides what one operation does.
fn stated(arena: std.mem.Allocator, grant: Grant, operation: Operation) Error![]const u8 {
    const rows = if (own(grant, operation)) |value| try text(arena, value) else try scope(arena, grant);
    return switch (operation) {
        .insert => text(arena, .{
            rows,                      try sorted(arena, grant.insert_columns.?), grant.allow_explicit_owner,
            grant.insert_predicate,    grant.insert_presets,                      grant.insert_session_presets,
            grant.insert_backend_only, grant.insert_validation,
        }),
        .update => text(arena, .{
            rows,                         try sorted(arena, grant.update_columns.?),
            grant.update_predicate,       grant.update_presets,
            grant.update_session_presets, grant.update_backend_only,
            grant.update_validation,
        }),
        .delete => text(arena, .{ rows, grant.delete_backend_only, grant.delete_validation }),
    };
}

/// The parent to take an operation from: the first that has it, if all agree.
fn agreed(arena: std.mem.Allocator, parents: []const Grant, operation: Operation) Error!?Grant {
    var found: ?Grant = null;
    for (parents) |parent| {
        if (!has(parent, operation)) continue;
        if (found) |first| {
            if (!std.mem.eql(u8, try stated(arena, first, operation), try stated(arena, parent, operation))) return null;
        } else found = parent;
    }
    return found;
}

fn common(arena: std.mem.Allocator, a: []const []const u8, b: []const []const u8) Error![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (a) |name| for (b) |other| if (std.mem.eql(u8, name, other)) {
        try out.append(arena, name);
        break;
    };
    return out.items;
}

/// Null when the parents leave the table with nothing: they only write it, and
/// disagree on how.
fn merge(arena: std.mem.Allocator, parents: []const Grant) Error!?Grant {
    if (parents.len == 1) return parents[0];
    // A write without rows of its own takes the read scope, which the result
    // has only one of.
    var sources: std.enums.EnumArray(Operation, ?Grant) = .initFill(null);
    var shared: ?Grant = null;
    for (std.enums.values(Operation)) |operation| {
        const source = try agreed(arena, parents, operation) orelse continue;
        if (own(source, operation) == null) {
            if (shared) |other| {
                if (!std.mem.eql(u8, try scope(arena, other), try scope(arena, source))) continue;
            } else shared = source;
        }
        sources.set(operation, source);
    }
    var readers: std.ArrayListUnmanaged(Grant) = .empty;
    for (parents) |parent| if (parent.columns.len != 0) try readers.append(arena, parent);

    var out = reading(shared orelse if (readers.items.len != 0) readers.items[0] else parents[0]);
    const rows = try scope(arena, out);
    for (readers.items) |reader| {
        if (!std.mem.eql(u8, rows, try scope(arena, reader))) break;
    } else {
        // One row scope: every column is visible on every row the role reaches.
        if (readers.items.len != 0) {
            const added = try addUp(arena, readers.items);
            out.columns = added.columns;
            out.relationships = added.relationships;
            out.allow_aggregates = added.allow_aggregates;
            out.limit = added.limit;
            out.query_root_fields = added.query_root_fields;
            out.subscription_root_fields = added.subscription_root_fields;
        }
        try copyWrites(&out, sources);
        return if (readers.items.len == 0 and !writes(out)) null else out;
    }
    // Writes see only what every parent they come from shows, so a caller's
    // filter cannot probe a column it sees on only some rows.
    out.reads = readers.items;
    // No write leans on a row scope of the result's own.
    if (shared == null) out = .{ .collection = out.collection, .columns = &.{}, .reads = readers.items };
    var first = true;
    for (sources.values) |source| if (source) |grant| {
        out.columns = if (first) grant.columns else try common(arena, out.columns, grant.columns);
        out.relationships = if (first) grant.relationships else try common(arena, out.relationships, grant.relationships);
        first = false;
    };
    try copyWrites(&out, sources);
    return out;
}

fn writes(grant: Grant) bool {
    return has(grant, .insert) or has(grant, .update) or has(grant, .delete);
}

fn copyWrites(out: *Grant, sources: std.enums.EnumArray(Operation, ?Grant)) Error!void {
    if (sources.get(.insert)) |from| {
        out.insert_columns = from.insert_columns;
        out.allow_explicit_owner = from.allow_explicit_owner;
        out.insert_scope = from.insert_scope;
        out.insert_predicate = from.insert_predicate;
        out.insert_presets = from.insert_presets;
        out.insert_session_presets = from.insert_session_presets;
        out.insert_backend_only = from.insert_backend_only;
        out.insert_validation = from.insert_validation;
    }
    if (sources.get(.update)) |from| {
        out.update_columns = from.update_columns;
        out.update_filter = from.update_filter;
        out.update_predicate = from.update_predicate;
        out.update_presets = from.update_presets;
        out.update_session_presets = from.update_session_presets;
        out.update_backend_only = from.update_backend_only;
        out.update_validation = from.update_validation;
    }
    if (sources.get(.delete)) |from| {
        out.allow_delete = true;
        out.delete_filter = from.delete_filter;
        out.delete_backend_only = from.delete_backend_only;
        out.delete_validation = from.delete_validation;
    }
}

/// Every query root any of the grants offers.
fn rootUnion(arena: std.mem.Allocator, grants: []const Grant, comptime which: []const u8) std.mem.Allocator.Error!?[]const schema.metadata.QueryRoot {
    var found = std.enums.EnumArray(schema.metadata.QueryRoot, bool).initFill(false);
    for (grants) |grant| for (@field(grant, which) orelse return null) |root| found.set(root, true);
    var out: std.ArrayListUnmanaged(schema.metadata.QueryRoot) = .empty;
    for (std.enums.values(schema.metadata.QueryRoot)) |root| if (found.get(root)) try out.append(arena, root);
    return out.items;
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
    out.query_root_fields = try rootUnion(arena, grants, "query_root_fields");
    out.subscription_root_fields = try rootUnion(arena, grants, "subscription_root_fields");
    return out;
}

test "grants on one row scope add up, and differing ones are read through" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const titles: Declaration = .{ .name = "titles", .select = &.{.{ .collection = "doc", .columns = &.{"title"}, .limit = 3 }} };
    const bodies: Declaration = .{ .name = "bodies", .select = &.{.{ .collection = "doc", .columns = &.{"body"} }} };
    const scoped: Declaration = .{ .name = "scoped", .select = &.{.{ .collection = "doc", .columns = &.{"id"}, .predicate = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"open\":{\"_eq\":true}}", .{}) }} };
    const out = try expand(a, &.{ titles, bodies, scoped }, &.{
        .{ .name = "both", .roles = &.{ "titles", "bodies" } },
        .{ .name = "mixed", .roles = &.{ "both", "scoped" } },
    }, .none);
    const both = out[3].select[0];
    try std.testing.expect(both.reads == null and both.columns.len == 2 and both.limit.? == 3);
    const mixed = out[4].select[0];
    try std.testing.expect(mixed.reads.?.len == 3 and mixed.columns.len == 0);
    try std.testing.expectError(error.InvalidRole, expand(a, &.{titles}, &.{.{ .name = "loop", .roles = &.{"loop"} }}, .none));
    try std.testing.expectError(error.InvalidRole, expand(a, &.{titles}, &.{.{ .name = "x", .roles = &.{"missing"} }}, .none));
    try std.testing.expectError(error.DuplicateRole, expand(a, &.{titles}, &.{.{ .name = "titles", .roles = &.{"titles"} }}, .none));
}

test "each write comes from the parents that have it, only if they agree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all: std.json.Value = .{ .object = .empty };
    const titles: Declaration = .{ .name = "titles", .select = &.{.{ .collection = "doc", .columns = &.{"title"}, .predicate = all, .update_columns = &.{"title"} }} };
    const bodies: Declaration = .{ .name = "bodies", .select = &.{.{ .collection = "doc", .columns = &.{"body"}, .predicate = all, .allow_delete = true }} };
    const editors: Declaration = .{ .name = "editors", .select = &.{.{ .collection = "doc", .columns = &.{}, .predicate = all, .update_columns = &.{"body"} }} };
    const out = try expand(a, &.{ titles, bodies, editors }, &.{
        .{ .name = "split", .roles = &.{ "titles", "bodies" } },
        .{ .name = "torn", .roles = &.{ "titles", "editors", "bodies" } },
    }, .none);
    const split = out[3].select[0];
    try std.testing.expect(split.columns.len == 2 and split.update_columns.?.len == 1 and split.allow_delete);
    const torn = out[4].select[0];
    try std.testing.expect(torn.update_columns == null and torn.allow_delete);
}
