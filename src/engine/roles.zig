const std = @import("std");
const validation = @import("validation.zig");
const schema = @import("schema");
const ndc_ir = @import("ndc_ir");
const executor = @import("executor");
const graphql_schema = @import("graphql_schema");
const Grant = schema.metadata.SelectGrant;
const Declaration = schema.metadata.Role;
pub const Registry = std.StringHashMapUnmanaged(Role);

pub const Role = struct {
    name: []const u8 = "",
    grants: std.StringHashMapUnmanaged(Grant) = .{},
    claim_names: std.StringHashMapUnmanaged(void) = .{},
    /// A function it may call receives every session variable of the caller.
    takes_session: bool = false,
    /// Whether it can select a remote join, whose service is told every claim.
    joins_remotes: bool = false,
    schema_model: schema.SchemaModel,
    type_system: graphql_schema.TypeSystem,
    /// The role with its backend-only writes, where it has any.
    backend: ?*const Role = null,
    /// It is that one.
    is_backend: bool = false,
    controls: @import("controls.zig").Controls = .{},
};

pub fn compile(arena: std.mem.Allocator, base: *const schema.SchemaModel, declarations: []const schema.metadata.Role) !Registry {
    var roles: Registry = .{};
    for (declarations) |declaration| {
        if (declaration.name.len == 0 or std.mem.eql(u8, declaration.name, "admin")) return error.InvalidRole;
        const role = try roles.getOrPut(arena, declaration.name);
        if (role.found_existing) return error.DuplicateRole;
        const public = try frontend(arena, declaration);
        role.value_ptr.* = try compileOne(arena, base, public orelse declaration);
        if (public != null) {
            const full = try arena.create(Role);
            full.* = try compileOne(arena, base, declaration);
            full.is_backend = true;
            role.value_ptr.backend = full;
        }
    }
    return roles;
}

/// `declaration` without its backend-only writes, or null where it has none.
fn frontend(arena: std.mem.Allocator, declaration: Declaration) std.mem.Allocator.Error!?Declaration {
    for (declaration.select) |grant| {
        if (grant.insert_backend_only or grant.update_backend_only or grant.delete_backend_only) break;
    } else return null;
    var grants: std.ArrayListUnmanaged(Grant) = .empty;
    for (declaration.select) |declared| {
        var grant = declared;
        if (grant.insert_backend_only) {
            grant.insert_columns = null;
            grant.allow_explicit_owner = false;
            grant.insert_scope = null;
            grant.insert_check = .{};
            grant.insert_predicate = null;
            grant.insert_presets = .{};
            grant.insert_session_presets = .{};
            grant.insert_validation = null;
        }
        if (grant.update_backend_only) {
            grant.update_columns = null;
            grant.update_filter = null;
            grant.update_check = .{};
            grant.update_predicate = null;
            grant.update_presets = .{};
            grant.update_session_presets = .{};
            grant.update_validation = null;
        }
        if (grant.delete_backend_only) {
            grant.allow_delete = false;
            grant.delete_filter = null;
            grant.delete_validation = null;
        }
        // A grant left with nothing to read or write is no grant.
        if (grant.columns.len == 0 and grant.reads == null and grant.insert_columns == null and
            grant.update_columns == null and !grant.allow_delete) continue;
        try grants.append(arena, grant);
    }
    var out = declaration;
    out.select = grants.items;
    return out;
}

fn compileOne(arena: std.mem.Allocator, base: *const schema.SchemaModel, declaration: Declaration) !Role {
    var visible: schema.SchemaModel = .{ .scalar_types = base.scalar_types, .enum_types = base.enum_types, .root_names = base.root_names };
    var grants: std.StringHashMapUnmanaged(Grant) = .{};
    var claim_names: std.StringHashMapUnmanaged(void) = .{};
    var writes: graphql_schema.ScopedWrites = .{};
    var aggregate_collections: std.ArrayListUnmanaged([]const u8) = .empty;
    for (declaration.select) |declared_grant| {
        // What the role may read of the table; `declared_grant` also writes.
        const grant = try executor.select_policy.readView(arena, declared_grant);
        const collection = base.collections.get(grant.collection) orelse return error.InvalidGrant;
        const object = base.object_types.get(collection.object_type) orelse return error.InvalidGrant;
        // With no columns the role only writes: nothing of the rows is read.
        const writes_only = grant.columns.len == 0;
        const masked = declared_grant.reads != null;
        for (declared_grant.reads orelse &.{}) |part| {
            try executor.select_policy.validateRowFilter(object, part.row_filter);
            try executor.select_policy.validateGrantPredicate(arena, base, object, part, &claim_names);
            if (part.owner) |owner| {
                const column = object.fields.get(owner.column) orelse return error.InvalidGrant;
                if (!schema.metadata.validSessionClaimName(owner.claim) or
                    column.array or !executor.select_policy.supportsSessionScalar(column.scalar_type)) return error.InvalidGrant;
                try claim_names.put(arena, owner.claim, {});
            }
        }
        if (writes_only and !masked and (grant.allow_aggregates or grant.relationships.len != 0 or
            (declared_grant.insert_columns == null and declared_grant.update_columns == null and !declared_grant.allow_delete)))
            return error.InvalidGrant;
        for ([_]schema.metadata.FixedRowFilter{ declared_grant.row_filter, declared_grant.insert_check, declared_grant.update_check }) |filter| {
            try executor.select_policy.validateRowFilter(object, filter);
        }
        try executor.select_policy.validateGrantPredicate(arena, base, object, declared_grant, &claim_names);
        try executor.write_policy.validatePresets(object, declared_grant);
        if (declared_grant.insert_check.map.count() > 0 and declared_grant.insert_columns == null) return error.InvalidGrant;
        if (declared_grant.update_check.map.count() > 0 and declared_grant.update_columns == null) return error.InvalidGrant;
        if (declared_grant.insert_predicate != null and declared_grant.insert_columns == null) return error.InvalidGrant;
        if (declared_grant.update_predicate != null and declared_grant.update_columns == null) return error.InvalidGrant;
        if (declared_grant.insert_scope != null and declared_grant.insert_columns == null) return error.InvalidGrant;
        if (declared_grant.update_filter != null and declared_grant.update_columns == null) return error.InvalidGrant;
        if (declared_grant.delete_filter != null and !declared_grant.allow_delete) return error.InvalidGrant;
        try validation.check(declared_grant);
        const entry = try grants.getOrPut(arena, grant.collection);
        if (entry.found_existing) return error.DuplicateGrant;
        entry.value_ptr.* = declared_grant;

        var projection: schema.ObjectType = .{};
        // A grant names computed fields among its columns. One that returns
        // rows needs only the grant on the table it returns.
        var computed: std.ArrayListUnmanaged(schema.ComputedField) = .empty;
        for (collection.computed) |declared| {
            // A masked table offers no computed field that needs the whole row.
            if (masked and (declared.rows != null or !declared.isColumn())) continue;
            if (declared.rows == null) for (grant.columns) |name| {
                if (std.mem.eql(u8, name, declared.name)) try computed.append(arena, declared);
            };
            if (declared.rows) |target| for (declaration.select) |other| {
                if (std.mem.eql(u8, other.collection, target) and other.columns.len != 0) try computed.append(arena, declared);
            };
        }
        for (grant.columns) |name| {
            if (collection.computedField(name)) |declared| {
                if (declared.rows != null) return error.InvalidGrant;
                if (!declared.isColumn()) {
                    continue;
                }
            }
            const field = object.fields.get(name) orelse return error.InvalidGrant;
            const column = try projection.fields.getOrPut(arena, name);
            if (column.found_existing) return error.DuplicateGrantColumn;
            column.value_ptr.* = field;
            // A cell some parent does not show reads as null.
            for (declared_grant.reads orelse &.{}) |part| {
                for (part.columns) |granted| {
                    if (std.mem.eql(u8, granted, name)) break;
                } else column.value_ptr.nullable = true;
            }
        }
        if (declared_grant.owner) |owner| {
            const column = object.fields.get(owner.column) orelse return error.InvalidGrant;
            if (!schema.metadata.validSessionClaimName(owner.claim) or
                column.array or !executor.select_policy.supportsSessionScalar(column.scalar_type)) return error.InvalidGrant;
            try claim_names.put(arena, owner.claim, {});
        }
        for (declared_grant.insert_session_presets.map.values()) |claim| try claim_names.put(arena, claim, {});
        for (declared_grant.update_session_presets.map.values()) |claim| try claim_names.put(arena, claim, {});
        try executor.write_policy.validateWriteScope(declared_grant);
        if (collection.read_only and (declared_grant.insert_columns != null or declared_grant.update_columns != null or declared_grant.allow_delete))
            return error.InvalidGrant;
        if (declared_grant.insert_columns != null or declared_grant.update_columns != null or declared_grant.allow_delete) {
            const owner_column = if (declared_grant.owner) |owner| owner.column else null;
            if (owner_column) |column| {
                if (declared_grant.insert_columns != null and object.fields.get(column).?.is_generated) return error.InvalidGrant;
            }
            try writes.put(arena, grant.collection, .{
                .insert = if (declared_grant.insert_columns) |names|
                    try insertColumns(arena, object, owner_column, names, declared_grant.allow_explicit_owner)
                else
                    null,
                .update = if (declared_grant.update_columns) |names| try writableColumns(arena, object, owner_column, names) else null,
                .delete = declared_grant.allow_delete,
                .readable = !writes_only,
            });
        }
        var scoped_collection = collection;
        scoped_collection.computed = computed.items;
        // Only a subscription streams.
        for (grant.query_root_fields orelse &.{}) |root| if (root == .select_stream) return error.InvalidGrant;
        scoped_collection.roots = offered(grant.query_root_fields);
        scoped_collection.live_roots = offered(grant.subscription_root_fields);
        try visible.collections.put(arena, grant.collection, scoped_collection);
        try visible.object_types.put(arena, collection.object_type, projection);
        if (grant.allow_aggregates) try aggregate_collections.append(arena, grant.collection);
    }

    for (declaration.select) |declared_grant| {
        const grant = try executor.select_policy.readView(arena, declared_grant);
        if (grant.relationships.len == 0) continue;
        const server = base.relationships.get(grant.collection) orelse return error.InvalidGrant;
        var allowed: ndc_ir.RelationshipMap = .{};
        for (grant.relationships) |name| {
            const rel = server.get(name) orelse return error.InvalidGrant;
            if (!readable(grants, rel.target_collection) or rel.column_mapping.count() == 0) return error.InvalidGrant;
            const entry = try allowed.getOrPut(arena, name);
            if (entry.found_existing) return error.DuplicateGrantRelationship;
            entry.value_ptr.* = rel;
        }
        try visible.relationships.put(arena, grant.collection, allowed);
    }

    for (declaration.functions) |name| {
        const function = base.functions.get(name) orelse return error.InvalidGrant;
        if (!function.mutation or !readable(grants, function.collection)) return error.InvalidGrant;
    }
    for (base.functions.keys(), base.functions.values()) |name, function| {
        if (!readable(grants, function.collection)) continue;
        if (function.mutation) {
            for (declaration.functions) |allowed| {
                if (std.mem.eql(u8, allowed, name)) break;
            } else continue;
        }
        try visible.functions.put(arena, name, function);
    }

    return .{
        .name = declaration.name,
        .grants = grants,
        .claim_names = claim_names,
        .takes_session = for (visible.functions.values()) |function| {
            if (function.session_argument != null) break true;
        } else false,
        .schema_model = visible,
        .type_system = try graphql_schema.buildScopedTypeSystem(arena, &visible, aggregate_collections.items, writes),
    };
}

fn offered(named: ?[]const schema.metadata.QueryRoot) schema.Roots {
    var out: schema.Roots = .{ .select = false, .by_pk = false, .aggregate = false, .stream = false };
    for (named orelse return .{}) |root| switch (root) {
        .select => out.select = true,
        .select_by_pk => out.by_pk = true,
        .select_aggregate => out.aggregate = true,
        .select_stream => out.stream = true,
    };
    return out;
}

fn readable(grants: std.StringHashMapUnmanaged(Grant), collection: []const u8) bool {
    const grant = grants.get(collection) orelse return false;
    return grant.columns.len != 0 or grant.reads != null;
}

fn insertColumns(
    arena: std.mem.Allocator,
    object: schema.ObjectType,
    owner: ?[]const u8,
    names: []const []const u8,
    explicit_owner: bool,
) !schema.ObjectType {
    var projection = try writableColumns(arena, object, owner, names);
    if (explicit_owner) {
        var column = object.fields.get(owner.?).?;
        column.has_default = true; // The server supplies this value when omitted.
        try projection.fields.put(arena, owner.?, column);
    }
    return projection;
}

fn writableColumns(arena: std.mem.Allocator, object: schema.ObjectType, owner: ?[]const u8, names: []const []const u8) !schema.ObjectType {
    if (names.len == 0) return error.InvalidGrant;
    var projection: schema.ObjectType = .{};
    for (names) |name| {
        const field = object.fields.get(name) orelse return error.InvalidGrant;
        if (field.is_generated or (if (owner) |column| std.mem.eql(u8, name, column) else false)) return error.InvalidGrant;
        const column = try projection.fields.getOrPut(arena, name);
        if (column.found_existing) return error.DuplicateGrantColumn;
        column.value_ptr.* = field;
    }
    return projection;
}

test "role snapshot publishes only granted collections and columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try schema.buildSchemaModel(a, .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "todo" },
            .{ .schema_name = "public", .table_name = "account" },
        },
        .columns = &.{
            .{ .table_name = "todo", .column_name = "label", .pg_type = "text", .nullable = false },
            .{ .table_name = "todo", .column_name = "owner", .pg_type = "integer", .nullable = false },
        },
    });
    const declaration: schema.metadata.Role = .{
        .name = "user",
        .select = &.{.{
            .collection = "todo",
            .columns = &.{"label"},
            .owner = .{ .column = "owner", .claim = "x-hasura-user-id" },
        }},
    };
    const registry = try compile(a, &base, &.{declaration});
    const role = registry.get("user").?;
    try std.testing.expect(!role.schema_model.collections.contains("account"));
    try std.testing.expect(!role.schema_model.object_types.get("todo").?.fields.contains("owner"));
    try std.testing.expect(role.type_system.mutation_type_name == null);
    try std.testing.expect(role.type_system.get("todo_aggregate_fields") == null);
    try std.testing.expectError(error.DuplicateRole, compile(a, &base, &.{ declaration, declaration }));
}
