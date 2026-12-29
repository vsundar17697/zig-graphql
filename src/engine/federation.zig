//! Apollo Federation, as a subgraph. A listed table is an entity: another
//! service names a row by its primary key, and `_entities` reads it as the
//! caller's own `<table>_by_pk` would. A role has the entities whose whole key
//! it can read, so that naming a row tells it nothing it could not ask.

const std = @import("std");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");
const graphql_schema = @import("graphql_schema");
const roles_mod = @import("roles.zig");
const pages = @import("pages.zig");

const Field = graphql_parser.Field;
const Argument = graphql_parser.ast.Argument;
const Value = graphql_parser.ast.Value;
const Place = graphql_parser.Place;
const Reasons = graphql_parser.Reasons;
const TypeSystem = graphql_schema.TypeSystem;
const TypeRef = graphql_schema.TypeRef;

pub const service_field = "_service";
pub const entities_field = "_entities";
const service_type = "_Service";
const entity_type = "_Entity";
const any_scalar = "_Any";

/// Tables that are entities, by collection name.
pub const Entities = std.StringArrayHashMapUnmanaged(void);

pub fn publish(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    types: *TypeSystem,
    registry: *roles_mod.Registry,
    entries: []const []const u8,
    reasons: Reasons,
) !Entities {
    var entities: Entities = .empty;
    if (entries.len == 0) return entities;
    const top: Place = .{};
    const listed = top.field("entities");
    for (entries, 0..) |name, index| {
        const at = listed.item(index);
        const collection = model.collections.get(name) orelse return reasons.refuse(error.UnfederatableTable, &at, "'{s}' is no tracked table", .{name});
        if (collection.primary_key.len == 0) return reasons.refuse(error.UnfederatableTable, &at, "'{s}' has no primary key to be found by", .{name});
        if (!readsKey(types, name, collection)) return reasons.refuse(error.UnfederatableTable, &at, "the schema does not show the whole primary key of '{s}'", .{name});
        if ((try entities.getOrPut(arena, name)).found_existing) return reasons.refuse(error.UnfederatableTable, &at, "'{s}' is listed twice", .{name});
    }
    try add(arena, model, types, entities, &listed, reasons);
    var roles = registry.iterator();
    while (roles.next()) |role| {
        try add(arena, model, &role.value_ptr.type_system, entities, &listed, reasons);
        // Allocated by `roles.compile` for this project alone, and not yet served.
        if (role.value_ptr.backend) |backend| try add(arena, model, &@constCast(backend).type_system, entities, &listed, reasons);
    }
    return entities;
}

fn named(fields: []const graphql_schema.ObjectField, name: []const u8) bool {
    for (fields) |field| if (std.mem.eql(u8, field.name, name)) return true;
    return false;
}

/// Whether this schema can look a row up by the whole key, and show the key.
fn readsKey(types: *const TypeSystem, name: []const u8, collection: schema.Collection) bool {
    const root = types.get(types.query_type_name) orelse return false;
    const row = types.get(name) orelse return false;
    if (root != .object or row != .object) return false;
    var by_key: [256]u8 = undefined;
    const by_pk = std.fmt.bufPrint(&by_key, "{s}" ++ schema.by_pk_suffix, .{name}) catch return false;
    if (!named(root.object.fields, by_pk)) return false;
    for (collection.primary_key) |column| if (!named(row.object.fields, column)) return false;
    return true;
}

fn boxed(arena: std.mem.Allocator, ref: TypeRef) !*TypeRef {
    const out = try arena.create(TypeRef);
    out.* = ref;
    return out;
}

fn add(arena: std.mem.Allocator, model: *const schema.SchemaModel, types: *TypeSystem, entities: Entities, at: *const Place, reasons: Reasons) !void {
    for ([_][]const u8{ service_type, entity_type, any_scalar }) |name| if (types.get(name) != null)
        return reasons.refuse(error.SchemaCollision, at, "the schema has a '{s}' already", .{name});
    if (!types.types.contains("String")) try types.register(arena, "String", graphql_schema.scalarOf("String"));
    var members: std.ArrayListUnmanaged([]const u8) = .empty;
    for (entities.keys()) |name| if (readsKey(types, name, model.collections.get(name).?)) try members.append(arena, name);

    const string: TypeRef = .{ .named = "String" };
    try types.register(arena, service_type, .{ .object = .{ .name = service_type, .fields = try arena.dupe(graphql_schema.ObjectField, &.{
        .{ .name = "sdl", .type = .{ .non_null = try boxed(arena, string) } },
    }) } });
    var added: std.ArrayListUnmanaged(graphql_schema.ObjectField) = .empty;
    try added.append(arena, .{ .name = service_field, .type = .{ .non_null = try boxed(arena, .{ .named = service_type }) } });
    if (members.items.len != 0) {
        try types.register(arena, any_scalar, .{ .scalar = .any });
        try types.register(arena, entity_type, .{ .union_ = .{ .name = entity_type, .members = members.items } });
        const each: TypeRef = .{ .non_null = try boxed(arena, .{ .named = any_scalar }) };
        const rows: TypeRef = .{ .list = try boxed(arena, .{ .named = entity_type }) };
        try added.append(arena, .{
            .name = entities_field,
            .type = .{ .non_null = try boxed(arena, rows) },
            .arguments = try arena.dupe(graphql_schema.FieldArgument, &.{
                .{ .name = "representations", .type = .{ .non_null = try boxed(arena, .{ .list = try boxed(arena, each) }) } },
            }),
        });
    }
    const root = types.types.getPtr(types.query_type_name) orelse return;
    for (added.items) |field| if (named(root.object.fields, field.name))
        return reasons.refuse(error.SchemaCollision, at, "the schema has a '{s}' already", .{field.name});
    root.object.fields = try std.mem.concat(arena, graphql_schema.ObjectField, &.{ root.object.fields, added.items });
}

/// One row to read: an entity's `<table>_by_pk`.
pub const Lookup = struct {
    table: []const u8,
    /// The root field to plan, with the fields asked of this type.
    field: Field,
};

pub const Planned = union(enum) {
    lookup: Lookup,
    /// A key that is null names no row.
    absent,
    /// Why the representation cannot be read.
    refused: []const u8,
};

fn member(object: []const graphql_parser.ast.ObjectField, name: []const u8) ?Value {
    for (object) |field| if (std.mem.eql(u8, field.name, name)) return field.value;
    return null;
}

/// As v2, a number written as text names its row: a gateway may hold it so.
fn asKey(model: *const schema.SchemaModel, collection: schema.Collection, key: []const u8, value: Value) Value {
    if (value != .string) return value;
    const object = model.object_types.get(collection.object_type) orelse return value;
    const column = object.fields.get(key) orelse return value;
    if (!std.mem.eql(u8, column.scalar_type, "Int")) return value;
    return .{ .int = std.fmt.parseInt(i64, value.string, 10) catch return value };
}

/// Whether a request may still plan `rows` representations of `selection`. Each
/// is planned with a selection of its own, so the two multiply.
pub fn spend(budget: *usize, rows: usize, selection: []const Field) bool {
    const cost = rows *| (1 +| graphql_parser.weight(selection));
    if (cost > budget.*) return false;
    budget.* -= cost;
    return true;
}

/// `representation` is one item of `_entities`, and `selection` what was asked
/// of `_Entity`. `types` is the caller's schema.
pub fn lookup(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    types: *const TypeSystem,
    representation: Value,
    selection: []const Field,
) !Planned {
    if (representation != .object) return .{ .refused = "a representation is an object" };
    const given = member(representation.object, "__typename") orelse return .{ .refused = "__typename key not found" };
    if (given != .string) return .{ .refused = "__typename is a name" };
    const definition = types.get(entity_type) orelse return .{ .refused = "no type is an entity here" };
    const table = for (definition.union_.members) |name| {
        if (std.mem.eql(u8, name, given.string)) break name;
    } else return .{ .refused = try std.fmt.allocPrint(arena, "{s} is not an entity", .{given.string}) };

    const collection = model.collections.get(table) orelse return error.UnfederatableTable;
    const arguments = try arena.alloc(Argument, collection.primary_key.len);
    var absent = false;
    for (arguments, collection.primary_key) |*argument, key| {
        const value = member(representation.object, key) orelse
            return .{ .refused = try std.fmt.allocPrint(arena, "cannot find {s} in _Any type", .{key}) };
        switch (value) {
            .null_ => absent = true,
            .int, .float, .decimal, .string, .boolean => {},
            else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} is not a key value", .{key}) },
        }
        argument.* = .{ .name = key, .value = asKey(model, collection, key, value) };
    }
    if (absent) return .absent;

    var asked: std.ArrayListUnmanaged(Field) = .empty;
    for (selection) |field| {
        for (field.fragment_types) |condition| {
            if (!types.includes(condition, table)) break;
        } else {
            var plain = field;
            plain.fragment_types = &.{};
            try asked.append(arena, plain);
        }
    }
    return .{ .lookup = .{ .table = table, .field = .{
        .name = try std.fmt.allocPrint(arena, "{s}" ++ schema.by_pk_suffix, .{table}),
        .arguments = arguments,
        .selection_set = asked.items,
        .selected_children = true,
    } } };
}

/// What `_service` answers: the caller's schema without what Federation adds,
/// each entity marked with its key.
pub fn sdl(arena: std.mem.Allocator, model: *const schema.SchemaModel, types: *const TypeSystem) ![]const u8 {
    var shown: TypeSystem = types.*;
    shown.types = try types.types.clone(arena);
    for ([_][]const u8{ service_type, entity_type, any_scalar }) |name| _ = shown.types.orderedRemove(name);
    const root = shown.types.getPtr(shown.query_type_name).?;
    var kept: std.ArrayListUnmanaged(graphql_schema.ObjectField) = .empty;
    for (root.object.fields) |field| {
        if (!std.mem.eql(u8, field.name, service_field) and !std.mem.eql(u8, field.name, entities_field)) try kept.append(arena, field);
    }
    root.object.fields = kept.items;

    var keys: graphql_schema.Keys = .empty;
    if (types.get(entity_type)) |definition| for (definition.union_.members) |name| {
        const collection = model.collections.get(name) orelse continue;
        try keys.put(arena, name, try std.mem.join(arena, " ", collection.primary_key));
    };
    return graphql_schema.renderFederatedSdl(arena, &shown, keys);
}
