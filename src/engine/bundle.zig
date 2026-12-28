//! What a project means, as digests. The same metadata, catalog and modules
//! give the same manifest on any host, however their maps and sets are ordered.
//! Nothing from the environment enters it: no connection, secret or OID.

const std = @import("std");
const openapi = @import("openapi.zig");
const schema = @import("schema");
const graphql_schema = @import("graphql_schema");
const commands = @import("commands.zig");
const engine = @import("root.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Grant = schema.metadata.SelectGrant;

/// The project standard this build holds a project to (docs/standard.md). It is
/// stamped on a manifest and not hashed: a rule that changes what a project
/// means also changes `compiler`, which is.
pub const standard = 1;

/// Bump when the same inputs would produce a different digest.
pub const format = 1;
pub const compiler = "0.4.0";

pub const Digest = [64]u8;

pub const RoleDigest = struct { name: []const u8, sdl: Digest, policy: Digest };
/// How a role's schema or rules differ between two bundles.
pub const RoleChange = struct { path: []const u8, change: enum { added, removed, changed } };

fn roleDigest(of: *const Manifest, name: []const u8) ?RoleDigest {
    for (of.roles) |role| if (std.mem.eql(u8, role.name, name)) return role;
    return null;
}

/// The roles that differ, whatever caused it.
pub fn changedRoles(arena: std.mem.Allocator, from: *const Manifest, to: *const Manifest) std.mem.Allocator.Error![]const RoleChange {
    var roles: std.ArrayListUnmanaged(RoleChange) = .empty;
    for (from.roles) |role| {
        if (roleDigest(to, role.name)) |other| {
            if (!std.mem.eql(u8, &role.sdl, &other.sdl) or !std.mem.eql(u8, &role.policy, &other.policy))
                try roles.append(arena, .{ .path = role.name, .change = .changed });
        } else try roles.append(arena, .{ .path = role.name, .change = .removed });
    }
    for (to.roles) |role| {
        if (roleDigest(from, role.name) == null) try roles.append(arena, .{ .path = role.name, .change = .added });
    }
    return roles.items;
}

pub const OperationDigest = struct { name: []const u8, contract: Digest };
pub const EndpointDigest = struct { name: []const u8, contract: Digest };

pub const Manifest = struct {
    standard: u32 = standard,
    format: u32 = format,
    compiler: []const u8 = compiler,
    /// Tracked tables as the database describes them.
    catalog: Digest,
    /// Names and joins the operator sees.
    admin: Digest,
    roles: []const RoleDigest,
    operations: []const OperationDigest,
    endpoints: []const EndpointDigest,
    /// What a client can rely on: everything but where the tables are.
    contract: Digest = undefined,
    /// Over everything above.
    bundle: Digest = undefined,
};

fn digest(text: []const u8) Digest {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn lessString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn sorted(arena: Allocator, strings: []const []const u8) ![]const []const u8 {
    const out = try arena.dupe([]const u8, strings);
    std.mem.sort([]const u8, out, {}, lessString);
    return out;
}

/// JSON with every object's keys in order. Lists keep theirs.
fn writeCanonical(arena: Allocator, out: *std.ArrayListUnmanaged(u8), value: Value) Allocator.Error!void {
    switch (value) {
        .object => |object| {
            try out.append(arena, '{');
            for (try sorted(arena, object.keys()), 0..) |key, index| {
                if (index != 0) try out.append(arena, ',');
                try writeCanonical(arena, out, .{ .string = key });
                try out.append(arena, ':');
                try writeCanonical(arena, out, object.get(key).?);
            }
            try out.append(arena, '}');
        },
        .array => |list| {
            try out.append(arena, '[');
            for (list.items, 0..) |item, index| {
                if (index != 0) try out.append(arena, ',');
                try writeCanonical(arena, out, item);
            }
            try out.append(arena, ']');
        },
        else => try out.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, value, .{})),
    }
}

fn canonical(arena: Allocator, data: anytype) ![]const u8 {
    const text = try std.json.Stringify.valueAlloc(arena, data, .{});
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try writeCanonical(arena, &out, try std.json.parseFromSliceLeaky(Value, arena, text, .{}));
    return out.items;
}

/// Of a JSON text, however it is spaced and its keys are ordered.
pub fn textDigest(arena: Allocator, text: []const u8) !Digest {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try writeCanonical(arena, &out, try std.json.parseFromSliceLeaky(Value, arena, text, .{ .parse_numbers = false }));
    return digest(out.items);
}

test "a JSON text's digest is of what it says" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const one = try textDigest(a, "{\"a\": [1, 2.0], \"b\": null}");
    try std.testing.expectEqual(one, try textDigest(a, "{\"b\":null,\"a\":[1,2.0]}"));
    try std.testing.expect(!std.mem.eql(u8, &one, &try textDigest(a, "{\"a\":[2.0,1],\"b\":null}")));
}

/// Rows as a set: query order is not part of the catalog.
fn rowSet(arena: Allocator, comptime Row: type, rows: []const Row, model: *const schema.SchemaModel) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (rows) |row| {
        if (schema.findCollection(model, row.schema_name, row.table_name) == null) continue;
        if (Row == schema.ForeignKeyRow and
            schema.findCollection(model, row.foreign_schema_name, row.foreign_table_name) == null) continue;
        try out.append(arena, try canonical(arena, row));
    }
    std.mem.sort([]const u8, out.items, {}, lessString);
    return out.items;
}

fn byName(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn less(_: void, a: T, b: T) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less;
}

/// The SDL with types, fields, arguments and enum values in name order.
fn sdlDigest(arena: Allocator, types: *const graphql_schema.TypeSystem) !Digest {
    var ordered = types.*;
    ordered.types = .empty;
    for (types.types.keys(), types.types.values()) |name, definition| {
        var copy = definition;
        switch (copy) {
            .object => |*object| {
                const fields = try arena.dupe(graphql_schema.ObjectField, object.fields);
                for (fields) |*field| {
                    const arguments = try arena.dupe(graphql_schema.FieldArgument, field.arguments);
                    std.mem.sort(graphql_schema.FieldArgument, arguments, {}, byName(graphql_schema.FieldArgument));
                    field.arguments = arguments;
                }
                std.mem.sort(graphql_schema.ObjectField, fields, {}, byName(graphql_schema.ObjectField));
                object.fields = fields;
            },
            .input_object => |*input| {
                const fields = try arena.dupe(graphql_schema.InputField, input.fields);
                std.mem.sort(graphql_schema.InputField, fields, {}, byName(graphql_schema.InputField));
                input.fields = fields;
            },
            .enum_ => |*enumeration| enumeration.values = try sorted(arena, enumeration.values),
            .scalar => {},
            .interface => {},
            .union_ => |*union_| union_.members = try sorted(arena, union_.members),
        }
        try ordered.types.put(arena, name, copy);
    }
    return digest(try graphql_schema.renderSdl(arena, &ordered));
}

/// The joins a grant exposes or filters through: their meaning is policy.
fn joins(
    arena: Allocator,
    model: *const schema.SchemaModel,
    out: *std.StringArrayHashMapUnmanaged(void),
    collection: []const u8,
    name: []const u8,
) !?[]const u8 {
    const relationship = (model.relationships.get(collection) orelse return null).get(name) orelse return null;
    var pairs: std.ArrayListUnmanaged([]const u8) = .empty;
    var mapping = relationship.column_mapping.iterator();
    while (mapping.next()) |pair|
        try pairs.append(arena, try canonical(arena, [2][]const u8{ pair.key_ptr.*, pair.value_ptr.* }));
    std.mem.sort([]const u8, pairs.items, {}, lessString);
    try out.put(arena, try canonical(arena, .{
        .from = collection,
        .name = name,
        .to = relationship.target_collection,
        .kind = relationship.relationship_type,
        .columns = pairs.items,
    }), {});
    return relationship.target_collection;
}

fn predicateJoins(
    arena: Allocator,
    model: *const schema.SchemaModel,
    out: *std.StringArrayHashMapUnmanaged(void),
    collection: []const u8,
    predicate: Value,
) !void {
    if (predicate != .object) return;
    for (predicate.object.keys(), predicate.object.values()) |key, value| {
        if (std.mem.eql(u8, key, "_and") or std.mem.eql(u8, key, "_or")) {
            for (value.array.items) |term| try predicateJoins(arena, model, out, collection, term);
        } else if (std.mem.eql(u8, key, "_not")) {
            try predicateJoins(arena, model, out, collection, value);
        } else if (std.mem.eql(u8, key, "_exists")) {
            try predicateJoins(arena, model, out, value.object.get("_table").?.string, value.object.get("_where").?);
        } else if (try joins(arena, model, out, collection, key)) |target| {
            try predicateJoins(arena, model, out, target, value);
        }
    }
}

/// A grant and those it reads through.
fn readingGrants(arena: Allocator, grant: Grant) ![]const Grant {
    const parents = grant.reads orelse &.{};
    const out = try arena.alloc(Grant, parents.len + 1);
    out[0] = grant;
    @memcpy(out[1..], parents);
    return out;
}

/// These appear only where a grant states them, so other digests keep.
fn grantText(arena: Allocator, grant: Grant) ![]const u8 {
    var value = try std.json.parseFromSliceLeaky(Value, arena, try canonical(arena, grant), .{});
    inline for (.{ "reads", "insert_scope", "update_filter", "delete_filter", "query_root_fields", "subscription_root_fields", "insert_validation", "update_validation", "delete_validation" }) |name| {
        if (@field(grant, name) == null) _ = value.object.orderedRemove(name);
    }
    inline for (.{ "insert_backend_only", "update_backend_only", "delete_backend_only" }) |name| {
        if (!@field(grant, name)) _ = value.object.orderedRemove(name);
    }
    return canonical(arena, value);
}

fn policyDigest(arena: Allocator, model: *const schema.SchemaModel, role: *const engine.Role) !Digest {
    var grants: std.ArrayListUnmanaged([]const u8) = .empty;
    var used: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (role.declared) |declared| {
        var grant = declared;
        grant.columns = try sorted(arena, grant.columns);
        grant.relationships = try sorted(arena, grant.relationships);
        if (grant.insert_columns) |columns| grant.insert_columns = try sorted(arena, columns);
        if (grant.update_columns) |columns| grant.update_columns = try sorted(arena, columns);
        try grants.append(arena, try grantText(arena, grant));
        for (try readingGrants(arena, grant)) |part| {
            for (part.relationships) |name| _ = try joins(arena, model, &used, part.collection, name);
            for ([_]?Value{ part.predicate, part.insert_predicate, part.update_predicate, part.insert_scope, part.update_filter, part.delete_filter }) |configured| {
                if (configured) |predicate| try predicateJoins(arena, model, &used, part.collection, predicate);
            }
        }
    }
    std.mem.sort([]const u8, grants.items, {}, lessString);
    var own = digest(try canonical(arena, .{ .grants = grants.items, .joins = try sorted(arena, used.keys()) }));
    const controls = role.controls;
    if (controls.allowed != null or !controls.introspection or !std.meta.eql(controls.limits, .{})) {
        const allowed: ?[]const []const u8 = if (controls.allowed) |documents| try sorted(arena, documents.keys()) else null;
        // Named one by one, so a limit added later leaves earlier digests alone.
        own = digest(try canonical(arena, .{ own, allowed, controls.introspection, .{
            .depth = controls.limits.depth,
            .nodes = controls.limits.nodes,
            .batch = controls.limits.batch,
            .requests_per_minute = controls.limits.requests_per_minute,
        } }));
        if (controls.limits.timeout_seconds) |seconds| own = digest(try canonical(arena, .{ own, seconds }));
        if (controls.limits.objects) |objects| own = digest(try canonical(arena, .{ own, .{ .objects = objects } }));
        if (controls.limits.rate_key) |key| own = digest(try canonical(arena, .{ own, .{ .rate_key = key } }));
    }
    const backend = role.backend orelse return own;
    return digest(try canonical(arena, .{ own, try policyDigest(arena, model, backend) }));
}

fn operationDigest(arena: Allocator, command: *const commands.Command) !Digest {
    const arguments = try arena.dupe(commands.Field, command.arguments);
    std.mem.sort(commands.Field, arguments, {}, byName(commands.Field));
    return digest(try canonical(arena, .{
        .kind = command.kind,
        .arguments = arguments,
        // Response field order is part of the contract.
        .result = command.result,
        .roles = try sorted(arena, command.roles),
        .claims = try sorted(arena, command.claims),
        .graphql = command.graphql,
        .rest = if (command.rest) |rest| @as(?struct { []const u8, []const u8, u10, []const u8, bool }, .{
            @tagName(rest.method), rest.path, @backingInt(rest.status), rest.location, rest.validator,
        }) else null,
    }));
}

fn adminDigest(arena: Allocator, project: *const engine.Project) !Digest {
    var used: std.StringArrayHashMapUnmanaged(void) = .empty;
    var collections = project.model.relationships.iterator();
    while (collections.next()) |entry| {
        var names = entry.value_ptr.keyIterator();
        while (names.next()) |name| _ = try joins(arena, &project.model, &used, entry.key_ptr.*, name.*);
    }
    return digest(try canonical(arena, .{
        .sdl = try sdlDigest(arena, &project.types),
        .joins = try sorted(arena, used.keys()),
    }));
}

/// `rows` is the catalog `project` was compiled from. Borrows from `arena`.
pub fn manifest(arena: Allocator, project: *const engine.Project, rows: schema.IntrospectionRows) !Manifest {
    const model = &project.model;

    var roles: std.ArrayListUnmanaged(RoleDigest) = .empty;
    var iterator = project.roles.iterator();
    while (iterator.next()) |entry| {
        try roles.append(arena, .{
            .name = entry.key_ptr.*,
            .sdl = try sdlDigest(arena, &entry.value_ptr.type_system),
            .policy = try policyDigest(arena, model, entry.value_ptr),
        });
    }
    std.mem.sort(RoleDigest, roles.items, {}, byName(RoleDigest));

    var operations: std.ArrayListUnmanaged(OperationDigest) = .empty;
    for (project.commands.items) |published|
        try operations.append(arena, .{ .name = published.command.name, .contract = try operationDigest(arena, published.command) });
    std.mem.sort(OperationDigest, operations.items, {}, byName(OperationDigest));

    var bound: std.ArrayListUnmanaged(EndpointDigest) = .empty;
    for (project.endpoints) |endpoint| {
        const method = @tagName(endpoint.method);
        try bound.append(arena, .{ .name = endpoint.name, .contract = digest(if (endpoint.sunset.len == 0)
            try canonical(arena, .{ .method = method, .path = endpoint.path, .query = endpoint.query })
        else
            try canonical(arena, .{ .method = method, .path = endpoint.path, .query = endpoint.query, .sunset = endpoint.sunset })) });
    }
    std.mem.sort(EndpointDigest, bound.items, {}, byName(EndpointDigest));

    var out: Manifest = .{
        .catalog = digest(try canonical(arena, .{
            .tables = try rowSet(arena, schema.TableRow, rows.tables, model),
            .columns = try rowSet(arena, schema.ColumnRow, rows.columns, model),
            .foreign_keys = try rowSet(arena, schema.ForeignKeyRow, rows.foreign_keys, model),
            .primary_keys = try rowSet(arena, schema.PrimaryKeyRow, rows.primary_keys, model),
            .conflict_constraints = try rowSet(arena, schema.ConflictConstraintRow, rows.conflict_constraints, model),
        })),
        .admin = try adminDigest(arena, project),
        .roles = roles.items,
        .operations = operations.items,
        .endpoints = bound.items,
    };
    out.contract = digest(try canonical(arena, .{
        .format = out.format,
        .compiler = out.compiler,
        .admin = out.admin,
        .roles = out.roles,
        .operations = out.operations,
        .endpoints = out.endpoints,
    }));
    out.bundle = digest(try canonical(arena, .{
        .format = out.format,
        .compiler = out.compiler,
        .catalog = out.catalog,
        .admin = out.admin,
        .roles = out.roles,
        .operations = out.operations,
        .endpoints = out.endpoints,
    }));
    // Where a handler is and what it is sent are the deployment's, not the
    // client's: they change the bundle and not the contract.
    if (project.actions.items.len != 0) {
        const definitions = try arena.alloc([]const u8, project.actions.items.len);
        for (project.actions.items, definitions) |action, *entry| entry.* = try canonical(arena, action.declared);
        out.bundle = digest(try canonical(arena, .{ .base = out.bundle, .actions = try sorted(arena, definitions) }));
    }
    // Folded in only when there are some, so other projects keep their digests.
    const enum_values = try rowSet(arena, schema.EnumValueRow, rows.enum_values, model);
    if (enum_values.len != 0) {
        out.catalog = digest(try canonical(arena, .{ .base = out.catalog, .enum_values = enum_values }));
        out.bundle = digest(try canonical(arena, .{ .base = out.bundle, .catalog = out.catalog }));
    }
    var signatures: std.ArrayListUnmanaged([]const u8) = .empty;
    for (rows.functions) |row| {
        if (model.usesFunction(row.schema_name, row.function_name)) try signatures.append(arena, try canonical(arena, row));
    }
    for (rows.native_columns) |row| try signatures.append(arena, try canonical(arena, row));
    for (model.functions.values()) |function| if (function.template) |template| {
        try signatures.append(arena, try canonical(arena, .{ .query = function.db_name, .template = template }));
    };
    if (signatures.items.len != 0) {
        std.mem.sort([]const u8, signatures.items, {}, lessString);
        out.catalog = digest(try canonical(arena, .{ .base = out.catalog, .functions = signatures.items }));
        out.bundle = digest(try canonical(arena, .{ .base = out.bundle, .catalog = out.catalog }));
    }
    // A revision pins what its clients are told, so that the same revision
    // never describes `/api/v1/` two ways. Only where there is something there.
    const described = try openapi.document(arena, project, null);
    if (described.object.get("paths").?.object.count() != 0) {
        const pinned = digest(try std.json.Stringify.valueAlloc(arena, described, .{ .whitespace = .indent_1 }));
        out.bundle = digest(try canonical(arena, .{ .base = out.bundle, .openapi = pinned }));
    }
    if (project.documents.count() != 0) {
        const documents = try sorted(arena, project.documents.keys());
        out.contract = digest(try canonical(arena, .{ .base = out.contract, .documents = documents }));
        out.bundle = digest(try canonical(arena, .{ .base = out.bundle, .documents = documents }));
    }
    return out;
}
