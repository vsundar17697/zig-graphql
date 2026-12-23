//! Remote GraphQL services composed into the operator's schema (ADR 0019): the
//! committed schema is published, and the root fields of one service in one
//! operation go to it as one document.

const std = @import("std");
const log = std.log.scoped(.engine);
const schema = @import("schema");
const graphql_schema = @import("graphql_schema");
const graphql_parser = @import("graphql_parser");
const validation = @import("validation.zig");
const roles_mod = @import("roles.zig");

const Allocator = std.mem.Allocator;
const Types = graphql_schema.TypeSystem;
const TypeDef = graphql_schema.TypeDef;
const TypeRef = graphql_schema.TypeRef;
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

fn isName(name: []const u8) bool {
    if (name.len == 0 or std.mem.startsWith(u8, name, "__")) return false;
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

fn renamed(arena: Allocator, renaming: Declaration.Renaming, name: []const u8) Error![]const u8 {
    const out = renaming.mapping.map.get(name) orelse
        try std.mem.concat(arena, u8, &.{ renaming.prefix, name, renaming.suffix });
    if (!isName(out)) return error.InvalidRemoteSchema;
    return out;
}

fn mapped(remote: *const Remote, name: []const u8) []const u8 {
    return remote.published.get(name) orelse name;
}

fn publishedRef(arena: Allocator, remote: *const Remote, ref: TypeRef) Error!TypeRef {
    switch (ref) {
        .named => |name| {
            // Its root types are not published, so nothing may lead to one.
            if (isRoot(&remote.own, name)) return error.InvalidRemoteSchema;
            return .{ .named = mapped(remote, name) };
        },
        inline .list, .non_null => |inner, tag| {
            const boxed = try arena.create(TypeRef);
            boxed.* = try publishedRef(arena, remote, inner.*);
            return @unionInit(TypeRef, @tagName(tag), boxed);
        },
    }
}

fn publishedFields(arena: Allocator, remote: *const Remote, fields: []const graphql_schema.ObjectField) Error![]const graphql_schema.ObjectField {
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
pub fn fieldName(arena: Allocator, declared: Declaration, type_name: []const u8, name: []const u8) Error![]const u8 {
    const renaming = declared.field_names.map.get(type_name) orelse return name;
    return renamed(arena, renaming, name);
}

fn renamedFields(arena: Allocator, remote: *const Remote, own_type: []const u8, fields: []const graphql_schema.ObjectField) Error![]const graphql_schema.ObjectField {
    const out = @constCast(try publishedFields(arena, remote, fields));
    for (out) |*field| field.name = try fieldName(arena, remote.declared, own_type, field.name);
    return out;
}

/// Every name given must be of a field there is, no two fields of a type may be
/// published alike, and a type must name an interface's fields as it does.
fn renameFields(arena: Allocator, remote: *Remote) Error!void {
    const own = &remote.own;
    for (remote.declared.field_names.map.keys(), remote.declared.field_names.map.values()) |type_name, renaming| {
        const definition = own.get(type_name) orelse return error.InvalidRemoteSchema;
        if (isRoot(own, type_name) or definition.selectable() == null) return error.InvalidRemoteSchema;
        for (renaming.mapping.map.keys()) |name| if (!hasField(own, type_name, name)) return error.InvalidRemoteSchema;
    }
    for (own.types.keys(), own.types.values()) |type_name, definition| {
        if (isRoot(own, type_name)) continue;
        const object = switch (definition) {
            .object, .interface => |object| object,
            else => continue,
        };
        var taken_names: std.StringHashMapUnmanaged(void) = .empty;
        for (object.fields) |field| {
            const name = try fieldName(arena, remote.declared, type_name, field.name);
            if ((try taken_names.getOrPut(arena, name)).found_existing) return error.InvalidRemoteSchema;
            if (std.mem.eql(u8, name, field.name)) continue;
            try remote.fields.put(arena, try std.mem.concat(arena, u8, &.{ type_name, ".", name }), field.name);
        }
        for (object.interfaces) |interface| {
            const promised = own.get(interface) orelse continue;
            for (promised.selectable() orelse continue) |field| {
                const one = try fieldName(arena, remote.declared, type_name, field.name);
                const other = try fieldName(arena, remote.declared, interface, field.name);
                if (!std.mem.eql(u8, one, other)) return error.InvalidRemoteSchema;
            }
        }
    }
}

fn publishedNames(arena: Allocator, remote: *const Remote, names: []const []const u8) Error![]const []const u8 {
    const out = try arena.dupe([]const u8, names);
    for (out) |*name| name.* = mapped(remote, name.*);
    return out;
}

fn publishedType(arena: Allocator, remote: *const Remote, name: []const u8, definition: TypeDef) Error!TypeDef {
    return switch (definition) {
        .scalar => .{ .scalar = name },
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

fn taken(remote: *const Remote, what: []const u8, name: []const u8) Error {
    log.warn("remote schema {s}: the {s} {s} is already published", .{ remote.declared.name, what, name });
    return error.RemoteCollision;
}

/// Adds every remote's types and root fields to `types`. Nothing published
/// already, locally or by an earlier remote, is replaced or shared, but for
/// scalars of one name.
pub fn publish(arena: Allocator, types: *Types, declarations: []const Declaration) Error!Remotes {
    var composed: Remotes = .{};
    const items = try arena.alloc(Remote, declarations.len);
    for (declarations, items, 0..) |declared, *remote, index| {
        if (declared.namespace.len != 0 and !isName(declared.namespace)) return error.InvalidRemoteSchema;
        if (declared.name.len == 0 or declared.timeout_seconds == 0 or declared.timeout_seconds > max_timeout_seconds)
            return error.InvalidRemoteSchema;
        for (declarations[0..index]) |earlier| if (std.mem.eql(u8, earlier.name, declared.name)) return error.InvalidRemoteSchema;
        if (!validation.secureUrl(declared.url) or !validation.soundHeaders(declared.headers)) return error.InvalidRemoteSchema;
        remote.* = .{ .declared = declared, .own = graphql_schema.readSdl(arena, declared.sdl) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.warn("remote schema {s}: its SDL is not read: {t}", .{ declared.name, err });
            return error.InvalidRemoteSchema;
        } };
        const own = &remote.own;

        for (declared.type_names.mapping.map.keys()) |name| {
            if (own.get(name) == null or isRoot(own, name) or isBuiltin(name)) return error.InvalidRemoteSchema;
        }
        for (own.types.keys(), own.types.values()) |name, definition| {
            if (isRoot(own, name) or isBuiltin(name)) continue;
            // A scalar keeps its name unless one is given: it is one type.
            const other = if (definition == .scalar)
                declared.type_names.mapping.map.get(name) orelse name
            else
                try renamed(arena, declared.type_names, name);
            if (!isName(other)) return error.InvalidRemoteSchema;
            if (std.mem.eql(u8, other, name)) continue;
            try remote.published.put(arena, name, other);
            const back = try remote.original.getOrPut(arena, other);
            if (back.found_existing) return taken(remote, "type", other);
            back.value_ptr.* = name;
        }

        try renameFields(arena, remote);
        try compose(arena, types, &composed.types, remote, index, &composed.query, &composed.mutation);
        // A name to be changed must be one there is.
        const mutations = own.mutation_type_name orelse own.query_type_name;
        for (declared.root_fields.mapping.map.keys()) |name| {
            if (!hasField(own, own.query_type_name, name) and
                (declared.mutation_fields != null or !hasField(own, mutations, name))) return error.InvalidRemoteSchema;
        }
        if (declared.mutation_fields) |renaming| for (renaming.mapping.map.keys()) |name| {
            if (own.mutation_type_name == null or !hasField(own, mutations, name)) return error.InvalidRemoteSchema;
        };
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
) Error!void {
    const own = &remote.own;
    // Its fields may be of a built-in scalar nothing local is.
    for (own.types.keys()) |name| {
        if (isBuiltin(name) and types.get(name) == null) try types.register(arena, name, .{ .scalar = name });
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
            return taken(remote, "type", other);
        }
        if (definition == .scalar) try types.open_scalars.put(arena, other, {});
        try types.register(arena, other, made);
        try remote_types.put(arena, other, {});
    }

    const declared = &remote.declared;
    try publishRoots(arena, types, query_roots, remote, index, own.query_type_name, types.query_type_name, declared.root_fields);
    if (own.mutation_type_name) |root| {
        const name = types.mutation_type_name orelse "mutation_root";
        if (types.mutation_type_name == null) {
            try types.register(arena, name, .{ .object = .{ .name = name, .fields = &.{} } });
            types.mutation_type_name = name;
        }
        try publishRoots(arena, types, mutation_roots, remote, index, root, name, declared.mutation_fields orelse declared.root_fields);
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

/// A permission may leave things out and preset arguments. It may not add to
/// the service's schema, change it, or leave out what a call cannot do without.
fn permits(own: *const Types, permitted: *const Types) bool {
    if (!std.mem.eql(u8, own.query_type_name, permitted.query_type_name)) return false;
    if (permitted.mutation_type_name) |name| {
        if (own.mutation_type_name == null or !std.mem.eql(u8, own.mutation_type_name.?, name)) return false;
    }
    for (permitted.types.keys(), permitted.types.values()) |name, definition| {
        if (isBuiltin(name)) continue;
        const real = own.get(name) orelse return false;
        if (std.meta.activeTag(real) != std.meta.activeTag(definition)) return false;
        switch (definition) {
            .scalar => {},
            .enum_ => |enumeration| if (!within(enumeration.values, real.enum_.values)) return false,
            .union_ => |union_| if (!within(union_.members, real.union_.members)) return false,
            .input_object => |input| {
                for (input.fields) |field| {
                    const declared = for (real.input_object.fields) |candidate| {
                        if (std.mem.eql(u8, candidate.name, field.name)) break candidate;
                    } else return false;
                    if (!sameRef(field.type, declared.type)) return false;
                    if (field.default_value) |value| if (declared.default_value == null or !sameText(value, declared.default_value.?)) return false;
                }
                for (real.input_object.fields) |declared| {
                    if (declared.type != .non_null or declared.default_value != null) continue;
                    for (input.fields) |field| {
                        if (std.mem.eql(u8, field.name, declared.name)) break;
                    } else return false;
                }
            },
            .object, .interface => |object| {
                const whole = if (real == .object) real.object else real.interface;
                if (!within(object.interfaces, whole.interfaces)) return false;
                for (object.fields) |field| {
                    const declared = fieldNamed(whole.fields, field.name) orelse return false;
                    if (!sameRef(field.type, declared.type)) return false;
                    for (field.arguments) |argument| {
                        const full = argumentNamed(declared.arguments, argument.name) orelse return false;
                        if (!sameRef(argument.type, full.type)) return false;
                        if (argument.default_value) |value| if (full.default_value == null or !sameText(value, full.default_value.?)) return false;
                    }
                    for (declared.arguments) |full| {
                        if (full.type == .non_null and full.default_value == null and argumentNamed(field.arguments, full.name) == null) return false;
                    }
                }
            },
        }
    }
    return true;
}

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

/// A field selected through an interface is preset as the interface says, so it
/// must say what every type implementing it says, or a preset is passed by.
fn consistent(own: *const Types, permitted: *const Types) bool {
    for (permitted.types.keys(), permitted.types.values()) |name, definition| {
        if (definition != .interface) continue;
        for (permitted.types.keys(), permitted.types.values()) |other, implementer| {
            const real = own.get(other) orelse continue;
            const interfaces = switch (real) {
                .object, .interface => |object| object.interfaces,
                else => continue,
            };
            if (!listed(interfaces, name)) continue;
            for (definition.interface.fields) |promised| {
                const given = fieldNamed(implementer.selectable().?, promised.name) orelse continue;
                if (!presetsAgree(promised, given)) return false;
            }
        }
    }
    return true;
}

/// The preset as the service is sent it, or where to read it from.
fn makePreset(arena: Allocator, own: *const Types, argument: graphql_schema.FieldArgument) Error!Preset {
    const declared = argument.preset.?;
    const parsed = graphql_parser.parse(arena, try std.mem.concat(arena, u8, &.{ "{ f(a: ", declared.value, ") }" })) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRemoteSchema;
    const value = parsed.operations[0].selection_set[0].field.arguments[0].value;
    if (value == .variable) return error.InvalidRemoteSchema;
    if (!declared.static and value == .string and std.ascii.startsWithIgnoreCase(value.string, "x-hasura-")) {
        // One session variable is one value.
        const inner = if (argument.type == .non_null) argument.type.non_null.* else argument.type;
        if (inner != .named) return error.InvalidRemoteSchema;
        const kind = own.get(inner.named) orelse return error.InvalidRemoteSchema;
        if (kind != .scalar and kind != .enum_) return error.InvalidRemoteSchema;
        return .{ .argument = argument.name, .type = argument.type, .value = .{ .session = try std.ascii.allocLowerString(arena, value.string) } };
    }
    const coerced = graphql_schema.coerceValue(arena, own, argument.type, value) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRemoteSchema;
    const literal = graphql_parser.toJson(arena, coerced) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRemoteSchema;
    return .{ .argument = argument.name, .type = argument.type, .value = .{ .literal = literal } };
}

/// Gives each role its permitted part of each service: the fields in its
/// schema, the values filled in for it, and the session variables those read.
pub fn permit(arena: Allocator, composed: *Remotes, registry: *roles_mod.Registry) Error!void {
    for (composed.items, 0..) |*remote, index| {
        for (remote.declared.roles, 0..) |permission, position| {
            for (remote.declared.roles[0..position]) |earlier|
                if (std.mem.eql(u8, earlier.role, permission.role)) return error.InvalidRemoteSchema;
            const role = registry.getPtr(permission.role) orelse return error.UnknownRole;
            var permitted = graphql_schema.readPermissionSdl(arena, permission.sdl) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                log.warn("remote schema {s}: the SDL of role {s} is not read: {t}", .{ remote.declared.name, permission.role, err });
                return error.InvalidRemoteSchema;
            };
            if (!permits(&remote.own, &permitted) or !consistent(&remote.own, &permitted)) {
                log.warn("remote schema {s}: role {s} is permitted what the schema does not hold, or presets that pass each other by", .{ remote.declared.name, permission.role });
                return error.InvalidRemoteSchema;
            }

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
                            try filled.append(arena, try makePreset(arena, &remote.own, .{ .name = field.name, .type = full.type, .preset = preset }));
                        } else if (try isWhole(&whole, full.type)) {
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
                            if (try isWhole(&whole, argument.type)) {
                                try filled.append(arena, .{ .argument = argument.name, .type = argument.type, .value = .object });
                            } else try kept.append(arena, argument);
                            continue;
                        }
                        const made = try makePreset(arena, &remote.own, argumentNamed(fieldNamed(remote.own.get(name).?.selectable().?, field.name).?.arguments, argument.name).?.withPreset(argument.preset.?));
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
                try compose(arena, &scoped.type_system, &composed.types, &view, index, &query_roots, &mutation_roots);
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

/// Whether `ref` is of a wholly preset type. v2 was not measured on a list of
/// one, so it is refused.
fn isWhole(whole: *const std.StringHashMapUnmanaged(void), ref: TypeRef) Error!bool {
    return switch (ref) {
        .named => |name| whole.contains(name),
        .non_null => |inner| isWhole(whole, inner.*),
        .list => |inner| if (try isWhole(whole, inner.*)) error.InvalidRemoteSchema else false,
    };
}

fn hasField(types: *const Types, type_name: []const u8, field: []const u8) bool {
    const definition = types.get(type_name) orelse return false;
    for (definition.selectable() orelse return false) |candidate| {
        if (std.mem.eql(u8, candidate.name, field)) return true;
    }
    return false;
}

fn publishRoots(
    arena: Allocator,
    types: *Types,
    roots: *std.StringHashMapUnmanaged(Root),
    remote: *const Remote,
    index: usize,
    own_root: []const u8,
    root: []const u8,
    renaming: Declaration.Renaming,
) Error!void {
    const namespace = remote.declared.namespace;
    const declared = remote.own.get(own_root).?.object.fields;
    const fields = try publishedFields(arena, remote, declared);
    for (@constCast(fields), declared) |*field, before| {
        field.name = try renamed(arena, renaming, before.name);
        const key = if (namespace.len == 0) field.name else try std.mem.concat(arena, u8, &.{ namespace, ".", field.name });
        if (namespace.len == 0 and (hasField(types, root, field.name) or types.root_names.contains(field.name)))
            return taken(remote, "root field", field.name);
        const entry = try roots.getOrPut(arena, key);
        if (entry.found_existing) return taken(remote, "root field", key);
        entry.value_ptr.* = .{ .remote = index, .name = before.name };
    }
    var added = fields;
    if (namespace.len != 0) {
        // As v2 names it: the namespace, then the service's name of its root.
        const name = try std.mem.concat(arena, u8, &.{ namespace, own_root });
        if (types.get(name) != null) return taken(remote, "type", name);
        try types.register(arena, name, .{ .object = .{ .name = name, .fields = fields } });
        if (hasField(types, root, namespace) or types.root_names.contains(namespace)) return taken(remote, "root field", namespace);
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
pub fn rootNames(arena: Allocator, sdl: []const u8) error{ OutOfMemory, InvalidRemoteSchema }!struct { query: []const u8, mutation: ?[]const u8, subscription: ?[]const u8 } {
    const own = graphql_schema.readSdl(arena, sdl) catch |err|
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

/// The session variable as the argument's type takes it. A header is text.
fn sessionValue(own: *const Types, ref: TypeRef, given: std.json.Value) SessionError!std.json.Value {
    const name = switch (ref) {
        .named => |name| name,
        .non_null => |inner| return sessionValue(own, inner.*, given),
        .list => return error.InvalidSessionClaim,
    };
    const eql = std.mem.eql;
    if (eql(u8, name, "Int")) return switch (given) {
        .integer => |number| if (std.math.cast(i32, number) != null) given else error.InvalidSessionClaim,
        .string => |text| .{ .integer = std.fmt.parseInt(i32, text, 10) catch return error.InvalidSessionClaim },
        else => error.InvalidSessionClaim,
    };
    if (eql(u8, name, "Float")) return switch (given) {
        .integer, .float => given,
        .string => |text| number: {
            const value = std.fmt.parseFloat(f64, text) catch return error.InvalidSessionClaim;
            if (!std.math.isFinite(value)) return error.InvalidSessionClaim;
            break :number .{ .float = value };
        },
        else => error.InvalidSessionClaim,
    };
    if (eql(u8, name, "Boolean")) {
        if (given == .bool) return given;
        if (given != .string or (!eql(u8, given.string, "true") and !eql(u8, given.string, "false"))) return error.InvalidSessionClaim;
        return .{ .bool = given.string[0] == 't' };
    }
    const definition = own.get(name) orelse return error.InvalidSessionClaim;
    if (definition == .enum_) {
        if (given != .string or !listed(definition.enum_.values, given.string)) return error.InvalidSessionClaim;
        return given;
    }
    if (eql(u8, name, "String") and given != .string) return error.InvalidSessionClaim;
    if (eql(u8, name, "ID") and given != .string and given != .integer) return error.InvalidSessionClaim;
    return given;
}

const Writer = struct {
    arena: Allocator,
    remote: *const Remote,
    bound: ?Bound,
    unset: []const []const u8,
    body: std.ArrayListUnmanaged(u8) = .empty,
    declarations: std.ArrayListUnmanaged(u8) = .empty,
    variables: std.json.ObjectMap = .empty,

    fn add(self: *Writer, text: []const u8) Allocator.Error!void {
        try self.body.appendSlice(self.arena, text);
    }

    fn typeText(self: *Writer, ref: TypeRef) Allocator.Error!void {
        switch (ref) {
            .named => |name| try self.declarations.appendSlice(self.arena, name),
            .list => |inner| {
                try self.declarations.append(self.arena, '[');
                try self.typeText(inner.*);
                try self.declarations.append(self.arena, ']');
            },
            .non_null => |inner| {
                try self.typeText(inner.*);
                try self.declarations.append(self.arena, '!');
            },
        }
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
            .session => |name| try sessionValue(&self.remote.own, preset.type, self.bound.?.session.object.get(name) orelse return error.MissingSessionClaim),
            .object => try self.fill(preset.type, .{ .object = .empty }),
        };
    }

    fn omitted(self: *const Writer, value: graphql_parser.Value) bool {
        if (value != .variable) return false;
        for (self.unset) |name| if (std.mem.eql(u8, name, value.variable)) return true;
        return false;
    }

    /// Every value goes as a variable, so nothing a caller wrote becomes part
    /// of the document.
    fn arguments(self: *Writer, field: Field, declared: []const graphql_schema.FieldArgument, presets: []const Preset) !void {
        var written: usize = 0;
        for (field.arguments, 0..) |argument, index| {
            // A variable that was not given is not a null.
            if (index < field.original_arguments.len and self.omitted(field.original_arguments[index].value)) continue;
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
        try self.declarations.print(self.arena, "${s}: ", .{variable});
        try self.typeText(ref);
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
/// or those under its `namespace`, under the response keys the caller asked for. `unset` names the variables
/// the request left out.
pub fn document(
    arena: Allocator,
    remotes: *const Remotes,
    index: usize,
    operation: graphql_parser.OperationType,
    namespace: []const u8,
    fields: []const Field,
    unset: []const []const u8,
    bound: ?Bound,
) !Call {
    const remote = &remotes.items[index];
    var writer: Writer = .{ .arena = arena, .remote = remote, .unset = unset, .bound = bound };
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
