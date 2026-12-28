//! Answers `__schema` and `__type` from a schema held as data. What may be
//! asked is in `meta_types.zig`, and a test holds the two against each other.

const std = @import("std");
const graphql = @import("graphql");
const meta_types = @import("meta_types.zig");
const schema = @import("types.zig");

const Allocator = std.mem.Allocator;
const Field = graphql.Field;
const TypeRef = schema.TypeRef;
const TypeSystem = schema.TypeSystem;
const Value = std.json.Value;

pub const Error = Allocator.Error || error{UnknownRootField};

/// The answer to `fields`, the validated root fields of a query, which are all
/// about the schema.
pub fn execute(allocator: Allocator, types: *const TypeSystem, fields: []const Field) Error!Value {
    const described = try meta_types.added(allocator, types);
    const introspection: Introspection = .{ .arena = allocator, .types = &described };
    var data: std.json.ObjectMap = .empty;
    for (fields) |field| {
        const Root = enum { __schema, __type, __typename };
        const value: Value = switch (std.meta.stringToEnum(Root, field.name) orelse return Error.UnknownRootField) {
            .__schema => try introspection.answer(.schema, field.selection_set),
            .__type => found: {
                if (field.arguments.len != 1 or field.arguments[0].value != .string) return Error.UnknownRootField;
                const name = described.types.getKey(field.arguments[0].value.string) orelse break :found .null;
                break :found try introspection.answer(.{ .type = .{ .named = name } }, field.selection_set);
            },
            .__typename => .{ .string = types.query_type_name },
        };
        try data.put(allocator, field.responseKey(), value);
    }
    return .{ .object = data };
}

const Input = struct {
    name: []const u8,
    type: TypeRef,
    default_value: ?[]const u8 = null,
};

const Directive = struct {
    name: []const u8,
    locations: []const []const u8,
    argument: Input,
};

const selections: []const []const u8 = &.{ "FIELD", "FRAGMENT_SPREAD", "INLINE_FRAGMENT" };
const condition: Input = .{ .name = "if", .type = .{ .non_null = &.{ .named = "Boolean" } } };

const directives = [_]Directive{
    .{ .name = "skip", .locations = selections, .argument = condition },
    .{ .name = "include", .locations = selections, .argument = condition },
    .{
        .name = "deprecated",
        .locations = &.{ "FIELD_DEFINITION", "ARGUMENT_DEFINITION", "INPUT_FIELD_DEFINITION", "ENUM_VALUE" },
        .argument = .{ .name = "reason", .type = .{ .named = "String" }, .default_value = "\"No longer supported\"" },
    },
    .{ .name = "specifiedBy", .locations = &.{"SCALAR"}, .argument = .{ .name = "url", .type = .{ .non_null = &.{ .named = "String" } } } },
};

/// A value of an introspection type.
const Node = union(enum) {
    schema,
    type: TypeRef,
    field: schema.ObjectField,
    input: Input,
    enum_value: []const u8,
    directive: Directive,

    fn typename(self: Node) []const u8 {
        return switch (self) {
            .schema => "__Schema",
            .type => "__Type",
            .field => "__Field",
            .input => "__InputValue",
            .enum_value => "__EnumValue",
            .directive => "__Directive",
        };
    }
};

const Introspection = struct {
    arena: Allocator,
    types: *const TypeSystem,

    fn answer(self: Introspection, node: Node, asked: []const Field) Error!Value {
        var out: std.json.ObjectMap = .empty;
        try out.ensureTotalCapacity(self.arena, asked.len);
        for (asked) |field| out.putAssumeCapacity(field.responseKey(), try self.value(node, field));
        return .{ .object = out };
    }

    fn value(self: Introspection, node: Node, field: Field) Error!Value {
        const Shared = enum { __typename, description, isDeprecated, deprecationReason };
        if (std.meta.stringToEnum(Shared, field.name)) |shared| return switch (shared) {
            .__typename => .{ .string = node.typename() },
            .isDeprecated => .{ .bool = false },
            .description, .deprecationReason => .null,
        };
        const asked = field.selection_set;
        switch (node) {
            .schema => {
                const Name = enum { types, queryType, mutationType, subscriptionType, directives };
                return switch (std.meta.stringToEnum(Name, field.name) orelse return Error.UnknownRootField) {
                    .types => self.named(try self.sorted(null), asked),
                    .queryType => self.answer(.{ .type = .{ .named = self.types.query_type_name } }, asked),
                    .mutationType => self.maybe(self.types.mutation_type_name, asked),
                    .subscriptionType => self.maybe(self.types.subscription_type_name, asked),
                    .directives => self.each(.directive, &directives, asked),
                };
            },
            .type => |ref| {
                const Name = enum { kind, name, specifiedByURL, fields, interfaces, possibleTypes, enumValues, inputFields, ofType, isOneOf };
                const definition: ?schema.TypeDef = if (ref == .named) self.types.get(ref.named).? else null;
                return switch (std.meta.stringToEnum(Name, field.name) orelse return Error.UnknownRootField) {
                    .kind => .{ .string = kind(ref, definition) },
                    .name => if (ref == .named) .{ .string = ref.named } else .null,
                    .specifiedByURL => .null,
                    .isOneOf => if (definition != null and definition.? == .input_object) .{ .bool = false } else .null,
                    .ofType => switch (ref) {
                        .list, .non_null => |inner| self.answer(.{ .type = inner.* }, asked),
                        .named => .null,
                    },
                    .fields => self.each(.field, (definition orelse return .null).selectable() orelse return .null, asked),
                    .interfaces => switch (definition orelse return .null) {
                        .object, .interface => |object| self.named(object.interfaces, asked),
                        else => .null,
                    },
                    .possibleTypes => switch (definition orelse return .null) {
                        .union_ => |union_| self.named(union_.members, asked),
                        .interface => self.named(try self.sorted(ref.named), asked),
                        else => .null,
                    },
                    .enumValues => if ((definition orelse return .null) == .enum_) self.each(.enum_value, definition.?.enum_.values, asked) else .null,
                    .inputFields => if ((definition orelse return .null) == .input_object) self.inputs(definition.?.input_object.fields, asked) else .null,
                };
            },
            .field => |of| return switch (std.meta.stringToEnum(enum { name, args, type }, field.name) orelse return Error.UnknownRootField) {
                .name => .{ .string = of.name },
                .args => self.inputs(of.arguments, asked),
                .type => self.answer(.{ .type = of.type }, asked),
            },
            .input => |input| return switch (std.meta.stringToEnum(enum { name, type, defaultValue }, field.name) orelse return Error.UnknownRootField) {
                .name => .{ .string = input.name },
                .type => self.answer(.{ .type = input.type }, asked),
                .defaultValue => if (input.default_value) |default| .{ .string = default } else .null,
            },
            .enum_value => |name| return if (std.mem.eql(u8, field.name, "name")) .{ .string = name } else Error.UnknownRootField,
            .directive => |directive| switch (std.meta.stringToEnum(enum { name, args, locations, isRepeatable }, field.name) orelse return Error.UnknownRootField) {
                .name => return .{ .string = directive.name },
                .args => return self.each(.input, &.{directive.argument}, asked),
                .isRepeatable => return .{ .bool = false },
                .locations => {
                    var out: std.json.Array = .init(self.arena);
                    for (directive.locations) |location| try out.append(.{ .string = location });
                    return .{ .array = out };
                },
            },
        }
    }

    fn each(self: Introspection, comptime tag: std.meta.Tag(Node), of: []const @FieldType(Node, @tagName(tag)), asked: []const Field) Error!Value {
        var out: std.json.Array = try .initCapacity(self.arena, of.len);
        for (of) |one| out.appendAssumeCapacity(try self.answer(@unionInit(Node, @tagName(tag), one), asked));
        return .{ .array = out };
    }

    /// Of arguments or of an input object's fields.
    fn inputs(self: Introspection, of: anytype, asked: []const Field) Error!Value {
        const out = try self.arena.alloc(Input, of.len);
        for (of, out) |one, *input| input.* = .{ .name = one.name, .type = one.type, .default_value = one.default_value };
        return self.each(.input, out, asked);
    }

    fn named(self: Introspection, names: []const []const u8, asked: []const Field) Error!Value {
        const out = try self.arena.alloc(TypeRef, names.len);
        for (names, out) |name, *ref| ref.* = .{ .named = name };
        return self.each(.type, out, asked);
    }

    fn maybe(self: Introspection, name: ?[]const u8, asked: []const Field) Error!Value {
        return if (name) |given| self.answer(.{ .type = .{ .named = given } }, asked) else .null;
    }

    /// The names of all types, or of the objects that implement an interface.
    fn sorted(self: Introspection, interface: ?[]const u8) Error![]const []const u8 {
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        for (self.types.types.keys(), self.types.types.values()) |name, definition| {
            if (interface) |wanted| if (definition != .object or !self.types.includes(wanted, name)) continue;
            try out.append(self.arena, name);
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        return out.items;
    }
};

fn kind(ref: TypeRef, definition: ?schema.TypeDef) []const u8 {
    return switch (ref) {
        .non_null => "NON_NULL",
        .list => "LIST",
        .named => switch (definition.?) {
            .scalar => "SCALAR",
            .object => "OBJECT",
            .input_object => "INPUT_OBJECT",
            .enum_ => "ENUM",
            .interface => "INTERFACE",
            .union_ => "UNION",
        },
    };
}

test "every field the introspection types publish is answered" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var types: TypeSystem = .{};
    try types.register(a, "query_root", .{ .object = .{ .name = "query_root", .fields = &.{.{ .name = "one", .type = .{ .named = "Int" } }} } });
    try types.register(a, "Int", .{ .scalar = .int });
    const described = try meta_types.added(a, &types);
    const introspection: Introspection = .{ .arena = a, .types = &described };
    for ([_]Node{
        .schema,
        .{ .type = .{ .named = "query_root" } },
        .{ .type = .{ .list = &.{ .named = "Int" } } },
        .{ .field = described.get("query_root").?.object.fields[0] },
        .{ .input = condition },
        .{ .enum_value = "SCALAR" },
        .{ .directive = directives[0] },
    }) |node| {
        const published = meta_types.get(node.typename()).?.object.fields;
        for (published) |field| _ = try introspection.value(node, .{ .name = field.name });
        try std.testing.expectError(Error.UnknownRootField, introspection.value(node, .{ .name = "other" }));
    }
}
