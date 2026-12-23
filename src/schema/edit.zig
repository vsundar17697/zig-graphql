//! Changes to parts of a metadata document, each part found by name. What the
//! result means is not looked at here: it is compiled as any other document.

const std = @import("std");
const Metadata = @import("metadata.zig").Metadata;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// One part put in place of what is there, or beside it, or taken away. A path
/// goes down by key, and in a list by the name of a member.
pub const Change = struct {
    set: ?[]const []const u8 = null,
    remove: ?[]const []const u8 = null,
    /// Left out for a member of a list of names, which is its own name.
    value: ?Value = null,
};

pub const Error = Allocator.Error || error{ InvalidChange, UnknownPath, AmbiguousPath };

/// What a member of a list is called: a relationship, computed field or the
/// like by its source and name. Null where members have no names.
pub fn nameOf(arena: Allocator, member: Value) Allocator.Error!?[]const u8 {
    if (member == .string) return member.string;
    if (member != .object) return null;
    for ([_][]const u8{ "name", "collection" }) |key| {
        const name = member.object.get(key) orelse continue;
        if (name != .string) continue;
        const source = member.object.get("source") orelse return name.string;
        return if (source == .string) try std.fmt.allocPrint(arena, "{s}.{s}", .{ source.string, name.string }) else name.string;
    }
    return null;
}

/// Applies `changes` in order. `failed` is the one that could not be. The
/// document's own memory is left as it was.
pub fn apply(arena: Allocator, document: Value, changes: []const Change, failed: *usize) Error!Value {
    var out = document;
    for (changes, 0..) |change, index| {
        failed.* = index;
        const path = change.set orelse change.remove orelse return error.InvalidChange;
        if (path.len == 0 or (change.set != null and change.remove != null)) return error.InvalidChange;
        if (change.remove != null and change.value != null) return error.InvalidChange;
        out = try within(arena, out, path, 0, change);
    }
    return out;
}

/// The part of `document` at `path`.
pub fn find(arena: Allocator, document: Value, path: []const []const u8) Error!Value {
    var at = document;
    for (path) |name| at = switch (at) {
        .object => |object| object.get(name) orelse return error.UnknownPath,
        .array => |list| list.items[try position(arena, list.items, name) orelse return error.UnknownPath],
        else => return error.UnknownPath,
    };
    return at;
}

fn position(arena: Allocator, members: []const Value, name: []const u8) Error!?usize {
    var found: ?usize = null;
    for (members, 0..) |member, index| {
        const other = try nameOf(arena, member) orelse continue;
        if (!std.mem.eql(u8, other, name)) continue;
        if (found != null) return error.AmbiguousPath;
        found = index;
    }
    return found;
}

/// What a document that leaves `path` out would have there, empty.
fn emptyAt(comptime T: type, arena: Allocator, path: []const []const u8) ?Value {
    switch (@typeInfo(T)) {
        .optional => |optional| return emptyAt(optional.child, arena, path),
        .pointer => |pointer| {
            if (pointer.child == u8) return null;
            return if (path.len == 0) .{ .array = .init(arena) } else emptyAt(pointer.child, arena, path[1..]);
        },
        .@"struct" => |declared| {
            if (path.len == 0) return .{ .object = .empty };
            if (@hasField(T, "map")) return emptyAt(@FieldType(@FieldType(T, "map").KV, "value"), arena, path[1..]);
            inline for (declared.field_names, declared.field_types) |name, field| {
                if (std.mem.eql(u8, name, path[0])) return emptyAt(field, arena, path[1..]);
            }
            return null;
        },
        else => return null,
    }
}

/// `value`, which is `depth` down `path`, with the change made below it.
fn within(arena: Allocator, value: Value, path: []const []const u8, depth: usize, change: Change) Error!Value {
    const name = path[depth];
    const last = depth + 1 == path.len;
    switch (value) {
        .object => |object| {
            var out = try object.clone(arena);
            if (last) {
                if (change.set != null) {
                    try out.put(arena, name, change.value orelse return error.InvalidChange);
                } else if (!out.orderedRemove(name)) return error.UnknownPath;
                return .{ .object = out };
            }
            const inner = out.get(name) orelse Value.null;
            // Nothing is made on the way to something to be removed.
            if (inner == .null and change.set == null) return error.UnknownPath;
            const start = if (inner != .null) inner else emptyAt(Metadata, arena, path[0 .. depth + 1]) orelse return error.UnknownPath;
            try out.put(arena, name, try within(arena, start, path, depth + 1, change));
            return .{ .object = out };
        },
        .array => |list| {
            var out = std.array_list.Managed(Value).init(arena);
            try out.appendSlice(list.items);
            const index = try position(arena, out.items, name);
            if (!last) {
                const at = index orelse return error.UnknownPath;
                out.items[at] = try within(arena, out.items[at], path, depth + 1, change);
            } else if (change.remove != null) {
                _ = out.orderedRemove(index orelse return error.UnknownPath);
            } else {
                const given = change.value orelse Value{ .string = name };
                // Another name would leave the old member, or make a second.
                const own = try nameOf(arena, given) orelse return error.InvalidChange;
                if (!std.mem.eql(u8, own, name)) return error.InvalidChange;
                if (index) |at| out.items[at] = given else try out.append(given);
            }
            return .{ .array = out };
        },
        else => return error.UnknownPath,
    }
}

fn expectApplied(arena: Allocator, document: []const u8, changes: []const u8, expected: anyerror![]const u8) !void {
    const before = try std.json.parseFromSliceLeaky(Value, arena, document, .{});
    var failed: usize = 0;
    const result = apply(arena, before, try std.json.parseFromSliceLeaky([]const Change, arena, changes, .{}), &failed);
    const wanted = expected catch |err| return std.testing.expectError(err, result);
    try std.testing.expectEqualStrings(wanted, try std.json.Stringify.valueAlloc(arena, try result, .{}));
    // What is being served is not touched.
    try std.testing.expectEqualStrings(document, try std.json.Stringify.valueAlloc(arena, before, .{}));
}

test "parts are found by name, put in place, added and taken away" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const document =
        \\{"tables":["public.a","b"],"relationships":[{"source":"b","name":"as"},{"source":"a","name":"as"}],"roles":[{"name":"user","select":[{"collection":"b","columns":["id"]}]}]}
    ;
    try expectApplied(a, document,
        \\[{"set":["roles","user","select","b","columns"],"value":["id","x"]},
        \\ {"set":["tables","c"]}, {"remove":["tables","public.a"]},
        \\ {"remove":["relationships","a.as"]}]
    ,
        \\{"tables":["b","c"],"relationships":[{"source":"b","name":"as"}],"roles":[{"name":"user","select":[{"collection":"b","columns":["id","x"]}]}]}
    );
    // What was left out is made on the way, as the kind it is.
    try expectApplied(a, "{\"tables\":[]}",
        \\[{"set":["root_fields","b","select"],"value":"bs"},{"set":["enum_tables","b"]},
        \\ {"set":["roles","user"],"value":{"name":"user","select":[]}},{"set":["roles","user","functions","f"]}]
    ,
        \\{"tables":[],"root_fields":{"b":{"select":"bs"}},"enum_tables":["b"],"roles":[{"name":"user","select":[],"functions":["f"]}]}
    );
    for ([_]struct { []const u8, anyerror }{
        .{ "[{\"remove\":[\"tables\",\"z\"]}]", error.UnknownPath },
        .{ "[{\"remove\":[\"actions\",\"z\"]}]", error.UnknownPath },
        .{ "[{\"set\":[\"roles\",\"other\",\"select\"],\"value\":[]}]", error.UnknownPath },
        .{ "[{\"set\":[\"nothing\",\"x\"],\"value\":1}]", error.UnknownPath },
        .{ "[{\"set\":[\"tables\",\"b\"],\"value\":\"c\"}]", error.InvalidChange },
        .{ "[{\"set\":[\"roles\",\"user\"],\"value\":{\"select\":[]}}]", error.InvalidChange },
        .{ "[{\"set\":[\"roles\"]}]", error.InvalidChange },
        .{ "[{\"set\":[]}]", error.InvalidChange },
        .{ "[{}]", error.InvalidChange },
        .{ "[{\"set\":[\"roles\"],\"remove\":[\"roles\"],\"value\":[]}]", error.InvalidChange },
        .{ "[{\"remove\":[\"roles\"],\"value\":[]}]", error.InvalidChange },
    }) |case| try expectApplied(a, document, case[0], case[1]);
    try expectApplied(a, "{\"tables\":[\"b\",\"b\"]}", "[{\"remove\":[\"tables\",\"b\"]}]", error.AmbiguousPath);

    const parsed = try std.json.parseFromSliceLeaky(Value, a, document, .{});
    try std.testing.expectEqualStrings("id", (try find(a, parsed, &.{ "roles", "user", "select", "b", "columns", "id" })).string);
    try std.testing.expectError(error.UnknownPath, find(a, parsed, &.{ "roles", "user", "x" }));
}
