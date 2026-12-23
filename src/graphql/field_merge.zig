const std = @import("std");
const ast = @import("ast.zig");

pub const Error = std.mem.Allocator.Error || error{ ConflictingFields, SelectionTooDeep };

const Group = struct {
    first: ast.Field,
    children: std.ArrayListUnmanaged(ast.Field) = .empty,
};

/// Says whether a fragment condition may hold for some values and not others.
pub const Polymorphic = struct {
    context: *const anyopaque,
    is: *const fn (*const anyopaque, []const u8) bool,
};

/// The response key, with the conditions that may not hold. Fields under
/// different ones may answer for different types, so they are not one field.
fn groupKey(allocator: std.mem.Allocator, field: ast.Field, polymorphic: ?Polymorphic) Error![]const u8 {
    const asked = polymorphic orelse return field.responseKey();
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    for (field.fragment_types) |name| {
        if (asked.is(asked.context, name)) try names.append(allocator, name);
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
/// same order, so repeated selections of one response key execute once.
pub fn merge(allocator: std.mem.Allocator, fields: []const ast.Field, depth: usize, polymorphic: ?Polymorphic) Error![]const ast.Field {
    if (depth >= 64) return error.SelectionTooDeep;
    var groups: std.StringArrayHashMapUnmanaged(Group) = .{};
    defer {
        for (groups.values()) |*group| group.children.deinit(allocator);
        groups.deinit(allocator);
    }
    for (fields) |field| {
        const entry = try groups.getOrPut(allocator, try groupKey(allocator, field, polymorphic));
        if (entry.found_existing) {
            const first = entry.value_ptr.first;
            if (!std.mem.eql(u8, first.name, field.name) or !sameArguments(first.original_arguments, field.original_arguments))
                return error.ConflictingFields;
        } else {
            entry.value_ptr.* = .{ .first = field };
        }
        entry.value_ptr.first.selected_children = entry.value_ptr.first.hasSelection() or field.hasSelection();
        try entry.value_ptr.children.appendSlice(allocator, field.selection_set);
    }

    const out = try allocator.alloc(ast.Field, groups.count());
    errdefer allocator.free(out);
    for (groups.values(), out) |group, *field| {
        field.* = group.first;
        if (group.children.items.len > 0) field.selection_set = try merge(allocator, group.children.items, depth + 1, polymorphic);
    }
    return out;
}

fn sameArguments(left: []const ast.Argument, right: []const ast.Argument) bool {
    if (left.len != right.len) return false;
    for (left) |arg| {
        for (right) |other| {
            if (std.mem.eql(u8, arg.name, other.name) and sameValue(arg.value, other.value)) break;
        } else return false;
    }
    return true;
}

fn sameValue(left: ast.Value, right: ast.Value) bool {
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
                if (!sameValue(item, other)) break :blk false;
            }
            break :blk true;
        },
        .object => |fields| blk: {
            if (fields.len != right.object.len) break :blk false;
            for (fields) |field| {
                for (right.object) |other| {
                    if (std.mem.eql(u8, field.name, other.name) and sameValue(field.value, other.value)) break;
                } else break :blk false;
            }
            break :blk true;
        },
    };
}
