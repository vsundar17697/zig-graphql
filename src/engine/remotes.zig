//! Remote GraphQL services composed into the operator's schema (ADR 0019): the
//! committed schema is published, and the root fields of one service in one
//! operation go to it as one document.

const std = @import("std");
const schema = @import("schema");
const graphql_schema = @import("graphql_schema");
const graphql_parser = @import("graphql_parser");
const request_template = @import("request_template");
const roles_mod = @import("roles.zig");

const Allocator = std.mem.Allocator;
const Types = graphql_schema.TypeSystem;
const TypeDef = graphql_schema.TypeDef;
const TypeRef = graphql_schema.TypeRef;
const Place = graphql_parser.Place;
const Reasons = graphql_parser.Reasons;
const Field = graphql_parser.Field;
const Declaration = schema.metadata.RemoteSchema;
const Names = std.StringHashMapUnmanaged([]const u8);

pub const Error = Allocator.Error || graphql_schema.Error || error{ InvalidRemoteSchema, RemoteCollision, UnknownRole };

/// A service is given no longer than this.
pub const max_timeout_seconds = 600;

pub const Remote = struct {
    declared: Declaration,
    /// Its schema as it declares it, for what is sent to it.
    own: Types,
    /// Its type names to the published ones, where they differ, and back.
    published: Names = .empty,
    original: Names = .empty,
    /// `Type.published` to the service's own name of the field, where renamed.
    fields: Names = .empty,

    fn ownName(self: *const Remote, name: []const u8) []const u8 {
        return self.original.get(name) orelse name;
    }
};

pub const Root = struct {
    /// Index into `Remotes.items`.
    remote: usize,
    /// The field's name at the service. Empty for a namespace, which is no
    /// field of it.
    name: []const u8,
};

/// A value a role's permission puts into a call.
pub const Preset = struct {
    argument: []const u8,
    /// The argument's type at the service.
    type: TypeRef,
    value: union(enum) {
        literal: std.json.Value,
        /// A session variable's name, in lower case.
        session: []const u8,
        /// An object of a type whose every field is preset.
        object,
    },
};

/// A role's presets for one service, by `Type.field` for arguments and by the
/// type for the fields of an input object, in the service's names.
pub const Presets = std.StringHashMapUnmanaged([]const Preset);

pub const Remotes = struct {
    items: []const Remote = &.{},
    /// Each permitted role's presets, one map for each of `items`.
    presets: std.StringHashMapUnmanaged([]Presets) = .empty,
    /// By published name, those under a namespace as `namespace.name`.
    query: std.StringHashMapUnmanaged(Root) = .empty,
    mutation: std.StringHashMapUnmanaged(Root) = .empty,
    /// The type names that are a remote's, which another may share.
    types: std.StringHashMapUnmanaged(void) = .empty,

    pub fn find(self: *const Remotes, operation: graphql_parser.OperationType, name: []const u8) ?Root {
        return switch (operation) {
            .query => self.query.get(name),
            .mutation => self.mutation.get(name),
            .subscription => null,
        };
    }
};

fn renamed(arena: Allocator, renaming: Declaration.Renaming, name: []const u8) Allocator.Error![]const u8 {
    return renaming.mapping.map.get(name) orelse
        try std.mem.concat(arena, u8, &.{ renaming.prefix, name, renaming.suffix });
}

/// `name` under its new name, which the renaming declared at `at` gives it.
fn soundName(arena: Allocator, renaming: Declaration.Renaming, name: []const u8, at: *const Place, reasons: Reasons) Error![]const u8 {
    const out = try renamed(arena, renaming, name);
    if (schema.isName(out)) return out;
    return reasons.refuse(error.InvalidRemoteSchema, at, "it makes '{s}' of '{s}', which is no GraphQL name", .{ out, name });
}

fn mapped(remote: *const Remote, name: []const u8) []const u8 {
    return remote.published.get(name) orelse name;
}

fn publishedRef(arena: Allocator, remote: *const Remote, ref: TypeRef) Allocator.Error!TypeRef {
    switch (ref) {
        .named => |name| return .{ .named = mapped(remote, name) },
        inline .list, .non_null => |inner, tag| {
            const boxed = try arena.create(TypeRef);
            boxed.* = try publishedRef(arena, remote, inner.*);
            return @unionInit(TypeRef, @tagName(tag), boxed);
        },
    }
}

fn publishedFields(arena: Allocator, remote: *const Remote, fields: []const graphql_schema.ObjectField) Allocator.Error![]graphql_schema.ObjectField {
    const out = try arena.dupe(graphql_schema.ObjectField, fields);
    for (out) |*field| {
        field.type = try publishedRef(arena, remote, field.type);
        const arguments = try arena.dupe(graphql_schema.FieldArgument, field.arguments);
        for (arguments) |*argument| argument.type = try publishedRef(arena, remote, argument.type);
        field.arguments = arguments;
    }
    return out;
}

/// The published name of the field `name` of the service's type `type_name`.
pub fn fieldName(arena: Allocator, declared: Declaration, type_name: []const u8, name: []const u8) Allocator.Error![]const u8 {
    const renaming = declared.field_names.map.get(type_name) orelse return name;
    return renamed(arena, renaming, name);
}

fn renamedFields(arena: Allocator, remote: *const Remote, own_type: []const u8, fields: []const graphql_schema.ObjectField) Allocator.Error![]const graphql_schema.ObjectField {
    const out = try publishedFields(arena, remote, fields);
    for (out) |*field| field.name = try fieldName(arena, remote.declared, own_type, field.name);
    return out;
}

/// Every name given must be of a field there is, no two fields of a type may be
/// published alike, and a type must name an interface's fields as it does.
fn renameFields(arena: Allocator, remote: *Remote, at: *const Place, reasons: Reasons) Error!void {
    const own = &remote.own;
    const wrong = error.InvalidRemoteSchema;
    const listed_at = at.field("field_names");
    for (remote.declared.field_names.map.keys(), remote.declared.field_names.map.values()) |type_name, renaming| {
        const here = listed_at.field(type_name);
        const definition = own.get(type_name) orelse return reasons.refuse(wrong, &here, "the service has no type '{s}'", .{type_name});
        if (isRoot(own, type_name)) return reasons.refuse(wrong, &here, "'root_fields' and 'mutation_fields' name the fields of '{s}'", .{type_name});
        if (definition.selectable() == null) return reasons.refuse(wrong, &here, "'{s}' has no fields that are answered", .{type_name});
        for (renaming.mapping.map.keys()) |name| if (!hasField(own, type_name, name))
            return reasons.refuse(wrong, &here.field("mapping"), "'{s}' has no field '{s}'", .{ type_name, name });
    }
    for (own.types.keys(), own.types.values()) |type_name, definition| {
        if (isRoot(own, type_name)) continue;
        const object = switch (definition) {
            .object, .interface => |object| object,
            else => continue,
        };
        const here = listed_at.field(type_name);
        var taken_names: std.StringHashMapUnmanaged(void) = .empty;
        if (remote.declared.field_names.map.get(type_name)) |renaming| for (object.fields) |field| {
            const name = try soundName(arena, renaming, field.name, &here, reasons);
            if ((try taken_names.getOrPut(arena, name)).found_existing) return reasons.refuse(wrong, &here, "it makes '{s}' of two fields", .{name});
            if (std.mem.eql(u8, name, field.name)) continue;
            try remote.fields.put(arena, try std.mem.concat(arena, u8, &.{ type_name, ".", name }), field.name);
        };
        for (object.interfaces) |interface| {
            const promised = own.get(interface) orelse continue;
            for (promised.selectable() orelse continue) |field| {
                const one = try fieldName(arena, remote.declared, type_name, field.name);
                const other = try fieldName(arena, remote.declared, interface, field.name);
                if (!std.mem.eql(u8, one, other))
                    return reasons.refuse(wrong, &listed_at, "'{s}' would be '{s}' in '{s}', and '{s}' in '{s}', which implements it", .{ field.name, other, interface, one, type_name });
            }
        }
    }
}

fn publishedNames(arena: Allocator, remote: *const Remote, names: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try arena.dupe([]const u8, names);
    for (out) |*name| name.* = mapped(remote, name.*);
    return out;
}

fn publishedType(arena: Allocator, remote: *const Remote, name: []const u8, definition: TypeDef) Allocator.Error!TypeDef {
    return switch (definition) {
        .scalar => definition,
        .enum_ => |enumeration| .{ .enum_ = .{ .name = name, .values = enumeration.values } },
        .object => |object| .{ .object = .{ .name = name, .fields = try renamedFields(arena, remote, remote.ownName(name), object.fields), .interfaces = try publishedNames(arena, remote, object.interfaces) } },
        .interface => |object| .{ .interface = .{ .name = name, .fields = try renamedFields(arena, remote, remote.ownName(name), object.fields), .interfaces = try publishedNames(arena, remote, object.interfaces) } },
        .union_ => |union_| .{ .union_ = .{ .name = name, .members = try publishedNames(arena, remote, union_.members) } },
        .input_object => |input| input: {
            const fields = try arena.dupe(graphql_schema.InputField, input.fields);
            for (fields) |*field| field.type = try publishedRef(arena, remote, field.type);
            break :input .{ .input_object = .{ .name = name, .fields = fields } };
        },
    };
}

fn isRoot(own: *const Types, name: []const u8) bool {
    for ([_]?[]const u8{ own.query_type_name, own.mutation_type_name, own.subscription_type_name }) |root| {
        if (std.mem.eql(u8, name, root orelse continue)) return true;
    }
    return false;
}

fn isBuiltin(name: []const u8) bool {
    for ([_][]const u8{ "Int", "Float", "String", "Boolean", "ID" }) |builtin| {
        if (std.mem.eql(u8, name, builtin)) return true;
    }
    return false;
}

/// Its root types are not published, so nothing may lead to one.
fn rootsApart(own: *const Types, at: *const Place, reasons: Reasons) Error!void {
    for (own.types.keys(), own.types.values()) |holder, definition| {
        const names = if (definition == .union_) definition.union_.members else &.{};
        for (names) |name| if (isRoot(own, name))
            return reasons.refuse(error.InvalidRemoteSchema, at, "'{s}' lists '{s}', where operations start, which is not published", .{ holder, name });
        for (definition.selectable() orelse continue) |field| if (isRoot(own, field.type.innermost()))
            return reasons.refuse(error.InvalidRemoteSchema, at, "'{s}.{s}' answers '{s}', where operations start, which is not published", .{ holder, field.name, field.type.innermost() });
    }
}

/// Adds every remote's types and root fields to `types`. Nothing published
/// already, locally or by an earlier remote, is replaced or shared, but for
/// scalars of one name.
pub fn publish(arena: Allocator, types: *Types, declarations: []const Declaration, reasons: Reasons) Error!Remotes {
    const wrong = error.InvalidRemoteSchema;
    const top: Place = .{};
    const listed_at = top.field("remote_schemas");
    var composed: Remotes = .{};
    const items = try arena.alloc(Remote, declarations.len);
    for (declarations, items, 0..) |declared, *remote, index| {
        const at = listed_at.item(index);
        const name_at = at.field("name");
        if (declared.name.len == 0) return reasons.refuse(wrong, &name_at, "expected a name", .{});
        for (declarations[0..index]) |earlier| if (std.mem.eql(u8, earlier.name, declared.name))
            return reasons.refuse(wrong, &name_at, "'{s}' is declared twice", .{declared.name});
        if (declared.namespace.len != 0 and !schema.isName(declared.namespace))
            return reasons.refuse(wrong, &at.field("namespace"), "'{s}' is no GraphQL name", .{declared.namespace});
        try request_template.checkCall(declared, max_timeout_seconds, wrong, &at, reasons);
        const sdl_at = at.field("sdl");
        remote.* = .{ .declared = declared, .own = graphql_schema.readSdl(arena, declared.sdl, &sdl_at, reasons) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else wrong };
        const own = &remote.own;
        try rootsApart(own, &sdl_at, reasons);

        const types_at = at.field("type_names");
        for (declared.type_names.mapping.map.keys()) |name| {
            if (own.get(name) == null) return reasons.refuse(wrong, &types_at.field("mapping"), "the service has no type '{s}'", .{name});
            if (isRoot(own, name) or isBuiltin(name)) return reasons.refuse(wrong, &types_at.field("mapping"), "'{s}' is not published, or is a type of GraphQL itself, and gets no other name", .{name});
        }
        for (own.types.keys(), own.types.values()) |name, definition| {
            if (isRoot(own, name) or isBuiltin(name)) continue;
            // A scalar keeps its name unless one is given: it is one type.
            if (definition == .scalar and !declared.type_names.mapping.map.contains(name)) continue;
            const other = try soundName(arena, declared.type_names, name, &types_at, reasons);
            if (std.mem.eql(u8, other, name)) continue;
            try remote.published.put(arena, name, other);
            const back = try remote.original.getOrPut(arena, other);
            if (back.found_existing) return reasons.refuse(error.RemoteCollision, &types_at, "it makes '{s}' of two types", .{other});
            back.value_ptr.* = name;
        }

        try renameFields(arena, remote, &at, reasons);
        // A name to be changed must be one there is.
        const mutations = own.mutation_type_name orelse own.query_type_name;
        const roots_at = at.field("root_fields");
        for (declared.root_fields.mapping.map.keys()) |name| {
            if (!hasField(own, own.query_type_name, name) and
                (declared.mutation_fields != null or !hasField(own, mutations, name)))
                return reasons.refuse(wrong, &roots_at.field("mapping"), "the service has no root field '{s}'", .{name});
        }
        const mutations_at = at.field("mutation_fields");
        if (declared.mutation_fields) |renaming| for (renaming.mapping.map.keys()) |name| {
            if (own.mutation_type_name == null or !hasField(own, mutations, name))
                return reasons.refuse(wrong, &mutations_at.field("mapping"), "the service has no mutation '{s}'", .{name});
        };
        try compose(arena, types, &composed.types, remote, index, &composed.query, &composed.mutation, &at, reasons);
    }
    composed.items = items;
    return composed;
}

/// Adds one view of a service to one schema.
fn compose(
    arena: Allocator,
    types: *Types,
    remote_types: *std.StringHashMapUnmanaged(void),
    remote: *const Remote,
    index: usize,
    query_roots: *std.StringHashMapUnmanaged(Root),
    mutation_roots: *std.StringHashMapUnmanaged(Root),
    at: *const Place,
    reasons: Reasons,
) Error!void {
    const own = &remote.own;
    // Its fields may be of a built-in scalar nothing local is.
    for (own.types.keys(), own.types.values()) |name, definition| {
        if (isBuiltin(name) and types.get(name) == null) try types.register(arena, name, definition);
    }
    for (own.types.keys(), own.types.values()) |name, definition| {
        if (isRoot(own, name) or isBuiltin(name)) continue;
        const other = mapped(remote, name);
        const made = try publishedType(arena, remote, other, definition);
        if (types.get(other)) |existing| {
            // As v2, one definition from two places is one type. Only between
            // services where it has fields, which a table's type does not share.
            const leaf = made == .scalar or made == .enum_ or made == .input_object;
            if ((made == .scalar and existing == .scalar) or
                ((leaf or remote_types.contains(other)) and sameType(existing, made))) continue;
            return reasons.refuse(error.RemoteCollision, at, "the schema has another type '{s}' already: 'type_names' gives the service's a name of its own", .{other});
        }
        try types.register(arena, other, made);
        try remote_types.put(arena, other, {});
    }

    const declared = &remote.declared;
    const naming: RootNames = .{ .renaming = declared.root_fields, .at = &at.field("root_fields"), .reasons = reasons };
    try publishRoots(arena, types, query_roots, remote, index, own.query_type_name, types.query_type_name, naming);
    if (own.mutation_type_name) |root| {
        const name = types.mutation_type_name orelse "mutation_root";
        if (types.mutation_type_name == null) {
            try types.register(arena, name, .{ .object = .{ .name = name, .fields = &.{} } });
            types.mutation_type_name = name;
        }
        try publishRoots(arena, types, mutation_roots, remote, index, root, name, if (declared.mutation_fields) |own_names|
            .{ .renaming = own_names, .at = &at.field("mutation_fields"), .reasons = reasons }
        else
            naming);
    }
}

fn sameRef(one: TypeRef, other: TypeRef) bool {
    if (std.meta.activeTag(one) != std.meta.activeTag(other)) return false;
    return switch (one) {
        .named => |name| std.mem.eql(u8, name, other.named),
        .list => |inner| sameRef(inner.*, other.list.*),
        .non_null => |inner| sameRef(inner.*, other.non_null.*),
    };
}

/// Equal but for spacing.
fn sameText(one: []const u8, other: []const u8) bool {
    var a: usize = 0;
    var b: usize = 0;
    var quoted = false;
    while (true) {
        if (!quoted) {
            while (a < one.len and std.ascii.isWhitespace(one[a])) a += 1;
            while (b < other.len and std.ascii.isWhitespace(other[b])) b += 1;
        }
        if (a == one.len or b == other.len) return a == one.len and b == other.len;
        if (one[a] != other[b]) return false;
        if (one[a] == '"') quoted = !quoted;
        a += 1;
        b += 1;
    }
}

fn listed(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

fn within(part: []const []const u8, whole: []const []const u8) bool {
    for (part) |name| if (!listed(whole, name)) return false;
    return true;
}

fn fieldNamed(fields: []const graphql_schema.ObjectField, name: []const u8) ?graphql_schema.ObjectField {
    for (fields) |field| if (std.mem.eql(u8, field.name, name)) return field;
    return null;
}

fn argumentNamed(arguments: []const graphql_schema.FieldArgument, name: []const u8) ?graphql_schema.FieldArgument {
    for (arguments) |argument| if (std.mem.eql(u8, argument.name, name)) return argument;
    return null;
}

/// A role's permission for one service, and where it is declared.
const Permission = struct {
    own: *const Types,
    permitted: *const Types,
    at: *const Place,
    reasons: Reasons,

    fn refuse(self: Permission, comptime format: []const u8, args: anytype) Error {
        return self.reasons.refuse(error.InvalidRemoteSchema, self.at, format, args);
    }

    /// It may leave things out and preset arguments. It may not add to the
    /// service's schema, change it, or leave out what a call cannot do without.
    fn check(self: Permission) Error!void {
        const own = self.own;
        const permitted = self.permitted;
        if (!std.mem.eql(u8, own.query_type_name, permitted.query_type_name))
            return self.refuse("queries start at '{s}' here, and at '{s}' in the service's schema", .{ permitted.query_type_name, own.query_type_name });
        if (permitted.mutation_type_name) |name| {
            const real = own.mutation_type_name orelse return self.refuse("the service has no mutations", .{});
            if (!std.mem.eql(u8, real, name)) return self.refuse("mutations start at '{s}' here, and at '{s}' in the service's schema", .{ name, real });
        }
        for (permitted.types.keys(), permitted.types.values()) |name, definition| {
            if (isBuiltin(name)) continue;
            const real = own.get(name) orelse return self.refuse("the service has no type '{s}'", .{name});
            if (std.meta.activeTag(real) != std.meta.activeTag(definition)) return self.refuse("'{s}' is of another kind in the service's schema", .{name});
            switch (definition) {
                .scalar => {},
                .enum_ => |enumeration| try self.within(name, enumeration.values, real.enum_.values),
                .union_ => |union_| try self.within(name, union_.members, real.union_.members),
                .input_object => |input| {
                    for (input.fields) |field| try self.same(name, field, for (real.input_object.fields) |candidate| {
                        if (std.mem.eql(u8, candidate.name, field.name)) break candidate;
                    } else null);
                    for (real.input_object.fields) |declared| {
                        if (declared.type != .non_null or declared.default_value != null) continue;
                        for (input.fields) |field| {
                            if (std.mem.eql(u8, field.name, declared.name)) break;
                        } else return self.refuse("'{s}' cannot be sent without '{s}', which is left out", .{ name, declared.name });
                    }
                },
                .object, .interface => |object| {
                    const whole = if (real == .object) real.object else real.interface;
                    try self.within(name, object.interfaces, whole.interfaces);
                    for (object.fields) |field| {
                        const declared = fieldNamed(whole.fields, field.name) orelse
                            return self.refuse("'{s}' has no '{s}' in the service's schema", .{ name, field.name });
                        if (!sameRef(field.type, declared.type))
                            return self.refuse("'{s}.{s}' is '{f}' here, and '{f}' in the service's schema", .{ name, field.name, field.type, declared.type });
                        for (field.arguments) |argument| try self.same(field.name, argument, argumentNamed(declared.arguments, argument.name));
                        for (declared.arguments) |full| {
                            if (full.type == .non_null and full.default_value == null and argumentNamed(field.arguments, full.name) == null)
                                return self.refuse("'{s}.{s}' cannot be asked without '{s}', which is left out", .{ name, field.name, full.name });
                        }
                    }
                },
            }
        }
    }

    fn within(self: Permission, name: []const u8, part: []const []const u8, whole: []const []const u8) Error!void {
        for (part) |one| if (!listed(whole, one)) return self.refuse("'{s}' has no '{s}' in the service's schema", .{ name, one });
    }

    /// Whether the argument or input field `given` of `holder` is as the
    /// service declares it. A default may be left out.
    fn same(self: Permission, holder: []const u8, given: anytype, declared: ?@TypeOf(given)) Error!void {
        const real = declared orelse return self.refuse("'{s}' has no '{s}' in the service's schema", .{ holder, given.name });
        if (!sameRef(given.type, real.type))
            return self.refuse("'{s}' of '{s}' is '{f}' here, and '{f}' in the service's schema", .{ given.name, holder, given.type, real.type });
        const value = given.default_value orelse return;
        if (real.default_value == null or !sameText(value, real.default_value.?))
            return self.refuse("'{s}' of '{s}' has another default in the service's schema", .{ given.name, holder });
    }

    /// A field selected through an interface is preset as the interface says,
    /// so it must say what every type implementing it says, or a preset is
    /// passed by.
    fn consistent(self: Permission) Error!void {
        const permitted = self.permitted;
        for (permitted.types.keys(), permitted.types.values()) |name, definition| {
            if (definition != .interface) continue;
            for (permitted.types.keys(), permitted.types.values()) |other, implementer| {
                const real = self.own.get(other) orelse continue;
                const interfaces = switch (real) {
                    .object, .interface => |object| object.interfaces,
                    else => continue,
                };
                if (!listed(interfaces, name)) continue;
                for (definition.interface.fields) |promised| {
                    const given = fieldNamed(implementer.selectable().?, promised.name) orelse continue;
                    if (!presetsAgree(promised, given))
                        return self.refuse("'{s}' is preset one way in '{s}' and another in '{s}', which implements it, so one could be asked past the other", .{ promised.name, name, other });
                }
            }
        }
    }

    /// The preset as the service is sent it, or where to read it from.
    fn preset(self: Permission, arena: Allocator, argument: graphql_schema.FieldArgument) Error!Preset {
        const declared = argument.preset.?;
        const parsed = graphql_parser.parse(arena, try std.mem.concat(arena, u8, &.{ "{ f(a: ", declared.value, ") }" })) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else self.refuse("the preset of '{s}' is no value", .{argument.name});
        const value = parsed.operations[0].selection_set[0].field.arguments[0].value;
        if (!declared.static and value == .string and std.ascii.startsWithIgnoreCase(value.string, "x-hasura-")) {
            // One session variable is one value.
            const inner = if (argument.type == .non_null) argument.type.non_null.* else argument.type;
            const kind = if (inner == .named) self.own.get(inner.named) else null;
            if (kind == null or (kind.? != .scalar and kind.? != .enum_))
                return self.refuse("'{s}' is '{f}', which one session variable cannot fill", .{ argument.name, argument.type });
            return .{ .argument = argument.name, .type = argument.type, .value = .{ .session = try std.ascii.allocLowerString(arena, value.string) } };
        }
        const literal = coerced: {
            if (value == .variable) break :coerced error.InvalidVariableValue;
            const held = graphql_schema.coerceValue(arena, self.own, argument.type, value) catch |err| break :coerced err;
            break :coerced graphql_parser.toJson(arena, held);
        } catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else self.refuse("the preset of '{s}' is no '{f}'", .{ argument.name, argument.type });
        return .{ .argument = argument.name, .type = argument.type, .value = .{ .literal = literal } };
    }

    /// Whether `ref` is of a wholly preset type. v2 was not measured on a list
    /// of one, so it is refused.
    fn isWhole(self: Permission, whole: *const std.StringHashMapUnmanaged(void), ref: TypeRef) Error!bool {
        return switch (ref) {
            .named => |name| whole.contains(name),
            .non_null => |inner| self.isWhole(whole, inner.*),
            .list => |inner| if (try self.isWhole(whole, inner.*))
                self.refuse("every field of '{s}' is preset, and a list of it cannot be", .{ref.innermost()})
            else
                false,
        };
    }
};

fn presetsAgree(one: graphql_schema.ObjectField, other: graphql_schema.ObjectField) bool {
    for ([_][2]graphql_schema.ObjectField{ .{ one, other }, .{ other, one } }) |pair| {
        for (pair[0].arguments) |argument| {
            const preset = argument.preset orelse continue;
            const matched = (argumentNamed(pair[1].arguments, argument.name) orelse return false).preset orelse return false;
            if (preset.static != matched.static or !sameText(preset.value, matched.value)) return false;
        }
    }
    return true;
}

/// Gives each role its permitted part of each service: the fields in its
/// schema, the values filled in for it, and the session variables those read.
pub fn permit(arena: Allocator, composed: *Remotes, registry: *roles_mod.Registry, reasons: Reasons) Error!void {
    const top: Place = .{};
    const listed_at = top.field("remote_schemas");
    for (composed.items, 0..) |*remote, index| {
        const remote_at = listed_at.item(index);
        const roles_at = remote_at.field("roles");
        for (remote.declared.roles, 0..) |permission, position| {
            const at = roles_at.item(position);
            for (remote.declared.roles[0..position]) |earlier| if (std.mem.eql(u8, earlier.role, permission.role))
                return reasons.refuse(error.InvalidRemoteSchema, &at.field("role"), "'{s}' is declared twice", .{permission.role});
            const role = registry.getPtr(permission.role) orelse
                return reasons.refuse(error.UnknownRole, &at.field("role"), "'{s}' is no role", .{permission.role});
            const sdl_at = at.field("sdl");
            var permitted = graphql_schema.readPermissionSdl(arena, permission.sdl, &sdl_at, reasons) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRemoteSchema;
            const judged: Permission = .{ .own = &remote.own, .permitted = &permitted, .at = &sdl_at, .reasons = reasons };
            try judged.check();
            try judged.consistent();

            // A preset argument or input field leaves the role's schema.
            var presets: Presets = .empty;
            // Input types with nothing left: as in v2, a value of one is always sent.
            var whole: std.StringHashMapUnmanaged(void) = .empty;
            var changed = true;
            while (changed) {
                changed = false;
                for (permitted.types.keys(), permitted.types.values()) |name, *definition| {
                    if (definition.* != .input_object or whole.contains(name)) continue;
                    var kept: std.ArrayListUnmanaged(graphql_schema.InputField) = .empty;
                    var filled: std.ArrayListUnmanaged(Preset) = .empty;
                    try filled.appendSlice(arena, presets.get(name) orelse &.{});
                    for (definition.input_object.fields) |field| {
                        const full = for (remote.own.get(name).?.input_object.fields) |candidate| {
                            if (std.mem.eql(u8, candidate.name, field.name)) break candidate;
                        } else unreachable;
                        if (field.preset) |preset| {
                            try filled.append(arena, try judged.preset(arena, .{ .name = field.name, .type = full.type, .preset = preset }));
                        } else if (try judged.isWhole(&whole, full.type)) {
                            try filled.append(arena, .{ .argument = field.name, .type = full.type, .value = .object });
                        } else try kept.append(arena, field);
                    }
                    if (kept.items.len == definition.input_object.fields.len) continue;
                    definition.input_object.fields = kept.items;
                    try presets.put(arena, name, filled.items);
                    if (kept.items.len == 0) try whole.put(arena, name, {});
                    changed = true;
                }
            }
            for (permitted.types.keys(), permitted.types.values()) |name, *definition| {
                const object = switch (definition.*) {
                    .object, .interface => |*object| object,
                    else => continue,
                };
                const fields = try arena.dupe(graphql_schema.ObjectField, object.fields);
                for (fields) |*field| {
                    var kept: std.ArrayListUnmanaged(graphql_schema.FieldArgument) = .empty;
                    var filled: std.ArrayListUnmanaged(Preset) = .empty;
                    for (field.arguments) |argument| {
                        if (argument.preset == null) {
                            if (try judged.isWhole(&whole, argument.type)) {
                                try filled.append(arena, .{ .argument = argument.name, .type = argument.type, .value = .object });
                            } else try kept.append(arena, argument);
                            continue;
                        }
                        const made = try judged.preset(arena, argumentNamed(fieldNamed(remote.own.get(name).?.selectable().?, field.name).?.arguments, argument.name).?.withPreset(argument.preset.?));
                        try filled.append(arena, made);
                    }
                    field.arguments = kept.items;
                    if (filled.items.len != 0) try presets.put(arena, try std.mem.concat(arena, u8, &.{ name, ".", field.name }), filled.items);
                }
                object.fields = fields;
            }
            var emptied = whole.keyIterator();
            while (emptied.next()) |name| _ = permitted.types.orderedRemove(name.*);

            const view: Remote = .{ .declared = remote.declared, .own = permitted, .published = remote.published, .original = remote.original, .fields = remote.fields };
            var targets: [2]?*roles_mod.Role = .{ role, null };
            if (role.backend) |backend| targets[1] = @constCast(backend);
            for (targets) |target| {
                const scoped = target orelse continue;
                var query_roots: std.StringHashMapUnmanaged(Root) = .empty;
                var mutation_roots: std.StringHashMapUnmanaged(Root) = .empty;
                try compose(arena, &scoped.type_system, &composed.types, &view, index, &query_roots, &mutation_roots, &remote_at, reasons);
                var values = presets.valueIterator();
                while (values.next()) |filled| for (filled.*) |one| {
                    if (one.value == .session) try scoped.claim_names.put(arena, one.value.session, {});
                };
            }
            const entry = try composed.presets.getOrPut(arena, permission.role);
            if (!entry.found_existing) {
                entry.value_ptr.* = try arena.alloc(Presets, composed.items.len);
                @memset(entry.value_ptr.*, .empty);
            }
            entry.value_ptr.*[index] = presets;
        }
    }
}

fn hasField(types: *const Types, type_name: []const u8, field: []const u8) bool {
    const definition = types.get(type_name) orelse return false;
    for (definition.selectable() orelse return false) |candidate| {
        if (std.mem.eql(u8, candidate.name, field)) return true;
    }
    return false;
}

/// How a service's root fields are named, and where that is declared.
const RootNames = struct { renaming: Declaration.Renaming, at: *const Place, reasons: Reasons };

fn publishRoots(
    arena: Allocator,
    types: *Types,
    roots: *std.StringHashMapUnmanaged(Root),
    remote: *const Remote,
    index: usize,
    own_root: []const u8,
    root: []const u8,
    naming: RootNames,
) Error!void {
    const reasons = naming.reasons;
    const namespace = remote.declared.namespace;
    const declared = remote.own.get(own_root).?.object.fields;
    const fields = try publishedFields(arena, remote, declared);
    for (fields, declared) |*field, before| {
        field.name = try soundName(arena, naming.renaming, before.name, naming.at, reasons);
        const key = if (namespace.len == 0) field.name else try std.mem.concat(arena, u8, &.{ namespace, ".", field.name });
        if (namespace.len == 0 and (hasField(types, root, field.name) or types.root_names.contains(field.name)))
            return reasons.refuse(error.RemoteCollision, naming.at, "the schema has a root field '{s}' already: another name here, or a 'namespace', keeps them apart", .{field.name});
        const entry = try roots.getOrPut(arena, key);
        if (entry.found_existing) return reasons.refuse(error.RemoteCollision, naming.at, "it makes '{s}' of two root fields", .{field.name});
        entry.value_ptr.* = .{ .remote = index, .name = before.name };
    }
    var added: []const graphql_schema.ObjectField = fields;
    if (namespace.len != 0) {
        const at = naming.at.above.?.field("namespace");
        // As v2 names it: the namespace, then the service's name of its root.
        const name = try std.mem.concat(arena, u8, &.{ namespace, own_root });
        if (types.get(name) != null) return reasons.refuse(error.RemoteCollision, &at, "the schema has a type '{s}' already", .{name});
        try types.register(arena, name, .{ .object = .{ .name = name, .fields = fields } });
        if (hasField(types, root, namespace) or types.root_names.contains(namespace))
            return reasons.refuse(error.RemoteCollision, &at, "the schema has a root field '{s}' already", .{namespace});
        try roots.put(arena, namespace, .{ .remote = index, .name = "" });
        added = try arena.dupe(graphql_schema.ObjectField, &.{.{ .name = namespace, .type = .{ .named = name } }});
    }
    const target = &types.types.getPtr(root).?.object;
    target.fields = try std.mem.concat(arena, graphql_schema.ObjectField, &.{ target.fields, added });
}

fn sameDefault(one: ?[]const u8, other: ?[]const u8) bool {
    if (one == null or other == null) return one == null and other == null;
    return sameText(one.?, other.?);
}

/// The same promises, in any order.
fn sameType(one: TypeDef, other: TypeDef) bool {
    if (std.meta.activeTag(one) != std.meta.activeTag(other)) return false;
    switch (one) {
        .scalar => return true,
        .enum_ => |a| return a.values.len == other.enum_.values.len and within(a.values, other.enum_.values),
        .union_ => |a| return a.members.len == other.union_.members.len and within(a.members, other.union_.members),
        .input_object => |a| {
            const b = other.input_object;
            if (a.fields.len != b.fields.len) return false;
            for (a.fields) |field| {
                const twin = for (b.fields) |candidate| {
                    if (std.mem.eql(u8, candidate.name, field.name)) break candidate;
                } else return false;
                if (!sameRef(field.type, twin.type) or !sameDefault(field.default_value, twin.default_value)) return false;
            }
            return true;
        },
        .object, .interface => |a| {
            const b = if (other == .object) other.object else other.interface;
            if (a.fields.len != b.fields.len or a.interfaces.len != b.interfaces.len or !within(a.interfaces, b.interfaces)) return false;
            for (a.fields) |field| {
                const twin = fieldNamed(b.fields, field.name) orelse return false;
                if (!sameRef(field.type, twin.type) or field.arguments.len != twin.arguments.len) return false;
                for (field.arguments) |argument| {
                    const match = argumentNamed(twin.arguments, argument.name) orelse return false;
                    if (!sameRef(argument.type, match.type) or !sameDefault(argument.default_value, match.default_value)) return false;
                }
            }
            return true;
        },
    }
}

/// The services' own names of their query and mutation types.
pub fn rootNames(arena: Allocator, sdl: []const u8, reasons: Reasons) error{ OutOfMemory, InvalidRemoteSchema }!struct { query: []const u8, mutation: ?[]const u8, subscription: ?[]const u8 } {
    const own = graphql_schema.readSdl(arena, sdl, &.{}, reasons) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRemoteSchema;
    return .{ .query = own.query_type_name, .mutation = own.mutation_type_name, .subscription = own.subscription_type_name };
}

/// What is sent to a service.
pub const Call = struct { query: []const u8, variables: std.json.Value };

/// The presets of a role's call, and the session variables they read.
pub const Bound = struct {
    presets: *const Presets,
    /// Session variable names in lower case to their values.
    session: std.json.Value,
};

pub const SessionError = error{ MissingSessionClaim, InvalidSessionClaim };

const Writer = struct {
    arena: Allocator,
    remote: *const Remote,
    bound: ?Bound,
    body: std.ArrayListUnmanaged(u8) = .empty,
    declarations: std.ArrayListUnmanaged(u8) = .empty,
    variables: std.json.ObjectMap = .empty,

    fn add(self: *Writer, text: []const u8) Allocator.Error!void {
        try self.body.appendSlice(self.arena, text);
    }

    const FillError = Allocator.Error || SessionError || error{InvalidRemoteSchema};

    /// `value` with the role's presets in every input object of it that has them.
    fn fill(self: *Writer, ref: TypeRef, value: std.json.Value) FillError!std.json.Value {
        const bound = self.bound orelse return value;
        switch (ref) {
            .non_null => |inner| return self.fill(inner.*, value),
            .list => |inner| {
                if (value != .array) return self.fill(inner.*, value);
                var out: std.json.Array = .init(self.arena);
                for (value.array.items) |item| try out.append(try self.fill(inner.*, item));
                return .{ .array = out };
            },
            .named => |name| {
                if (value != .object) return value;
                const definition = self.remote.own.get(name) orelse return value;
                if (definition != .input_object) return value;
                var out = try value.object.clone(self.arena);
                for (definition.input_object.fields) |field| {
                    if (out.getPtr(field.name)) |given| given.* = try self.fill(field.type, given.*);
                }
                for (bound.presets.get(name) orelse &.{}) |preset| {
                    // The role's schema has no such field.
                    if (out.contains(preset.argument)) return error.InvalidRemoteSchema;
                    try out.put(self.arena, preset.argument, try self.presetValue(preset));
                }
                return .{ .object = out };
            },
        }
    }

    fn presetValue(self: *Writer, preset: Preset) FillError!std.json.Value {
        return switch (preset.value) {
            .literal => |literal| literal,
            .session => |name| value: {
                const held = self.bound.?.session.object.get(name) orelse return error.MissingSessionClaim;
                if (held == .null) return error.InvalidSessionClaim;
                // A header is text, which a number or truth value may be given as.
                const value = graphql_schema.coerceValue(self.arena, &self.remote.own, preset.type, try graphql_parser.fromJson(self.arena, held)) catch |err|
                    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidSessionClaim;
                break :value try graphql_parser.toJson(self.arena, value);
            },
            .object => try self.fill(preset.type, .{ .object = .empty }),
        };
    }

    /// Every value goes as a variable, so nothing a caller wrote becomes part
    /// of the document.
    fn arguments(self: *Writer, field: Field, declared: []const graphql_schema.FieldArgument, presets: []const Preset) !void {
        var written: usize = 0;
        for (field.arguments) |argument| {
            const ref = for (declared) |candidate| {
                if (std.mem.eql(u8, candidate.name, argument.name)) break candidate.type;
            } else return error.InvalidRemoteSchema;
            // The role's schema has no such argument, and this is why it may not.
            for (presets) |filled| if (std.mem.eql(u8, filled.argument, argument.name)) return error.InvalidRemoteSchema;
            try self.pass(&written, argument.name, ref, try self.fill(ref, try graphql_parser.toJson(self.arena, argument.value)));
        }
        for (presets) |preset| try self.pass(&written, preset.argument, preset.type, try self.presetValue(preset));
        if (written != 0) try self.add(")");
    }

    fn pass(self: *Writer, written: *usize, name: []const u8, ref: TypeRef, value: std.json.Value) !void {
        const variable = try std.fmt.allocPrint(self.arena, "v{d}", .{self.variables.count()});
        try self.variables.put(self.arena, variable, value);
        if (self.declarations.items.len != 0) try self.declarations.appendSlice(self.arena, ", ");
        try self.declarations.print(self.arena, "${s}: {f}", .{ variable, ref });
        try self.add(if (written.* == 0) "(" else ", ");
        try self.add(name);
        try self.add(": $");
        try self.add(variable);
        written.* += 1;
    }

    /// `published_name` is the field's as published, which for a root field is
    /// its name at the service; `parent` the service's name of the type it is
    /// selected from.
    fn field_(self: *Writer, selected: Field, published_name: []const u8, parent: []const u8) !void {
        for (0..selected.fragment_types.len) |index| {
            try self.add("... on ");
            try self.add(self.remote.ownName(selected.fragment_types[selected.fragment_types.len - 1 - index]));
            try self.add(" { ");
        }
        const scope = if (selected.fragment_types.len != 0) self.remote.ownName(selected.fragment_types[0]) else parent;
        const key = selected.responseKey();
        // As the service names it.
        const name = self.remote.fields.get(try std.mem.concat(self.arena, u8, &.{ scope, ".", published_name })) orelse published_name;
        if (!std.mem.eql(u8, key, name)) {
            try self.add(key);
            try self.add(": ");
        }
        try self.add(name);
        if (!std.mem.eql(u8, name, "__typename")) {
            const definition = self.remote.own.get(scope) orelse return error.InvalidRemoteSchema;
            const declared = for (definition.selectable() orelse return error.InvalidRemoteSchema) |candidate| {
                if (std.mem.eql(u8, candidate.name, name)) break candidate;
            } else return error.InvalidRemoteSchema;
            const presets: []const Preset = if (self.bound) |bound|
                bound.presets.get(try std.mem.concat(self.arena, u8, &.{ scope, ".", name })) orelse &.{}
            else
                &.{};
            try self.arguments(selected, declared.arguments, presets);
            if (selected.selection_set.len != 0) {
                var inner = declared.type;
                while (inner != .named) inner = switch (inner) {
                    .list, .non_null => |deeper| deeper.*,
                    .named => unreachable,
                };
                try self.add(" { ");
                for (selected.selection_set) |child| try self.field_(child, child.name, inner.named);
                try self.add("}");
            }
        }
        try self.add(" ");
        for (selected.fragment_types) |_| try self.add("} ");
    }
};

/// The one document for `fields`, root fields of one service in one operation,
/// or those under its `namespace`, under the response keys the caller asked for.
pub fn document(
    arena: Allocator,
    remotes: *const Remotes,
    index: usize,
    operation: graphql_parser.OperationType,
    namespace: []const u8,
    fields: []const Field,
    bound: ?Bound,
) !Call {
    const remote = &remotes.items[index];
    var writer: Writer = .{ .arena = arena, .remote = remote, .bound = bound };
    const parent = switch (operation) {
        .query => remote.own.query_type_name,
        .mutation => remote.own.mutation_type_name orelse return error.InvalidRemoteSchema,
        .subscription => return error.InvalidRemoteSchema,
    };
    for (fields) |field| {
        const key = if (namespace.len == 0) field.name else try std.mem.concat(arena, u8, &.{ namespace, ".", field.name });
        const root = remotes.find(operation, key) orelse return error.InvalidRemoteSchema;
        // A fragment on the root applies to all of it, under a name the service
        // may not have.
        var plain = field;
        plain.fragment_types = &.{};
        try writer.field_(plain, root.name, parent);
    }
    var query: std.ArrayListUnmanaged(u8) = .empty;
    try query.appendSlice(arena, @tagName(operation));
    if (writer.declarations.items.len != 0) try query.print(arena, "({s})", .{writer.declarations.items});
    try query.print(arena, " {{ {s}}}", .{writer.body.items});
    return .{ .query = query.items, .variables = .{ .object = writer.variables } };
}

/// `value` as `selection` asks for it, in its order and with nothing else the
/// service may have sent, type names replaced by the published ones.
pub fn answer(arena: Allocator, remote: *const Remote, selection: []const Field, value: std.json.Value) Allocator.Error!std.json.Value {
    if (selection.len == 0) return value;
    switch (value) {
        .array => |list| {
            var out: std.json.Array = .init(arena);
            for (list.items) |item| try out.append(try answer(arena, remote, selection, item));
            return .{ .array = out };
        },
        .object => |object| {
            var out: std.json.ObjectMap = .empty;
            for (selection, 0..) |field, index| {
                const key = field.responseKey();
                if (out.contains(key)) continue;
                const found = object.get(key) orelse continue;
                if (std.mem.eql(u8, field.name, "__typename")) {
                    try out.put(arena, key, if (found == .string) .{ .string = mapped(remote, found.string) } else found);
                    continue;
                }
                // Under different conditions one key may select different things.
                var children: std.ArrayListUnmanaged(Field) = .empty;
                for (selection[index..]) |other| {
                    if (std.mem.eql(u8, other.responseKey(), key)) try children.appendSlice(arena, other.selection_set);
                }
                try out.put(arena, key, try answer(arena, remote, children.items, found));
            }
            return .{ .object = out };
        },
        else => return value,
    }
}
