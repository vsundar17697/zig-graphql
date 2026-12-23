//! A remote service's introspection answer as SDL, and what differs between two
//! schemas: how a committed snapshot is written and checked (ADR 0019).

const std = @import("std");
const type_system = @import("types.zig");
const read = @import("sdl_read.zig").read;

const Allocator = std.mem.Allocator;
const TypeSystem = type_system.TypeSystem;
const TypeRef = type_system.TypeRef;
const Value = std.json.Value;

pub const query =
    \\query {
    \\  __schema {
    \\    queryType { name }
    \\    mutationType { name }
    \\    subscriptionType { name }
    \\    types {
    \\      kind name
    \\      fields(includeDeprecated: true) { name args { name type { ...Ref } defaultValue } type { ...Ref } }
    \\      inputFields { name type { ...Ref } defaultValue }
    \\      interfaces { name }
    \\      enumValues(includeDeprecated: true) { name }
    \\      possibleTypes { name }
    \\    }
    \\  }
    \\}
    \\fragment Ref on __Type { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name } } } } } } } }
;

pub const Error = Allocator.Error || error{InvalidIntrospection};

fn member(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn items(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

/// Anything that is not a name could add to the document being written.
fn nameOf(value: Value) Error![]const u8 {
    const name = member(value, "name");
    if (name != .string or name.string.len == 0) return error.InvalidIntrospection;
    for (name.string) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return error.InvalidIntrospection;
    return name.string;
}

const Writer = struct {
    arena: Allocator,
    out: std.ArrayListUnmanaged(u8) = .empty,

    fn add(self: *Writer, text: []const u8) Allocator.Error!void {
        try self.out.appendSlice(self.arena, text);
    }

    fn ref(self: *Writer, value: Value, depth: usize) Error!void {
        const kind = member(value, "kind");
        if (depth > 16 or kind != .string) return error.InvalidIntrospection;
        if (std.mem.eql(u8, kind.string, "NON_NULL")) {
            try self.ref(member(value, "ofType"), depth + 1);
            try self.add("!");
        } else if (std.mem.eql(u8, kind.string, "LIST")) {
            try self.add("[");
            try self.ref(member(value, "ofType"), depth + 1);
            try self.add("]");
        } else try self.add(try nameOf(value));
    }

    /// `name: Type = default`
    fn input(self: *Writer, value: Value) Error!void {
        try self.add(try nameOf(value));
        try self.add(": ");
        try self.ref(member(value, "type"), 0);
        const default = member(value, "defaultValue");
        // The reader parses it as one value, so it can be nothing more.
        if (default == .string) {
            try self.add(" = ");
            try self.add(default.string);
        }
    }

    fn names(self: *Writer, first: []const u8, between: []const u8, listed: []const Value) Error!void {
        for (listed, 0..) |item, index| {
            try self.add(if (index == 0) first else between);
            try self.add(try nameOf(item));
        }
    }
};

/// `data` is what a service answered to `query`. The text is read back, so what
/// is returned is a schema.
pub fn fromIntrospection(arena: Allocator, data: Value) Error![]const u8 {
    const described = member(data, "__schema");
    var writer: Writer = .{ .arena = arena };
    try writer.add("schema {\n  query: ");
    try writer.add(try nameOf(member(described, "queryType")));
    const mutation = member(described, "mutationType");
    if (mutation != .null) {
        try writer.add("\n  mutation: ");
        try writer.add(try nameOf(mutation));
    }
    const subscription = member(described, "subscriptionType");
    if (subscription != .null) {
        try writer.add("\n  subscription: ");
        try writer.add(try nameOf(subscription));
    }
    try writer.add("\n}\n");
    const types = try arena.dupe(Value, items(member(described, "types")));
    // In name order, so that two snapshots compare line by line.
    for (types) |item| _ = try nameOf(item);
    std.mem.sort(Value, types, {}, struct {
        fn less(_: void, a: Value, b: Value) bool {
            return std.mem.lessThan(u8, a.object.get("name").?.string, b.object.get("name").?.string);
        }
    }.less);
    for (types) |item| {
        const name = try nameOf(item);
        if (std.mem.startsWith(u8, name, "__")) continue;
        const kind = member(item, "kind");
        if (kind != .string) return error.InvalidIntrospection;
        const eql = std.mem.eql;
        if (eql(u8, kind.string, "SCALAR")) {
            for ([_][]const u8{ "Int", "Float", "String", "Boolean", "ID" }) |builtin| {
                if (eql(u8, name, builtin)) break;
            } else {
                try writer.add("\nscalar ");
                try writer.add(name);
                try writer.add("\n");
            }
        } else if (eql(u8, kind.string, "ENUM")) {
            try writer.add("\nenum ");
            try writer.add(name);
            try writer.add(" {\n");
            try writer.names("  ", "\n  ", items(member(item, "enumValues")));
            try writer.add("\n}\n");
        } else if (eql(u8, kind.string, "UNION")) {
            try writer.add("\nunion ");
            try writer.add(name);
            try writer.names(" = ", " | ", items(member(item, "possibleTypes")));
            try writer.add("\n");
        } else if (eql(u8, kind.string, "INPUT_OBJECT")) {
            try writer.add("\ninput ");
            try writer.add(name);
            try writer.add(" {\n");
            for (items(member(item, "inputFields"))) |field| {
                try writer.add("  ");
                try writer.input(field);
                try writer.add("\n");
            }
            try writer.add("}\n");
        } else if (eql(u8, kind.string, "OBJECT") or eql(u8, kind.string, "INTERFACE")) {
            try writer.add(if (eql(u8, kind.string, "OBJECT")) "\ntype " else "\ninterface ");
            try writer.add(name);
            try writer.names(" implements ", " & ", items(member(item, "interfaces")));
            try writer.add(" {\n");
            for (items(member(item, "fields"))) |field| {
                try writer.add("  ");
                try writer.add(try nameOf(field));
                const arguments = items(member(field, "args"));
                for (arguments, 0..) |argument, index| {
                    try writer.add(if (index == 0) "(" else ", ");
                    try writer.input(argument);
                }
                if (arguments.len != 0) try writer.add(")");
                try writer.add(": ");
                try writer.ref(member(field, "type"), 0);
                try writer.add("\n");
            }
            try writer.add("}\n");
        } else return error.InvalidIntrospection;
    }
    _ = read(arena, writer.out.items) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidIntrospection;
    return writer.out.items;
}

fn refText(arena: Allocator, ref: TypeRef) Allocator.Error![]const u8 {
    return switch (ref) {
        .named => |name| name,
        .list => |inner| std.mem.concat(arena, u8, &.{ "[", try refText(arena, inner.*), "]" }),
        .non_null => |inner| std.mem.concat(arena, u8, &.{ try refText(arena, inner.*), "!" }),
    };
}

/// One line for each thing a schema promises.
fn facts(arena: Allocator, types: *const TypeSystem) Allocator.Error!std.StringArrayHashMapUnmanaged(void) {
    var out: std.StringArrayHashMapUnmanaged(void) = .empty;
    try out.put(arena, try std.fmt.allocPrint(arena, "query: {s}", .{types.query_type_name}), {});
    if (types.mutation_type_name) |name| try out.put(arena, try std.fmt.allocPrint(arena, "mutation: {s}", .{name}), {});
    for (types.types.keys(), types.types.values()) |name, definition| switch (definition) {
        .scalar => try out.put(arena, try std.fmt.allocPrint(arena, "scalar {s}", .{name}), {}),
        .enum_ => |enumeration| for (enumeration.values) |value| try out.put(arena, try std.fmt.allocPrint(arena, "enum {s}.{s}", .{ name, value }), {}),
        .union_ => |union_| for (union_.members) |value| try out.put(arena, try std.fmt.allocPrint(arena, "union {s} = {s}", .{ name, value }), {}),
        .input_object => |input| for (input.fields) |field| try out.put(arena, try std.fmt.allocPrint(arena, "input {s}.{s}: {s}{s}{s}", .{
            name, field.name, try refText(arena, field.type), if (field.default_value == null) "" else " = ", field.default_value orelse "",
        }), {}),
        .object, .interface => |object| {
            const word = if (definition == .object) "type" else "interface";
            try out.put(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ word, name }), {});
            for (object.interfaces) |other| try out.put(arena, try std.fmt.allocPrint(arena, "{s} {s} implements {s}", .{ word, name, other }), {});
            for (object.fields) |field| {
                try out.put(arena, try std.fmt.allocPrint(arena, "{s}.{s}: {s}", .{ name, field.name, try refText(arena, field.type) }), {});
                for (field.arguments) |argument| try out.put(arena, try std.fmt.allocPrint(arena, "{s}.{s}({s}: {s}{s}{s})", .{
                    name, field.name, argument.name, try refText(arena, argument.type), if (argument.default_value == null) "" else " = ", argument.default_value orelse "",
                }), {});
            }
        },
    };
    return out;
}

/// `- ` what only `before` promises and `+ ` what only `after` does.
pub fn differences(arena: Allocator, before: *const TypeSystem, after: *const TypeSystem) Allocator.Error![]const []const u8 {
    const old = try facts(arena, before);
    const new = try facts(arena, after);
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (old.keys()) |line| if (!new.contains(line)) try out.append(arena, try std.mem.concat(arena, u8, &.{ "- ", line }));
    for (new.keys()) |line| if (!old.contains(line)) try out.append(arena, try std.mem.concat(arena, u8, &.{ "+ ", line }));
    return out.items;
}
