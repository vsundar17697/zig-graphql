//! Remote joins (ADR 0020): a remote schema's field on a table. The operation
//! is rewritten before it is planned, so that each join field becomes hidden
//! key columns; the rows are read; then the service is asked once for each
//! distinct key.

const std = @import("std");
const schema = @import("schema");
const graphql_schema = @import("graphql_schema");
const graphql_parser = @import("graphql_parser");
const remotes = @import("remotes.zig");
const roles_mod = @import("roles.zig");

const Allocator = std.mem.Allocator;
const Types = graphql_schema.TypeSystem;
const TypeRef = graphql_schema.TypeRef;
const ObjectField = graphql_schema.ObjectField;
const Field = graphql_parser.Field;
const Value = graphql_parser.ast.Value;
const Argument = graphql_parser.ast.Argument;
const Declaration = schema.metadata.RemoteRelationship;
const Place = graphql_parser.Place;
const Reasons = graphql_parser.Reasons;

pub const Error = error{ InvalidRemoteRelationship, DuplicateGraphQLFieldName };

/// One field of the path to the service's value.
pub const Step = struct {
    /// The published name. The first is a root field of the service.
    name: []const u8,
    /// Bound arguments, `$column` standing for that column of the row.
    arguments: []const Argument,
};

pub const Join = struct {
    source: []const u8,
    name: []const u8,
    /// Index into `Remotes.items`.
    remote: usize,
    path: []const Step,
    /// The columns the arguments name.
    columns: []const []const u8,
    max_keys: u32,
};

/// By `Type.field`.
pub const Joins = std.StringHashMapUnmanaged(Join);

pub fn find(joins: *const Joins, type_name: []const u8, field: []const u8) ?*const Join {
    var buffer: [512]u8 = undefined;
    const key = std.fmt.bufPrint(&buffer, "{s}.{s}", .{ type_name, field }) catch return null;
    return joins.getPtr(key);
}

fn fieldNamed(types: *const Types, type_name: []const u8, name: []const u8) ?ObjectField {
    const definition = types.get(type_name) orelse return null;
    const fields = switch (definition) {
        .object, .interface => |object| object.fields,
        else => return null,
    };
    for (fields) |field| if (std.mem.eql(u8, field.name, name)) return field;
    return null;
}

fn namedType(ref: TypeRef) []const u8 {
    return switch (ref) {
        .named => |name| name,
        .list, .non_null => |inner| namedType(inner.*),
    };
}

fn boxed(arena: Allocator, ref: TypeRef) !*TypeRef {
    const out = try arena.create(TypeRef);
    out.* = ref;
    return out;
}

fn columnOf(value: Value) ?[]const u8 {
    if (value != .string or value.string.len < 2 or value.string[0] != '$') return null;
    return value.string[1..];
}

/// Every column a template names, each once.
fn referenced(arena: Allocator, value: Value, out: *std.StringArrayHashMapUnmanaged(void)) !void {
    if (columnOf(value)) |column| return out.put(arena, column, {});
    switch (value) {
        .list => |items| for (items) |item| try referenced(arena, item, out),
        .object => |fields| for (fields) |field| try referenced(arena, field.value, out),
        else => {},
    }
}

const Declared = struct { path: []const []const u8, arguments: []const []const Argument };

const max_steps = 8;

/// The path as declared at `at`, in the service's own names.
fn parsePath(arena: Allocator, given: std.json.Value, at: *const Place, reasons: Reasons) !Declared {
    const wrong = error.InvalidRemoteRelationship;
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var arguments: std.ArrayListUnmanaged([]const Argument) = .empty;
    var next: ?std.json.Value = given;
    while (next) |current| {
        if (names.items.len == max_steps) return reasons.refuse(wrong, at, "expected at most {d} fields, one in the other", .{max_steps});
        const body = if (current == .object and current.object.count() == 1) current.object.values()[0] else std.json.Value.null;
        if (body != .object) return reasons.refuse(wrong, at, "expected one field of the service in each place, with an object that holds its 'arguments' and the next 'field'", .{});
        const name = current.object.keys()[0];
        for (body.object.keys()) |key| if (!std.mem.eql(u8, key, "arguments") and !std.mem.eql(u8, key, "field"))
            return reasons.refuse(wrong, at, "'{s}' holds '{s}', which is neither 'arguments' nor 'field'", .{ name, key });
        const bound = body.object.get("arguments") orelse std.json.Value{ .object = .empty };
        if (bound != .object) return reasons.refuse(wrong, at, "expected an object as the 'arguments' of '{s}'", .{name});
        const out = try arena.alloc(Argument, bound.object.count());
        for (bound.object.keys(), bound.object.values(), out) |argument, value, *into|
            into.* = .{ .name = argument, .value = try graphql_parser.fromJson(arena, value) };
        try names.append(arena, name);
        try arguments.append(arena, out);
        next = body.object.get("field");
    }
    return .{ .path = names.items, .arguments = arguments.items };
}

/// The published names of a path.
fn published(arena: Allocator, remote: *const remotes.Remote, path: []const []const u8) ![]const []const u8 {
    const out = try arena.dupe([]const u8, path);
    const renaming = remote.declared.root_fields;
    out[0] = renaming.mapping.map.get(path[0]) orelse try std.mem.concat(arena, u8, &.{ renaming.prefix, path[0], renaming.suffix });
    // Deeper fields are renamed by the type each is of. A path the service does
    // not have is refused when it is added.
    var type_name = remote.own.query_type_name;
    for (path, 0..) |name, index| {
        if (index > 0) out[index] = try remotes.fieldName(arena, remote.declared, type_name, name);
        const definition = remote.own.get(type_name) orelse break;
        const field = for (definition.selectable() orelse break) |candidate| {
            if (std.mem.eql(u8, candidate.name, name)) break candidate;
        } else break;
        var inner = field.type;
        while (inner != .named) inner = switch (inner) {
            .list, .non_null => |deeper| deeper.*,
            .named => unreachable,
        };
        type_name = inner.named;
    }
    return out;
}

pub fn publish(
    arena: Allocator,
    model: *const schema.SchemaModel,
    composed: *const remotes.Remotes,
    types: *Types,
    registry: *roles_mod.Registry,
    declarations: []const Declaration,
    reasons: Reasons,
) !Joins {
    const top: Place = .{};
    const listed = top.field("remote_relationships");
    var joins: Joins = .empty;
    for (declarations, 0..) |declared, index| try declare(arena, model, composed, types, registry, declared, &joins, &listed.item(index), reasons);
    return joins;
}

fn declare(
    arena: Allocator,
    model: *const schema.SchemaModel,
    composed: *const remotes.Remotes,
    types: *Types,
    registry: *roles_mod.Registry,
    declared: Declaration,
    joins: *Joins,
    at: *const Place,
    reasons: Reasons,
) !void {
    const wrong = error.InvalidRemoteRelationship;
    const collection = model.collections.get(declared.source) orelse return reasons.refuse(wrong, &at.field("source"), "'{s}' is no tracked table", .{declared.source});
    const object = model.object_types.get(collection.object_type).?;
    if (!schema.isName(declared.name)) return reasons.refuse(wrong, &at.field("name"), "'{s}' is no GraphQL name", .{declared.name});
    if (declared.max_keys == 0) return reasons.refuse(wrong, &at.field("max_keys"), "expected at least 1", .{});
    const index = for (composed.items, 0..) |remote, position| {
        if (std.mem.eql(u8, remote.declared.name, declared.remote_schema)) break position;
    } else return reasons.refuse(wrong, &at.field("remote_schema"), "'{s}' is no remote schema", .{declared.remote_schema});
    const field_at = at.field("field");
    const parsed = try parsePath(arena, declared.field, &field_at, reasons);
    const names = try published(arena, &composed.items[index], parsed.path);
    const steps = try arena.alloc(Step, names.len);
    var columns: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (steps, names, parsed.arguments) |*step, name, arguments| {
        step.* = .{ .name = name, .arguments = arguments };
        for (arguments) |argument| try referenced(arena, argument.value, &columns);
    }
    for (columns.keys()) |column| if (!object.fields.contains(column))
        return reasons.refuse(wrong, &field_at, "'{s}' has no column '{s}'", .{ declared.source, column });
    // There would be nothing to read a row's answer by.
    if (columns.count() == 0) return reasons.refuse(wrong, &field_at, "expected a column of '{s}' in an argument, as in \"$id\"", .{declared.source});
    const join: Join = .{ .source = declared.source, .name = declared.name, .remote = index, .path = steps, .columns = columns.keys(), .max_keys = declared.max_keys };
    const key = try std.fmt.allocPrint(arena, "{s}.{s}", .{ declared.source, declared.name });
    const namespace = composed.items[index].declared.namespace;
    // The operator's schema must hold what is declared.
    try add(arena, types, namespace, join, at, reasons);
    try joins.put(arena, key, join);
    var roles = registry.iterator();
    while (roles.next()) |role| {
        role.value_ptr.joins_remotes = try offered(arena, &role.value_ptr.type_system, namespace, join) or role.value_ptr.joins_remotes;
        // Allocated by `roles.compile` for this project alone, and not yet served.
        if (role.value_ptr.backend) |backend|
            @constCast(backend).joins_remotes = try offered(arena, &@constCast(backend).type_system, namespace, join) or backend.joins_remotes;
    }
}

/// Whether the join is on its table's type in a role's schema now: the role may
/// lack a part of what it needs.
fn offered(arena: Allocator, types: *Types, namespace: []const u8, join: Join) !bool {
    add(arena, types, namespace, join, &.{}, .none) catch |err|
        return if (err == error.InvalidRemoteRelationship) false else err;
    return true;
}

fn argumentNamed(arguments: []const graphql_schema.FieldArgument, name: []const u8) ?graphql_schema.FieldArgument {
    for (arguments) |argument| if (std.mem.eql(u8, argument.name, name)) return argument;
    return null;
}

/// The input type `ref` without what `bound` fills, and null where nothing of it
/// is left to the caller.
fn without(arena: Allocator, types: *Types, ref: TypeRef, bound: Value, suffix: []const u8, at: *const Place, reasons: Reasons) !?TypeRef {
    if (bound != .object or columnOf(bound) != null) return null;
    const name = namedType(ref);
    const definition = types.get(name) orelse return reasons.refuse(error.InvalidRemoteRelationship, at, "the schema has no type '{s}'", .{name});
    // A value of a custom scalar, such as JSON, is bound whole.
    if (definition != .input_object) return null;
    var kept: std.ArrayListUnmanaged(graphql_schema.InputField) = .empty;
    for (bound.object) |member| {
        for (definition.input_object.fields) |field| {
            if (std.mem.eql(u8, field.name, member.name)) break;
        } else return reasons.refuse(error.InvalidRemoteRelationship, at, "'{s}' has no field '{s}'", .{ name, member.name });
    }
    for (definition.input_object.fields) |field| {
        const taken = for (bound.object) |member| {
            if (std.mem.eql(u8, member.name, field.name)) break member.value;
        } else {
            try kept.append(arena, field);
            continue;
        };
        if (try without(arena, types, field.type, taken, suffix, at, reasons)) |rest| {
            var copy = field;
            copy.type = rest;
            try kept.append(arena, copy);
        }
    }
    if (kept.items.len == 0) return null;
    const derived = try std.mem.concat(arena, u8, &.{ name, suffix });
    if (!types.types.contains(derived))
        try types.register(arena, derived, .{ .input_object = .{ .name = derived, .fields = kept.items } });
    return switch (ref) {
        .non_null => .{ .non_null = try boxed(arena, .{ .named = derived }) },
        else => .{ .named = derived },
    };
}

/// Puts the join on its table's type, where this schema has the whole path and
/// every bound argument. An argument preset for a role is not in its schema, so
/// the role has no join that would override it.
fn add(arena: Allocator, types: *Types, namespace: []const u8, join: Join, at: *const Place, reasons: Reasons) !void {
    const wrong = error.InvalidRemoteRelationship;
    const row = types.get(join.source);
    if (row == null or row.? != .object) return reasons.refuse(wrong, &at.field("source"), "the schema has no type '{s}'", .{join.source});
    if (fieldNamed(types, join.source, join.name) != null)
        return reasons.refuse(error.DuplicateGraphQLFieldName, &at.field("name"), "'{s}' has a field '{s}' already", .{ join.source, join.name });

    const path_at = at.field("field");
    var parent: []const u8 = types.query_type_name;
    if (namespace.len != 0) parent = namedType((fieldNamed(types, parent, namespace) orelse
        return reasons.refuse(wrong, &path_at, "'{s}' has no field '{s}'", .{ parent, namespace })).type);
    var leaf: ObjectField = undefined;
    for (join.path, 0..) |step, index| {
        leaf = fieldNamed(types, parent, step.name) orelse return reasons.refuse(wrong, &path_at, "'{s}' has no field '{s}'", .{ parent, step.name });
        for (step.arguments) |argument| if (argumentNamed(leaf.arguments, argument.name) == null)
            return reasons.refuse(wrong, &path_at, "'{s}' takes no argument '{s}'", .{ step.name, argument.name });
        if (index + 1 == join.path.len) break;
        // Only the last field takes arguments from a caller, and only an object
        // leads on to another.
        for (leaf.arguments) |argument| if (argument.type == .non_null and argument.default_value == null) {
            for (step.arguments) |given| {
                if (std.mem.eql(u8, given.name, argument.name)) break;
            } else return reasons.refuse(wrong, &path_at, "'{s}' needs the argument '{s}', and only the last field takes one from a caller", .{ step.name, argument.name });
        };
        const inside = if (leaf.type == .non_null) leaf.type.non_null.* else leaf.type;
        if (inside != .named) return reasons.refuse(wrong, &path_at, "'{s}' is a list, and leads to no further field", .{step.name});
        parent = inside.named;
    }

    const step = join.path[join.path.len - 1];
    const suffix = try std.fmt.allocPrint(arena, "_remote_rel_{s}{s}", .{ join.source, join.name });
    var exposed: std.ArrayListUnmanaged(graphql_schema.FieldArgument) = .empty;
    for (leaf.arguments) |argument| {
        const bound = for (step.arguments) |given| {
            if (std.mem.eql(u8, given.name, argument.name)) break given.value;
        } else {
            try exposed.append(arena, argument);
            continue;
        };
        if (try without(arena, types, argument.type, bound, suffix, &path_at, reasons)) |rest| {
            var copy = argument;
            copy.type = rest;
            try exposed.append(arena, copy);
        }
    }

    // Nullable: a failing service takes this field and nothing else.
    const value: TypeRef = if (leaf.type == .non_null) leaf.type.non_null.* else leaf.type;
    const definition = types.types.getPtr(join.source).?;
    definition.object.fields = try std.mem.concat(arena, ObjectField, &.{ definition.object.fields, &.{
        .{ .name = join.name, .type = value, .arguments = exposed.items },
    } });
}

/// One join field of one operation.
pub const Use = struct {
    join: *const Join,
    /// The field as asked: its arguments and selection.
    field: Field,
    /// The hidden keys its rows are answered under, one for each column.
    aliases: []const []const u8,
    /// The response keys leading from `data` to the rows.
    path: []const []const u8,
};

pub const Rewritten = struct { fields: []const Field, uses: []const Use };

const Rewriter = struct {
    arena: Allocator,
    types: *const Types,
    joins: *const Joins,
    uses: std.ArrayListUnmanaged(Use) = .empty,
    path: std.ArrayListUnmanaged([]const u8) = .empty,

    fn selection(self: *Rewriter, parent: []const u8, fields: []const Field) error{ OutOfMemory, InvalidRemoteRelationship }![]const Field {
        var out: std.ArrayListUnmanaged(Field) = .empty;
        for (fields) |field| {
            const inside = self.concrete(parent, field);
            if (find(self.joins, inside, field.name)) |join| {
                const aliases = try self.arena.alloc([]const u8, join.columns.len);
                for (join.columns, aliases, 0..) |column, *alias, at| {
                    // No caller can write it, and it is short of PostgreSQL's
                    // identifier length however long the column's name.
                    alias.* = try std.fmt.allocPrint(self.arena, "join:{d}.{d}", .{ self.uses.items.len, at });
                    try out.append(self.arena, .{ .name = column, .alias = alias.*, .fragment_types = field.fragment_types, .join_key = true });
                }
                try self.uses.append(self.arena, .{ .join = join, .field = field, .aliases = aliases, .path = try self.arena.dupe([]const u8, self.path.items) });
                continue;
            }
            var copy = field;
            if (field.selection_set.len != 0) if (fieldNamed(self.types, inside, field.name)) |declared| {
                try self.path.append(self.arena, field.responseKey());
                defer _ = self.path.pop();
                copy.selection_set = try self.selection(namedType(declared.type), field.selection_set);
            };
            try out.append(self.arena, copy);
        }
        return out.items;
    }

    /// The type a field is selected on: under a union or interface, the fragment's.
    fn concrete(self: *Rewriter, parent: []const u8, field: Field) []const u8 {
        const definition = self.types.get(parent) orelse return parent;
        if (definition != .union_ and definition != .interface) return parent;
        for (field.fragment_types) |condition| {
            if (self.types.get(condition)) |named| if (named == .object) return condition;
        }
        return parent;
    }
};

/// `fields` are the validated roots of an operation on `root`.
pub fn rewrite(arena: Allocator, types: *const Types, joins: *const Joins, root: []const u8, fields: []const Field) !Rewritten {
    var rewriter: Rewriter = .{ .arena = arena, .types = types, .joins = joins };
    const out = try rewriter.selection(root, fields);
    return .{ .fields = out, .uses = rewriter.uses.items };
}

/// A template with the row's values in place of its columns.
fn filled(arena: Allocator, template: Value, columns: []const []const u8, values: []const Value) Allocator.Error!Value {
    if (columnOf(template)) |column| {
        for (columns, values) |name, value| if (std.mem.eql(u8, name, column)) return value;
        unreachable; // Checked when the join was published.
    }
    switch (template) {
        .list => |items| {
            const out = try arena.alloc(Value, items.len);
            for (items, out) |item, *into| into.* = try filled(arena, item, columns, values);
            return .{ .list = out };
        },
        .object => |fields| {
            const out = try arena.alloc(graphql_parser.ast.ObjectField, fields.len);
            for (fields, out) |field, *into| into.* = .{ .name = field.name, .value = try filled(arena, field.value, columns, values) };
            return .{ .object = out };
        },
        else => return template,
    }
}

/// The caller's value and the bound one in one: they share no leaf.
fn merged(arena: Allocator, bound: Value, given: Value) Allocator.Error!Value {
    if (bound != .object or given != .object) return bound;
    var out: std.ArrayListUnmanaged(graphql_parser.ast.ObjectField) = .empty;
    try out.appendSlice(arena, bound.object);
    for (given.object) |member| {
        for (out.items) |*already| {
            if (std.mem.eql(u8, already.name, member.name)) {
                already.value = try merged(arena, already.value, member.value);
                break;
            }
        } else try out.append(arena, member);
    }
    return .{ .object = out.items };
}

/// The root field asking for one key's value, answered under `alias`.
pub fn request(arena: Allocator, use: Use, key: []const std.json.Value, alias: []const u8) !Field {
    const values = try arena.alloc(Value, key.len);
    for (key, values) |given, *into| into.* = try graphql_parser.fromJson(arena, given);
    const path = use.join.path;
    var inner: Field = undefined;
    var at = path.len;
    while (at > 0) {
        at -= 1;
        const step = path[at];
        const last = at + 1 == path.len;
        var arguments: std.ArrayListUnmanaged(Argument) = .empty;
        for (step.arguments) |argument|
            try arguments.append(arena, .{ .name = argument.name, .value = try filled(arena, argument.value, use.join.columns, values) });
        if (last) for (use.field.arguments) |given| {
            for (arguments.items) |*already| {
                if (std.mem.eql(u8, already.name, given.name)) {
                    already.value = try merged(arena, already.value, given.value);
                    break;
                }
            } else try arguments.append(arena, given);
        };
        const children: []const Field = if (last) use.field.selection_set else try arena.dupe(Field, &.{inner});
        inner = .{
            .name = step.name,
            .alias = if (at == 0) alias else null,
            .arguments = arguments.items,
            .selection_set = children,
            .selected_children = last and use.field.selected_children or !last,
        };
    }
    return inner;
}
