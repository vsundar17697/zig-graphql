const std = @import("std");
const graphql_parser = @import("graphql");
const type_system = @import("types.zig");
const meta_types = @import("meta_types.zig");

const ast = graphql_parser;
const TypeSystem = type_system.TypeSystem;
const TypeRef = type_system.TypeRef;

pub const Error = std.mem.Allocator.Error || error{UnknownRootField};

/// Executes the resolved (fragment/directive/variable-free -- see
/// `graphql_parser/request.zig`) root fields of an introspection query
/// (`__schema`, `__type(name: ...)`) against `ts`, producing the `data`
/// object's contents directly (caller wraps in `{"data": ...}`). This is a
/// small interpreter over the requested selection set, not a generic GraphQL
/// executor -- it only ever answers the fixed, well-known introspection
/// field names (`__Schema`/`__Type`/`__Field`/`__InputValue`/`__EnumValue`/
/// `__Directive`), which is all `__schema`/`__type` ever ask for.
pub fn execute(allocator: std.mem.Allocator, types: *const TypeSystem, root_fields: []const ast.Field) Error!std.json.Value {
    const described = try meta_types.added(allocator, types);
    const ts = &described;
    var data: std.json.ObjectMap = .empty;
    for (root_fields) |field| {
        if (std.mem.eql(u8, field.name, "__schema")) {
            try data.put(allocator, field.responseKey(), try resolveSchema(allocator, ts, field.selection_set));
        } else if (std.mem.eql(u8, field.name, "__type")) {
            const type_name = findStringArg(field.arguments, "name") orelse return Error.UnknownRootField;
            const value = if (ts.get(type_name) != null)
                try resolveTypeRef(allocator, ts, .{ .named = type_name }, field.selection_set)
            else
                std.json.Value.null;
            try data.put(allocator, field.responseKey(), value);
        } else if (std.mem.eql(u8, field.name, "__typename")) {
            try data.put(allocator, field.responseKey(), .{ .string = if (root_fields.len == 1) "query_root" else "query_root" });
        } else {
            return Error.UnknownRootField;
        }
    }
    return .{ .object = data };
}

fn findStringArg(arguments: []const ast.Argument, name: []const u8) ?[]const u8 {
    for (arguments) |arg| {
        if (std.mem.eql(u8, arg.name, name)) {
            return switch (arg.value) {
                .string => |s| s,
                else => null,
            };
        }
    }
    return null;
}

fn sortedTypeNames(allocator: std.mem.Allocator, ts: *const TypeSystem) Error![]const []const u8 {
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    for (ts.types.keys()) |name| try names.append(allocator, name);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return names.toOwnedSlice(allocator);
}

fn resolveSchema(allocator: std.mem.Allocator, ts: *const TypeSystem, selection_set: []const ast.Field) Error!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    for (selection_set) |f| {
        if (std.mem.eql(u8, f.name, "queryType")) {
            try obj.put(allocator, f.responseKey(), try resolveTypeRef(allocator, ts, .{ .named = ts.query_type_name }, f.selection_set));
        } else if (std.mem.eql(u8, f.name, "mutationType")) {
            const value = if (ts.mutation_type_name) |name|
                try resolveTypeRef(allocator, ts, .{ .named = name }, f.selection_set)
            else
                std.json.Value.null;
            try obj.put(allocator, f.responseKey(), value);
        } else if (std.mem.eql(u8, f.name, "subscriptionType")) {
            const value = if (ts.subscription_type_name) |name|
                try resolveTypeRef(allocator, ts, .{ .named = name }, f.selection_set)
            else
                std.json.Value.null;
            try obj.put(allocator, f.responseKey(), value);
        } else if (std.mem.eql(u8, f.name, "types")) {
            var arr = std.json.Array.init(allocator);
            for (try sortedTypeNames(allocator, ts)) |name| {
                try arr.append(try resolveTypeRef(allocator, ts, .{ .named = name }, f.selection_set));
            }
            try obj.put(allocator, f.responseKey(), .{ .array = arr });
        } else if (std.mem.eql(u8, f.name, "directives")) {
            try obj.put(allocator, f.responseKey(), try resolveDirectives(allocator, ts, f.selection_set));
        } else if (std.mem.eql(u8, f.name, "description")) {
            try obj.put(allocator, f.responseKey(), .null);
        } else if (std.mem.eql(u8, f.name, "__typename")) {
            try obj.put(allocator, f.responseKey(), .{ .string = "__Schema" });
        }
    }
    return .{ .object = obj };
}

fn kindOf(ts: *const TypeSystem, ref: TypeRef) []const u8 {
    return switch (ref) {
        .non_null => "NON_NULL",
        .list => "LIST",
        .named => |name| switch (ts.get(name).?) {
            .scalar => "SCALAR",
            .object => "OBJECT",
            .input_object => "INPUT_OBJECT",
            .enum_ => "ENUM",
            .interface => "INTERFACE",
            .union_ => "UNION",
        },
    };
}

/// Answers a `__Type` selection set -- the one function that has to handle
/// both named types (SCALAR/OBJECT/INPUT_OBJECT/ENUM) and the NON_NULL/LIST
/// wrappers uniformly, since GraphQL's own introspection query walks
/// arbitrarily deep through `ofType` for wrapped types (see
/// docs/decisions/0013-graphql-type-system.md on why this is the highest
/// mutual-recursion risk in the milestone -- `Error` is explicit throughout
/// this file for exactly that reason).
fn resolveTypeRef(allocator: std.mem.Allocator, ts: *const TypeSystem, ref: TypeRef, selection_set: []const ast.Field) Error!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    for (selection_set) |f| {
        if (std.mem.eql(u8, f.name, "kind")) {
            try obj.put(allocator, f.responseKey(), .{ .string = kindOf(ts, ref) });
        } else if (std.mem.eql(u8, f.name, "name")) {
            try obj.put(allocator, f.responseKey(), switch (ref) {
                .named => |n| std.json.Value{ .string = n },
                else => .null,
            });
        } else if (std.mem.eql(u8, f.name, "description")) {
            try obj.put(allocator, f.responseKey(), .null);
        } else if (std.mem.eql(u8, f.name, "specifiedByURL")) {
            try obj.put(allocator, f.responseKey(), .null);
        } else if (std.mem.eql(u8, f.name, "fields")) {
            try obj.put(allocator, f.responseKey(), try resolveFieldsList(allocator, ts, ref, f.selection_set));
        } else if (std.mem.eql(u8, f.name, "inputFields")) {
            try obj.put(allocator, f.responseKey(), try resolveInputFieldsList(allocator, ts, ref, f.selection_set));
        } else if (std.mem.eql(u8, f.name, "interfaces")) {
            const named_type = if (ref == .named) ts.get(ref.named) else null;
            const listed: ?[]const []const u8 = if (named_type) |definition| switch (definition) {
                .object, .interface => |object| object.interfaces,
                else => null,
            } else null;
            try obj.put(allocator, f.responseKey(), try resolveNamedList(allocator, ts, listed, f.selection_set));
        } else if (std.mem.eql(u8, f.name, "enumValues")) {
            try obj.put(allocator, f.responseKey(), try resolveEnumValuesList(allocator, ts, ref, f.selection_set));
        } else if (std.mem.eql(u8, f.name, "possibleTypes")) {
            const named_type = if (ref == .named) ts.get(ref.named) else null;
            const listed: ?[]const []const u8 = if (named_type) |definition| switch (definition) {
                .union_ => |union_| union_.members,
                .interface => try implementers(allocator, ts, ref.named),
                else => null,
            } else null;
            try obj.put(allocator, f.responseKey(), try resolveNamedList(allocator, ts, listed, f.selection_set));
        } else if (std.mem.eql(u8, f.name, "ofType")) {
            const inner: ?TypeRef = switch (ref) {
                .list => |i| i.*,
                .non_null => |i| i.*,
                .named => null,
            };
            try obj.put(allocator, f.responseKey(), if (inner) |r| try resolveTypeRef(allocator, ts, r, f.selection_set) else .null);
        } else if (std.mem.eql(u8, f.name, "__typename")) {
            try obj.put(allocator, f.responseKey(), .{ .string = "__Type" });
        }
    }
    return .{ .object = obj };
}

fn resolveNamedList(allocator: std.mem.Allocator, ts: *const TypeSystem, names: ?[]const []const u8, selection_set: []const ast.Field) Error!std.json.Value {
    const listed = names orelse return .null;
    var arr = std.json.Array.init(allocator);
    for (listed) |name| try arr.append(try resolveTypeRef(allocator, ts, .{ .named = name }, selection_set));
    return .{ .array = arr };
}

/// The object types that implement an interface, in name order.
fn implementers(allocator: std.mem.Allocator, ts: *const TypeSystem, interface: []const u8) Error![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (try sortedTypeNames(allocator, ts)) |name| {
        if (ts.get(name).? == .object and ts.includes(interface, name)) try out.append(allocator, name);
    }
    return out.toOwnedSlice(allocator);
}

fn resolveFieldsList(allocator: std.mem.Allocator, ts: *const TypeSystem, ref: TypeRef, selection_set: []const ast.Field) Error!std.json.Value {
    const name = switch (ref) {
        .named => |n| n,
        else => return .null,
    };
    const fields = ts.get(name).?.selectable() orelse return .null;
    var arr = std.json.Array.init(allocator);
    for (fields) |field| try arr.append(try resolveFieldIntrospection(allocator, ts, field, selection_set));
    return .{ .array = arr };
}

fn resolveFieldIntrospection(allocator: std.mem.Allocator, ts: *const TypeSystem, field: type_system.ObjectField, selection_set: []const ast.Field) Error!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    for (selection_set) |f| {
        if (std.mem.eql(u8, f.name, "name")) {
            try obj.put(allocator, f.responseKey(), .{ .string = field.name });
        } else if (std.mem.eql(u8, f.name, "description")) {
            try obj.put(allocator, f.responseKey(), .null);
        } else if (std.mem.eql(u8, f.name, "args")) {
            var args_arr = std.json.Array.init(allocator);
            for (field.arguments) |arg| try args_arr.append(try resolveInputValue(allocator, ts, arg.name, arg.type, arg.default_value, f.selection_set));
            try obj.put(allocator, f.responseKey(), .{ .array = args_arr });
        } else if (std.mem.eql(u8, f.name, "type")) {
            try obj.put(allocator, f.responseKey(), try resolveTypeRef(allocator, ts, field.type, f.selection_set));
        } else if (std.mem.eql(u8, f.name, "isDeprecated")) {
            try obj.put(allocator, f.responseKey(), .{ .bool = false });
        } else if (std.mem.eql(u8, f.name, "deprecationReason")) {
            try obj.put(allocator, f.responseKey(), .null);
        }
    }
    return .{ .object = obj };
}

fn resolveInputValue(allocator: std.mem.Allocator, ts: *const TypeSystem, name: []const u8, type_ref: TypeRef, default_value: ?[]const u8, selection_set: []const ast.Field) Error!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    for (selection_set) |f| {
        if (std.mem.eql(u8, f.name, "name")) {
            try obj.put(allocator, f.responseKey(), .{ .string = name });
        } else if (std.mem.eql(u8, f.name, "description")) {
            try obj.put(allocator, f.responseKey(), .null);
        } else if (std.mem.eql(u8, f.name, "type")) {
            try obj.put(allocator, f.responseKey(), try resolveTypeRef(allocator, ts, type_ref, f.selection_set));
        } else if (std.mem.eql(u8, f.name, "defaultValue")) {
            try obj.put(allocator, f.responseKey(), if (default_value) |value| .{ .string = value } else .null);
        }
    }
    return .{ .object = obj };
}

fn resolveInputFieldsList(allocator: std.mem.Allocator, ts: *const TypeSystem, ref: TypeRef, selection_set: []const ast.Field) Error!std.json.Value {
    const name = switch (ref) {
        .named => |n| n,
        else => return .null,
    };
    const input_def = switch (ts.get(name).?) {
        .input_object => |o| o,
        else => return .null,
    };
    var arr = std.json.Array.init(allocator);
    for (input_def.fields) |field| try arr.append(try resolveInputValue(allocator, ts, field.name, field.type, field.default_value, selection_set));
    return .{ .array = arr };
}

fn resolveEnumValuesList(allocator: std.mem.Allocator, ts: *const TypeSystem, ref: TypeRef, selection_set: []const ast.Field) Error!std.json.Value {
    const name = switch (ref) {
        .named => |n| n,
        else => return .null,
    };
    const enum_def = switch (ts.get(name).?) {
        .enum_ => |e| e,
        else => return .null,
    };
    var arr = std.json.Array.init(allocator);
    for (enum_def.values) |value_name| {
        var obj: std.json.ObjectMap = .empty;
        for (selection_set) |f| {
            if (std.mem.eql(u8, f.name, "name")) {
                try obj.put(allocator, f.responseKey(), .{ .string = value_name });
            } else if (std.mem.eql(u8, f.name, "description")) {
                try obj.put(allocator, f.responseKey(), .null);
            } else if (std.mem.eql(u8, f.name, "isDeprecated")) {
                try obj.put(allocator, f.responseKey(), .{ .bool = false });
            } else if (std.mem.eql(u8, f.name, "deprecationReason")) {
                try obj.put(allocator, f.responseKey(), .null);
            }
        }
        try arr.append(.{ .object = obj });
    }
    return .{ .array = arr };
}

fn resolveDirectives(allocator: std.mem.Allocator, ts: *const TypeSystem, selection_set: []const ast.Field) Error!std.json.Value {
    const boolean_type: TypeRef = .{ .named = "Boolean" };
    const string_type: TypeRef = .{ .named = "String" };
    const selection_locations = &.{ "FIELD", "FRAGMENT_SPREAD", "INLINE_FRAGMENT" };
    const Directive = struct {
        name: []const u8,
        locations: []const []const u8,
        argument: []const u8,
        argument_type: TypeRef,
        default_value: ?[]const u8 = null,
    };
    const directives = [_]Directive{
        .{ .name = "skip", .locations = selection_locations, .argument = "if", .argument_type = .{ .non_null = &boolean_type } },
        .{ .name = "include", .locations = selection_locations, .argument = "if", .argument_type = .{ .non_null = &boolean_type } },
        .{ .name = "deprecated", .locations = &.{ "FIELD_DEFINITION", "ARGUMENT_DEFINITION", "INPUT_FIELD_DEFINITION", "ENUM_VALUE" }, .argument = "reason", .argument_type = string_type, .default_value = "\"No longer supported\"" },
        .{ .name = "specifiedBy", .locations = &.{"SCALAR"}, .argument = "url", .argument_type = .{ .non_null = &string_type } },
    };
    var arr = std.json.Array.init(allocator);
    for (directives) |directive| {
        var obj: std.json.ObjectMap = .empty;
        for (selection_set) |f| {
            if (std.mem.eql(u8, f.name, "name")) {
                try obj.put(allocator, f.responseKey(), .{ .string = directive.name });
            } else if (std.mem.eql(u8, f.name, "description")) {
                try obj.put(allocator, f.responseKey(), .null);
            } else if (std.mem.eql(u8, f.name, "locations")) {
                var locations = std.json.Array.init(allocator);
                for (directive.locations) |location| try locations.append(.{ .string = location });
                try obj.put(allocator, f.responseKey(), .{ .array = locations });
            } else if (std.mem.eql(u8, f.name, "args")) {
                var arguments = std.json.Array.init(allocator);
                try arguments.append(try resolveInputValue(allocator, ts, directive.argument, directive.argument_type, directive.default_value, f.selection_set));
                try obj.put(allocator, f.responseKey(), .{ .array = arguments });
            } else if (std.mem.eql(u8, f.name, "isRepeatable")) {
                try obj.put(allocator, f.responseKey(), .{ .bool = false });
            }
        }
        try arr.append(.{ .object = obj });
    }
    return .{ .array = arr };
}
