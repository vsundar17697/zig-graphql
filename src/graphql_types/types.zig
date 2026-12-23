//! A GraphQL schema as data: what a server publishes, wherever it comes from.
const std = @import("std");

pub const Error = std.mem.Allocator.Error || error{ DuplicateGraphQLTypeName, DuplicateGraphQLFieldName };

/// A type reference as it appears in a field's type, an argument's type, or
/// an input field's type -- may be wrapped in NON_NULL and/or LIST any
/// number of times around a named type. This is exactly the shape GraphQL's
/// own `__Type.ofType` introspection needs to walk (see
/// docs/decisions/0013-graphql-type-system.md).
pub const TypeRef = union(enum) {
    named: []const u8,
    list: *const TypeRef,
    non_null: *const TypeRef,
};

pub const FieldArgument = struct {
    name: []const u8,
    type: TypeRef,
    default_value: ?[]const u8 = null,
    /// What a role's permission fills it with.
    preset: ?Preset = null,

    pub const Preset = struct {
        /// The value as written.
        value: []const u8,
        /// A string that only looks like a session variable's name.
        static: bool = false,
    };

    pub fn withPreset(self: FieldArgument, preset: Preset) FieldArgument {
        var out = self;
        out.preset = preset;
        return out;
    }
};

pub const ObjectField = struct {
    name: []const u8,
    type: TypeRef,
    arguments: []const FieldArgument = &.{},
    /// Read from a table rather than given with the object.
    joined: bool = false,
};

pub const ObjectTypeDef = struct {
    name: []const u8,
    fields: []const ObjectField,
    interfaces: []const []const u8 = &.{},
};

/// Interfaces and unions come only from a remote service's schema.
pub const InterfaceTypeDef = ObjectTypeDef;

pub const UnionTypeDef = struct {
    name: []const u8,
    members: []const []const u8,
};

pub const InputField = struct {
    name: []const u8,
    type: TypeRef,
    default_value: ?[]const u8 = null,
    /// A remote schema permission's, which no published type keeps.
    preset: ?FieldArgument.Preset = null,
    /// An array column's value: as in v2, its elements may be null although
    /// the published type says otherwise.
    null_elements: bool = false,
};

pub const InputObjectTypeDef = struct {
    name: []const u8,
    fields: []const InputField,
};

pub const EnumTypeDef = struct {
    name: []const u8,
    values: []const []const u8,
};

pub const TypeDef = union(enum) {
    scalar: []const u8,
    object: ObjectTypeDef,
    input_object: InputObjectTypeDef,
    enum_: EnumTypeDef,
    interface: InterfaceTypeDef,
    union_: UnionTypeDef,

    /// The fields that can be selected from it by name.
    pub fn selectable(self: TypeDef) ?[]const ObjectField {
        return switch (self) {
            .object, .interface => |object| object.fields,
            else => null,
        };
    }

    pub fn isComposite(self: TypeDef) bool {
        return self == .object or self == .interface or self == .union_;
    }
};

/// Every named type in the schema, keyed by name -- scalars, object types,
/// input object types, enums. `TypeRef.named` values are looked up here.
/// Built once and shared read-only across every request (see
/// docs/decisions/0013-graphql-type-system.md) -- SDL rendering and
/// introspection execution are two independent pure consumers of this one
/// structure.
pub const TypeSystem = struct {
    types: std.StringArrayHashMapUnmanaged(TypeDef) = .{},
    /// Scalars whose values may be any JSON.
    open_scalars: std.StringHashMapUnmanaged(void) = .empty,
    query_type_name: []const u8 = "query_root",
    mutation_type_name: ?[]const u8 = null,
    subscription_type_name: ?[]const u8 = null,
    /// Published root field name to the generated one that lowering reads.
    root_names: std.StringHashMapUnmanaged([]const u8) = .{},
    /// Types a value can be more than one of. A fragment on one of them may
    /// not apply to every value, so its fields are kept apart from others.
    polymorphic: std.StringHashMapUnmanaged(void) = .empty,

    pub fn register(self: *TypeSystem, allocator: std.mem.Allocator, name: []const u8, definition: TypeDef) Error!void {
        const entry = try self.types.getOrPut(allocator, name);
        if (entry.found_existing) return error.DuplicateGraphQLTypeName;
        // A repeated field would answer with whichever table came first.
        switch (definition) {
            .object, .interface => |object| try distinct(allocator, object.fields),
            .input_object => |input| try distinct(allocator, input.fields),
            else => {},
        }
        entry.value_ptr.* = definition;
        switch (definition) {
            .union_ => |union_| {
                try self.polymorphic.put(allocator, name, {});
                for (union_.members) |member| try self.polymorphic.put(allocator, member, {});
            },
            .interface => try self.polymorphic.put(allocator, name, {}),
            .object => |object| if (object.interfaces.len != 0) try self.polymorphic.put(allocator, name, {}),
            else => {},
        }
    }

    /// Whether a value of the object type `concrete` is one of `condition`.
    pub fn includes(self: *const TypeSystem, condition: []const u8, concrete: []const u8) bool {
        if (std.mem.eql(u8, condition, concrete)) return true;
        const definition = self.types.get(condition) orelse return false;
        switch (definition) {
            .union_ => |union_| for (union_.members) |member| {
                if (std.mem.eql(u8, member, concrete)) return true;
            },
            .interface => {
                const object = self.types.get(concrete) orelse return false;
                if (object == .object) for (object.object.interfaces) |name| {
                    if (std.mem.eql(u8, name, condition)) return true;
                };
            },
            else => {},
        }
        return false;
    }

    /// Whether some value is both.
    pub fn overlaps(self: *const TypeSystem, one: []const u8, other: []const u8) bool {
        if (std.mem.eql(u8, one, other)) return true;
        const definition = self.types.get(one) orelse return false;
        switch (definition) {
            .object => return self.includes(other, one),
            .union_ => |union_| for (union_.members) |member| {
                if (self.includes(other, member)) return true;
            },
            .interface => {
                const names = self.types.keys();
                for (names, self.types.values()) |name, candidate| {
                    if (candidate == .object and self.includes(one, name) and self.includes(other, name)) return true;
                }
            },
            else => {},
        }
        return false;
    }

    pub fn get(self: *const TypeSystem, name: []const u8) ?TypeDef {
        return self.types.get(name);
    }
};

/// Refuses two fields of one name.
pub fn distinct(allocator: std.mem.Allocator, fields: anytype) Error!void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    for (fields) |field| {
        if ((try seen.getOrPut(allocator, field.name)).found_existing) return error.DuplicateGraphQLFieldName;
    }
}
