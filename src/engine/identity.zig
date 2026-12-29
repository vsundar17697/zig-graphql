//! Global IDs. A listed table gets a `globalId` column, computed in SQL from a
//! declared type name, the served tenant and the primary key, and a
//! `<table>_by_global_id` root that reads the row back. An ID is a name, not a
//! grant: every lookup is planned as `<table>_by_pk` for whoever asks.

const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");
const graphql_schema = @import("graphql_schema");
const commands = @import("commands.zig");
const roles_mod = @import("roles.zig");
const pages = @import("pages.zig");

const Field = graphql_parser.Field;
const Argument = graphql_parser.ast.Argument;
const base64 = std.base64.url_safe_no_pad;

pub const column = "globalId";
pub const suffix = "_by_global_id";
/// The codec. Another encoding gets another prefix.
const version = "g1.";

pub const Error = error{InvalidGlobalId};

fn validType(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') return false;
    return true;
}

/// Adds `globalId` to each listed table of the model.
pub fn apply(arena: std.mem.Allocator, model: *schema.SchemaModel, entries: []const schema.metadata.GlobalId, reasons: graphql_parser.Reasons) !void {
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    const top: graphql_parser.Place = .{};
    const listed = top.field("global_ids");
    for (entries, 0..) |entry, index| identify(arena, model, entry, &taken) catch |err|
        return reasons.refuse(err, &listed.item(index), "'{s}': {s}", .{ entry.table, schema.because(err) });
}

fn identify(arena: std.mem.Allocator, model: *schema.SchemaModel, entry: schema.metadata.GlobalId, taken: *std.StringHashMapUnmanaged(void)) !void {
    const collection = model.collections.getPtr(entry.table) orelse return error.UnidentifiableTable;
    if (collection.primary_key.len == 0) return error.UnidentifiableTable;
    const object = model.object_types.getPtr(collection.object_type) orelse return error.UnidentifiableTable;
    if (object.fields.contains(column) or collection.computedField(column) != null) return error.DuplicateColumnName;
    for (entry.aliases) |name| if (!validType(name) or (try taken.getOrPut(arena, name)).found_existing) return error.InvalidIdentity;
    if (!validType(entry.type) or (try taken.getOrPut(arena, entry.type)).found_existing) return error.InvalidIdentity;

    const key = try arena.alloc([]const u8, collection.primary_key.len);
    for (collection.primary_key, key) |name, *database| database.* = collection.dbColumn(name);
    const identity = try arena.create(schema.Identity);
    identity.* = .{ .type = entry.type, .aliases = entry.aliases, .key = key };
    const computed = try arena.alloc(schema.ComputedField, collection.computed.len + 1);
    @memcpy(computed[0..collection.computed.len], collection.computed);
    computed[collection.computed.len] = .{ .name = column, .db_schema = "", .db_name = "", .scalar_type = "String", .identity = identity };
    collection.computed = computed;
    try object.fields.put(arena, column, .{ .scalar_type = "String", .nullable = true, .is_generated = true, .computed = true });
}

fn holds(names: []const []const u8, wanted: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, wanted)) return true;
    return false;
}

/// A role that reads a whole key reads the ID made of it. Added to the
/// declarations, so composed roles mask it as they do any other column.
pub fn grant(arena: std.mem.Allocator, model: *const schema.SchemaModel, declared: anytype) ![]const std.meta.Elem(@TypeOf(declared)) {
    const Role = std.meta.Elem(@TypeOf(declared));
    const out = try arena.dupe(Role, declared);
    for (out) |*role| {
        const select = try arena.dupe(std.meta.Elem(@TypeOf(role.select)), role.select);
        for (select) |*entry| {
            const collection = model.collections.get(entry.collection) orelse continue;
            if (identityOf(collection) == null) continue;
            const whole = for (collection.primary_key) |name| {
                if (!holds(entry.columns, name)) break false;
            } else true;
            if (holds(entry.columns, column)) {
                if (!whole) return error.InvalidGrant;
            } else if (whole) {
                entry.columns = try std.mem.concat(arena, []const u8, &.{ entry.columns, &.{column} });
            }
        }
        role.select = select;
    }
    return out;
}

fn identityOf(collection: schema.Collection) ?*schema.Identity {
    const field = collection.computedField(column) orelse return null;
    return field.identity;
}

/// The namespace of every ID this deployment gives out and accepts.
pub fn nameTenant(model: *schema.SchemaModel, tenant: []const u8) void {
    var collections = model.collections.valueIterator();
    while (collections.next()) |collection| if (identityOf(collection.*)) |identity| {
        identity.tenant = tenant;
    };
}

/// The table `name` looks an object of up, if it is such a root.
pub fn table(model: *const schema.SchemaModel, name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, suffix) or model.collections.contains(name)) return null;
    const entry = model.collections.getEntry(name[0 .. name.len - suffix.len]) orelse return null;
    if (identityOf(entry.value_ptr.*) == null) return null;
    return entry.key_ptr.*;
}

/// The table whose IDs carry `type_name`, now or formerly.
pub fn tableOfType(model: *const schema.SchemaModel, type_name: []const u8) ?[]const u8 {
    var collections = model.collections.iterator();
    while (collections.next()) |entry| if (identityOf(entry.value_ptr.*)) |identity| {
        if (std.mem.eql(u8, identity.type, type_name) or holds(identity.aliases, type_name)) return entry.key_ptr.*;
    };
    return null;
}

/// Adds the lookup root to the operator's schema and to each role that can
/// read a row of the table by its key.
pub fn publish(arena: std.mem.Allocator, types: *graphql_schema.TypeSystem, registry: *roles_mod.Registry, entries: []const schema.metadata.GlobalId) !void {
    for (entries) |entry| {
        if (!try add(arena, types, entry.table)) return error.UnidentifiableTable;
        var roles = registry.iterator();
        while (roles.next()) |role| {
            _ = try add(arena, &role.value_ptr.type_system, entry.table);
            // Allocated by `roles.compile` for this project alone, and not yet served.
            if (role.value_ptr.backend) |backend| _ = try add(arena, &@constCast(backend).type_system, entry.table);
        }
    }
}

fn add(arena: std.mem.Allocator, types: *graphql_schema.TypeSystem, name: []const u8) !bool {
    const root = types.get(types.query_type_name) orelse return false;
    var by_key: [256]u8 = undefined;
    const by_pk = std.fmt.bufPrint(&by_key, "{s}" ++ schema.by_pk_suffix, .{name}) catch return false;
    for (root.object.fields) |field| {
        if (std.mem.eql(u8, field.name, by_pk)) break;
    } else return false;
    const row = types.get(name) orelse return false;
    for (row.object.fields) |field| {
        if (std.mem.eql(u8, field.name, column)) break;
    } else return false;
    const lookup = try std.fmt.allocPrint(arena, "{s}" ++ suffix, .{name});
    for (root.object.fields) |field| if (std.mem.eql(u8, field.name, lookup)) return error.SchemaCollision;
    if (!types.types.contains("String")) try types.types.put(arena, "String", graphql_schema.scalarOf("String"));

    const string = try arena.create(graphql_schema.TypeRef);
    string.* = .{ .named = "String" };
    const fields = try arena.alloc(graphql_schema.ObjectField, root.object.fields.len + 1);
    @memcpy(fields[0..root.object.fields.len], root.object.fields);
    fields[root.object.fields.len] = .{
        .name = lookup,
        .type = .{ .named = name },
        .arguments = try arena.dupe(graphql_schema.FieldArgument, &.{.{ .name = column, .type = .{ .non_null = string } }}),
    };
    try types.types.put(arena, types.query_type_name, .{ .object = .{ .name = types.query_type_name, .fields = fields } });
    return true;
}

pub const Decoded = struct { type: []const u8, tenant: []const u8, keys: []const std.json.Value };

pub fn decode(arena: std.mem.Allocator, text: []const u8) !Decoded {
    if (text.len > 4096 or !std.mem.startsWith(u8, text, version)) return Error.InvalidGlobalId;
    const body = text[version.len..];
    const json = try arena.alloc(u8, base64.Decoder.calcSizeForSlice(body) catch return Error.InvalidGlobalId);
    base64.Decoder.decode(json, body) catch return Error.InvalidGlobalId;
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{ .parse_numbers = false }) catch return Error.InvalidGlobalId;
    ndc_ir.numbers.restore(&parsed);
    if (parsed != .array or parsed.array.items.len < 3) return Error.InvalidGlobalId;
    const parts = parsed.array.items;
    if (parts[0] != .string or parts[1] != .string) return Error.InvalidGlobalId;
    for (parts[2..]) |key| switch (key) {
        .integer, .float, .number_string, .string, .bool => {},
        else => return Error.InvalidGlobalId,
    };
    return .{ .type = parts[0].string, .tenant = parts[1].string, .keys = parts[2..] };
}

/// `field` is a validated `<table>_by_global_id` root.
pub fn plan(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    name: []const u8,
    field: Field,
    session: ?commands.Session,
    plan_read: *const fn (std.mem.Allocator, *const schema.SchemaModel, Field, ?commands.Session) anyerror!ndc_ir.Query,
) !ndc_ir.Query {
    const given = for (field.arguments) |argument| {
        if (std.mem.eql(u8, argument.name, column)) break argument.value;
    } else return Error.InvalidGlobalId;
    if (given != .string) return Error.InvalidGlobalId;
    const decoded = try decode(arena, given.string);
    const collection = model.collections.get(name) orelse return Error.InvalidGlobalId;
    const identity = identityOf(collection) orelse return Error.InvalidGlobalId;
    if (!std.mem.eql(u8, decoded.type, identity.type) and !holds(identity.aliases, decoded.type)) return Error.InvalidGlobalId;
    if (!std.mem.eql(u8, decoded.tenant, identity.tenant) or decoded.keys.len != collection.primary_key.len) return Error.InvalidGlobalId;

    const arguments = try arena.alloc(Argument, collection.primary_key.len);
    for (arguments, collection.primary_key, decoded.keys) |*argument, key, value| {
        argument.* = .{ .name = key, .value = pages.literal(value) catch return Error.InvalidGlobalId };
    }
    return plan_read(arena, model, .{
        .name = try std.fmt.allocPrint(arena, "{s}" ++ schema.by_pk_suffix, .{name}),
        .arguments = arguments,
        .selection_set = field.selection_set,
        .selected_children = true,
    }, session) catch |err| switch (err) {
        // A key of the wrong kind for its column, in an ID made by hand.
        error.InvalidArgumentType, error.InvalidPrimaryKeyArgument, error.InvalidVariableType => Error.InvalidGlobalId,
        else => err,
    };
}

test "global ids: only the current codec, with a type, a tenant and scalar keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const encode = struct {
        fn call(gpa: std.mem.Allocator, json: []const u8) ![]const u8 {
            const body = try gpa.alloc(u8, base64.Encoder.calcSize(json.len));
            return std.mem.concat(gpa, u8, &.{ version, base64.Encoder.encode(body, json) });
        }
    }.call;
    const found = try decode(a, try encode(a, "[\"item\", \"acme\", 9223372036854775807, \"x\"]"));
    try std.testing.expectEqualStrings("acme", found.tenant);
    try std.testing.expectEqual(@as(i64, 9223372036854775807), found.keys[0].integer);
    for ([_][]const u8{ "[\"item\",\"\"]", "[1,\"\",2]", "[\"item\",\"\",null]", "[\"item\",\"\",[1]]", "{}", "nonsense" }) |json|
        try std.testing.expectError(Error.InvalidGlobalId, decode(a, try encode(a, json)));
    for ([_][]const u8{ "", "g1.", "g0.WyJpdGVtIiwiIiwxXQ", "g1.!!!" }) |text|
        try std.testing.expectError(Error.InvalidGlobalId, decode(a, text));
}
