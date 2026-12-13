const std = @import("std");
const ast = @import("ast.zig");

pub const Error = std.mem.Allocator.Error || error{ ConflictingFields, SelectionTooDeep };

const Group = struct {
    first: ast.Field,
    children: std.ArrayListUnmanaged(ast.Field) = .empty,
};

/// Collects fields by response key in document order. Mutation roots use this
/// same order, so repeated selections of one response key execute once.
pub fn merge(allocator: std.mem.Allocator, fields: []const ast.Field, depth: usize) Error![]const ast.Field {
    if (depth >= 64) return error.SelectionTooDeep;
    var groups: std.StringArrayHashMapUnmanaged(Group) = .{};
    defer {
        for (groups.values()) |*group| group.children.deinit(allocator);
        groups.deinit(allocator);
    }
    for (fields) |field| {
        const entry = try groups.getOrPut(allocator, field.responseKey());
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
        if (group.children.items.len > 0) field.selection_set = try merge(allocator, group.children.items, depth + 1);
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
