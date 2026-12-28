const std = @import("std");
const ast = @import("ast.zig");
const refusal = @import("refusal.zig");

const Place = refusal.Place;
const Reasons = refusal.Reasons;

pub const Error = std.mem.Allocator.Error || error{ ConflictingFields, SelectionTooDeep, DocumentTooComplex };

/// Bounds recursion over selections.
pub const max_depth = 64;
/// Comparisons of the arguments of fields asked for twice. Names may come in
/// any order, so two long lists of them can take their product.
pub const max_comparisons = 1_000_000;

/// The types a value can be more than one of: a fragment on one may hold for
/// some values and not others.
pub const Polymorphic = std.StringHashMapUnmanaged(void);

const Group = struct {
    first: ast.Field,
    children: std.ArrayListUnmanaged(ast.Field) = .empty,
};

/// The response key, with the conditions that may not hold. Fields under
/// different ones may answer for different types, so they are not one field.
fn groupKey(allocator: std.mem.Allocator, field: ast.Field, polymorphic: ?*const Polymorphic) Error![]const u8 {
    const some = polymorphic orelse return field.responseKey();
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    for (field.fragment_types) |name| {
        if (some.contains(name)) try names.append(allocator, name);
    }
    if (names.items.len == 0) return field.responseKey();
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var key: std.ArrayListUnmanaged(u8) = .empty;
    try key.appendSlice(allocator, field.responseKey());
    for (names.items, 0..) |name, index| {
        if (index != 0 and std.mem.eql(u8, name, names.items[index - 1])) continue;
        try key.append(allocator, '|');
        try key.appendSlice(allocator, name);
    }
    return key.toOwnedSlice(allocator);
}

/// Collects fields by response key in document order. Mutation roots use this
/// same order, so repeated selections of one response key execute once. `at` is
/// the selection set they stand in.
pub fn merge(reasons: Reasons, fields: []const ast.Field, polymorphic: ?*const Polymorphic, at: *const Place) Error![]const ast.Field {
    var merging: Merging = .{ .reasons = reasons, .polymorphic = polymorphic };
    return merging.selections(fields, at, 0);
}

const Merging = struct {
    reasons: Reasons,
    polymorphic: ?*const Polymorphic,
    comparing: Comparing = .{},

    fn selections(self: *Merging, fields: []const ast.Field, at: *const Place, depth: usize) Error![]const ast.Field {
        if (depth >= max_depth) return self.reasons.refuse(error.SelectionTooDeep, at, "the request is deeper than {d} levels", .{max_depth});
        const arena = self.reasons.arena;
        var groups: std.StringArrayHashMapUnmanaged(Group) = .{};
        for (fields) |field| {
            const entry = try groups.getOrPut(arena, try groupKey(arena, field, self.polymorphic));
            if (entry.found_existing) {
                const first = entry.value_ptr.first;
                if (!std.mem.eql(u8, first.name, field.name))
                    return self.reasons.refuse(error.ConflictingFields, at, "selection of both '{s}' and '{s}' specify the same response name, '{s}'", .{ first.name, field.name, field.responseKey() });
                if (!try self.comparing.sameArguments(first.written, field.written))
                    return self.reasons.refuse(error.ConflictingFields, at, "inconsistent arguments between multiple selections of field '{s}'", .{field.name});
            } else {
                entry.value_ptr.* = .{ .first = field };
            }
            entry.value_ptr.first.selected_children = entry.value_ptr.first.hasSelection() or field.hasSelection();
            try entry.value_ptr.children.appendSlice(arena, field.selection_set);
        }

        const out = try arena.alloc(ast.Field, groups.count());
        for (groups.values(), out) |group, *field| {
            field.* = group.first;
            if (group.children.items.len == 0) continue;
            const place = at.field(field.name);
            const inside = place.field("selectionSet");
            field.selection_set = try self.selections(group.children.items, &inside, depth + 1);
        }
        return out;
    }
};

const Comparing = struct {
    left: usize = max_comparisons,

    fn spend(self: *Comparing) Error!void {
        if (self.left == 0) return error.DocumentTooComplex;
        self.left -= 1;
    }

    fn sameArguments(self: *Comparing, left: []const ast.Argument, right: []const ast.Argument) Error!bool {
        return self.sameNamed(ast.Argument, left, right);
    }

    /// Each of `left` is in `right`, looked for first where it stands in `left`.
    fn sameNamed(self: *Comparing, comptime T: type, left: []const T, right: []const T) Error!bool {
        if (left.len != right.len) return false;
        for (left, right, 0..) |entry, beside, index| {
            try self.spend();
            if (std.mem.eql(u8, entry.name, beside.name) and try self.sameValue(entry.value, beside.value)) continue;
            for (right, 0..) |other, at| {
                if (at == index) continue;
                try self.spend();
                if (std.mem.eql(u8, entry.name, other.name) and try self.sameValue(entry.value, other.value)) break;
            } else return false;
        }
        return true;
    }

    fn sameValue(self: *Comparing, left: ast.Value, right: ast.Value) Error!bool {
        if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
        return switch (left) {
            .int => |value| value == right.int,
            .float => |value| value == right.float,
            .decimal => |value| std.mem.eql(u8, value, right.decimal),
            .boolean => |value| value == right.boolean,
            .string => |value| std.mem.eql(u8, value, right.string),
            .enum_ => |value| std.mem.eql(u8, value, right.enum_),
            .variable => |value| std.mem.eql(u8, value, right.variable),
            .null_ => true,
            .list => |items| blk: {
                if (items.len != right.list.len) break :blk false;
                for (items, right.list) |item, other| {
                    try self.spend();
                    if (!try self.sameValue(item, other)) break :blk false;
                }
                break :blk true;
            },
            .object => |fields| self.sameNamed(ast.ObjectField, fields, right.object),
        };
    }
};
