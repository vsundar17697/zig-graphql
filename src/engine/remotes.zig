//! Remote GraphQL services composed into the operator's schema (ADR 0019): the
//! committed schema is published, and the root fields of one service in one
//! operation go to it as one document.

const std = @import("std");
const schema = @import("schema");
const graphql_schema = @import("graphql_schema");
const graphql_parser = @import("graphql_parser");
const validation = @import("validation.zig");

const Allocator = std.mem.Allocator;
const Types = graphql_schema.TypeSystem;
const TypeDef = graphql_schema.TypeDef;
const TypeRef = graphql_schema.TypeRef;
const Field = graphql_parser.Field;
const Declaration = schema.metadata.RemoteSchema;
const Names = std.StringHashMapUnmanaged([]const u8);

pub const Error = Allocator.Error || graphql_schema.Error || error{ InvalidRemoteSchema, RemoteCollision };

/// A service is given no longer than this.
pub const max_timeout_seconds = 600;

pub const Remote = struct {
    declared: Declaration,
    /// Its schema as it declares it, for what is sent to it.
    own: Types,
    /// Its type names to the published ones, where they differ, and back.
    published: Names = .empty,
    original: Names = .empty,

    fn ownName(self: *const Remote, name: []const u8) []const u8 {
        return self.original.get(name) orelse name;
    }
};

pub const Root = struct {
    /// Index into `Remotes.items`.
    remote: usize,
    /// The field's name at the service.
    name: []const u8,
};

pub const Remotes = struct {
    items: []const Remote = &.{},
    query: std.StringHashMapUnmanaged(Root) = .empty,
    mutation: std.StringHashMapUnmanaged(Root) = .empty,

    pub fn find(self: *const Remotes, operation: graphql_parser.OperationType, name: []const u8) ?Root {
        return switch (operation) {
            .query => self.query.get(name),
            .mutation => self.mutation.get(name),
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
            if (std.mem.eql(u8, name, remote.own.query_type_name)) return error.InvalidRemoteSchema;
            if (remote.own.mutation_type_name) |root| if (std.mem.eql(u8, name, root)) return error.InvalidRemoteSchema;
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

fn publishedNames(arena: Allocator, remote: *const Remote, names: []const []const u8) Error![]const []const u8 {
    const out = try arena.dupe([]const u8, names);
    for (out) |*name| name.* = mapped(remote, name.*);
    return out;
}

fn publishedType(arena: Allocator, remote: *const Remote, name: []const u8, definition: TypeDef) Error!TypeDef {
    return switch (definition) {
        .scalar => .{ .scalar = name },
        .enum_ => |enumeration| .{ .enum_ = .{ .name = name, .values = enumeration.values } },
        .object => |object| .{ .object = .{ .name = name, .fields = try publishedFields(arena, remote, object.fields), .interfaces = try publishedNames(arena, remote, object.interfaces) } },
        .interface => |object| .{ .interface = .{ .name = name, .fields = try publishedFields(arena, remote, object.fields), .interfaces = try publishedNames(arena, remote, object.interfaces) } },
        .union_ => |union_| .{ .union_ = .{ .name = name, .members = try publishedNames(arena, remote, union_.members) } },
        .input_object => |input| input: {
            const fields = try arena.dupe(graphql_schema.InputField, input.fields);
            for (fields) |*field| field.type = try publishedRef(arena, remote, field.type);
            break :input .{ .input_object = .{ .name = name, .fields = fields } };
        },
    };
}

fn isRoot(own: *const Types, name: []const u8) bool {
    if (std.mem.eql(u8, name, own.query_type_name)) return true;
    return if (own.mutation_type_name) |root| std.mem.eql(u8, name, root) else false;
}

fn isBuiltin(name: []const u8) bool {
    for ([_][]const u8{ "Int", "Float", "String", "Boolean", "ID" }) |builtin| {
        if (std.mem.eql(u8, name, builtin)) return true;
    }
    return false;
}

fn taken(remote: *const Remote, what: []const u8, name: []const u8) Error {
    std.log.warn("remote schema {s}: the {s} {s} is already published", .{ remote.declared.name, what, name });
    return error.RemoteCollision;
}

/// Adds every remote's types and root fields to `types`. Nothing published
/// already, locally or by an earlier remote, is replaced or shared, but for
/// scalars of one name.
pub fn publish(arena: Allocator, types: *Types, declarations: []const Declaration) Error!Remotes {
    var composed: Remotes = .{};
    const items = try arena.alloc(Remote, declarations.len);
    for (declarations, items, 0..) |declared, *remote, index| {
        if (declared.name.len == 0 or declared.timeout_seconds == 0 or declared.timeout_seconds > max_timeout_seconds)
            return error.InvalidRemoteSchema;
        for (declarations[0..index]) |earlier| if (std.mem.eql(u8, earlier.name, declared.name)) return error.InvalidRemoteSchema;
        if (!validation.secureUrl(declared.url) or !validation.soundHeaders(declared.headers)) return error.InvalidRemoteSchema;
        remote.* = .{ .declared = declared, .own = graphql_schema.readSdl(arena, declared.sdl) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            std.log.warn("remote schema {s}: its SDL is not read: {t}", .{ declared.name, err });
            return error.InvalidRemoteSchema;
        } };
        const own = &remote.own;
        // Its fields may be of a built-in scalar nothing local is.
        for (own.types.keys()) |name| {
            if (isBuiltin(name) and types.get(name) == null) try types.register(arena, name, .{ .scalar = name });
        }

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

        for (own.types.keys(), own.types.values()) |name, definition| {
            if (isRoot(own, name) or isBuiltin(name)) continue;
            const other = mapped(remote, name);
            if (types.get(other)) |existing| {
                if (existing == .scalar and definition == .scalar) continue;
                return taken(remote, "type", other);
            }
            if (definition == .scalar) try types.open_scalars.put(arena, other, {});
            try types.register(arena, other, try publishedType(arena, remote, other, definition));
        }

        try publishRoots(arena, types, &composed.query, remote, index, own.query_type_name, types.query_type_name);
        if (own.mutation_type_name) |root| {
            const name = types.mutation_type_name orelse "mutation_root";
            if (types.mutation_type_name == null) {
                try types.register(arena, name, .{ .object = .{ .name = name, .fields = &.{} } });
                types.mutation_type_name = name;
            }
            try publishRoots(arena, types, &composed.mutation, remote, index, root, name);
        }
        const root_names = declared.root_fields.mapping.map.keys();
        for (root_names) |name| {
            if (!hasField(own, own.query_type_name, name) and
                !hasField(own, own.mutation_type_name orelse own.query_type_name, name)) return error.InvalidRemoteSchema;
        }
    }
    composed.items = items;
    return composed;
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
) Error!void {
    const declared = remote.own.get(own_root).?.object.fields;
    const fields = try publishedFields(arena, remote, declared);
    for (@constCast(fields), declared) |*field, before| {
        field.name = try renamed(arena, remote.declared.root_fields, before.name);
        if (hasField(types, root, field.name) or types.root_names.contains(field.name)) return taken(remote, "root field", field.name);
        try roots.put(arena, field.name, .{ .remote = index, .name = before.name });
    }
    const target = &types.types.getPtr(root).?.object;
    target.fields = try std.mem.concat(arena, graphql_schema.ObjectField, &.{ target.fields, fields });
}

/// What is sent to a service.
pub const Call = struct { query: []const u8, variables: std.json.Value };

const Writer = struct {
    arena: Allocator,
    remote: *const Remote,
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

    fn omitted(self: *const Writer, value: graphql_parser.Value) bool {
        if (value != .variable) return false;
        for (self.unset) |name| if (std.mem.eql(u8, name, value.variable)) return true;
        return false;
    }

    /// Every value goes as a variable, so nothing a caller wrote becomes part
    /// of the document.
    fn arguments(self: *Writer, field: Field, declared: []const graphql_schema.FieldArgument) !void {
        var written: usize = 0;
        for (field.arguments, 0..) |argument, index| {
            // A variable that was not given is not a null.
            if (index < field.original_arguments.len and self.omitted(field.original_arguments[index].value)) continue;
            const ref = for (declared) |candidate| {
                if (std.mem.eql(u8, candidate.name, argument.name)) break candidate.type;
            } else return error.InvalidRemoteSchema;
            const variable = try std.fmt.allocPrint(self.arena, "v{d}", .{self.variables.count()});
            try self.variables.put(self.arena, variable, try graphql_parser.toJson(self.arena, argument.value));
            if (self.declarations.items.len != 0) try self.declarations.appendSlice(self.arena, ", ");
            try self.declarations.print(self.arena, "${s}: ", .{variable});
            try self.typeText(ref);
            try self.add(if (written == 0) "(" else ", ");
            try self.add(argument.name);
            try self.add(": $");
            try self.add(variable);
            written += 1;
        }
        if (written != 0) try self.add(")");
    }

    /// `name` is the field's at the service; `parent` the service's name of the
    /// type it is selected from.
    fn field_(self: *Writer, selected: Field, name: []const u8, parent: []const u8) !void {
        for (0..selected.fragment_types.len) |index| {
            try self.add("... on ");
            try self.add(self.remote.ownName(selected.fragment_types[selected.fragment_types.len - 1 - index]));
            try self.add(" { ");
        }
        const scope = if (selected.fragment_types.len != 0) self.remote.ownName(selected.fragment_types[0]) else parent;
        const key = selected.responseKey();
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
            try self.arguments(selected, declared.arguments);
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
/// under the response keys the caller asked for. `unset` names the variables
/// the request left out.
pub fn document(
    arena: Allocator,
    remotes: *const Remotes,
    index: usize,
    operation: graphql_parser.OperationType,
    fields: []const Field,
    unset: []const []const u8,
) !Call {
    const remote = &remotes.items[index];
    var writer: Writer = .{ .arena = arena, .remote = remote, .unset = unset };
    const parent = switch (operation) {
        .query => remote.own.query_type_name,
        .mutation => remote.own.mutation_type_name orelse return error.InvalidRemoteSchema,
    };
    for (fields) |field| {
        const root = remotes.find(operation, field.name) orelse return error.InvalidRemoteSchema;
        try writer.field_(field, root.name, parent);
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
