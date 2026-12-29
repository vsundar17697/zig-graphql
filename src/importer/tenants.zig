//! A Hasura v2 project that gives each schema-per-tenant tenant its own names,
//! converted to one project with one set of names. Each tenant's source is
//! rewritten to the stable names and converted on its own; all of them must
//! then grant exactly the same. Any difference blocks.

const std = @import("std");
const json = @import("json");
const schema = @import("schema");
const engine = @import("engine");
const load = @import("load.zig");
const conversion = @import("convert.zig");
const clients = @import("clients.zig");

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;
const Report = conversion.Report;
const Entry = conversion.Entry;

pub const Names = struct {
    tenants: []const Tenant,

    pub const Tenant = struct {
        id: []const u8,
        /// The v2 source holding this tenant's tables.
        source: []const u8,
        /// The database schema holding them.
        schema: []const u8,
        /// v2 role name to stable name. Every role in use must be listed.
        roles: std.json.ArrayHashMap([]const u8),
        /// v2 collection name to stable name, where that is not the table name.
        collections: std.json.ArrayHashMap([]const u8) = .{},
    };
};

const Rewrite = struct {
    arena: Allocator,
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    blocked: bool = false,

    fn block(self: *Rewrite, comptime format: []const u8, args: anytype, note: []const u8) Allocator.Error!void {
        self.blocked = true;
        try self.entries.append(self.arena, .{ .path = try std.fmt.allocPrint(self.arena, format, args), .class = .blocked, .note = note });
    }
};

fn copy(arena: Allocator, object: ObjectMap) Allocator.Error!ObjectMap {
    var out: ObjectMap = .empty;
    for (object.keys(), object.values()) |key, value| try out.put(arena, key, value);
    return out;
}

fn text(object: ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

fn child(object: ObjectMap, key: []const u8) ?ObjectMap {
    const value = object.get(key) orelse return null;
    return if (value == .object) value.object else null;
}

fn list(object: ObjectMap, key: []const u8) []const Value {
    const value = object.get(key) orelse return &.{};
    return if (value == .array) value.array.items else &.{};
}

/// Source customization that only chooses names, which the name map replaces.
fn checkCustomization(rewrite: *Rewrite, source: ObjectMap, id: []const u8) Allocator.Error!void {
    const customization = child(source, "customization") orelse return;
    for (customization.keys(), customization.values()) |key, value| {
        const allowed: []const []const u8 = if (std.mem.eql(u8, key, "root_fields"))
            &.{ "namespace", "prefix", "suffix" }
        else if (std.mem.eql(u8, key, "type_names"))
            &.{ "prefix", "suffix" }
        else
            &.{};
        const known = value == .object and for (value.object.keys()) |name| {
            const listed = for (allowed) |candidate| {
                if (std.mem.eql(u8, name, candidate)) break true;
            } else false;
            if (!listed) break false;
        } else true;
        if (!known) try rewrite.block("tenant {s}: customization.{s}", .{ id, key }, "not a naming option");
    }
}

/// One table under stable names, with stable roles.
fn table(rewrite: *Rewrite, original: ObjectMap, tenant: Names.Tenant) Allocator.Error!Value {
    const arena = rewrite.arena;
    var out = try copy(arena, original);
    const identity = child(original, "table") orelse return .{ .object = out };
    const name = text(identity, "name");
    var configuration = try copy(arena, child(original, "configuration") orelse .empty);
    const custom = text(configuration, "custom_name");
    const before = if (custom.len != 0) custom else try schema.collectionName(arena, tenant.schema, name);
    try configuration.put(arena, "custom_name", .{ .string = tenant.collections.map.get(before) orelse name });
    try out.put(arena, "configuration", .{ .object = configuration });

    for ([_][]const u8{ "select_permissions", "insert_permissions", "update_permissions", "delete_permissions" }) |key| {
        if (original.get(key) == null) continue;
        var renamed: std.json.Array = .init(arena);
        for (list(original, key)) |item| {
            if (item != .object) {
                try renamed.append(item);
                continue;
            }
            var permission = try copy(arena, item.object);
            const role = text(item.object, "role");
            if (tenant.roles.map.get(role)) |stable| {
                try permission.put(arena, "role", .{ .string = stable });
            } else try rewrite.block("tenant {s}: {s}.{s}.{s}", .{ tenant.id, name, key, role }, "the role has no stable name");
            try renamed.append(.{ .object = permission });
        }
        try out.put(arena, key, .{ .array = renamed });
    }
    return .{ .object = out };
}

/// The whole export as the converter would see it if only this tenant existed.
fn isolate(rewrite: *Rewrite, metadata: ObjectMap, tenant: Names.Tenant) Allocator.Error!?Value {
    const arena = rewrite.arena;
    const source = for (list(metadata, "sources")) |item| {
        if (item == .object and std.mem.eql(u8, text(item.object, "name"), tenant.source)) break item.object;
    } else {
        try rewrite.block("tenant {s}: source {s}", .{ tenant.id, tenant.source }, "no such source");
        return null;
    };
    try checkCustomization(rewrite, source, tenant.id);

    var roles = tenant.roles.map.iterator();
    while (roles.next()) |role| {
        var others = tenant.roles.map.iterator();
        while (others.next()) |other| {
            // Merging two roles could grant either one's rows to the other.
            if (!std.mem.eql(u8, role.key_ptr.*, other.key_ptr.*) and std.mem.eql(u8, role.value_ptr.*, other.value_ptr.*))
                try rewrite.block("tenant {s}: roles.{s}", .{ tenant.id, role.key_ptr.* }, "two roles share a stable name");
        }
    }

    var tables: std.json.Array = .init(arena);
    for (list(source, "tables")) |item| {
        if (item != .object) continue;
        const identity = child(item.object, "table") orelse continue;
        if (std.mem.eql(u8, text(identity, "schema"), tenant.schema))
            try tables.append(try table(rewrite, item.object, tenant));
    }
    var isolated = try copy(arena, source);
    _ = isolated.swapRemove("customization");
    try isolated.put(arena, "tables", .{ .array = tables });
    var sources: std.json.Array = .init(arena);
    try sources.append(.{ .object = isolated });
    var out = try copy(arena, metadata);
    try out.put(arena, "sources", .{ .array = sources });
    return .{ .object = out };
}

/// How `tenant`'s clients spell names today.
pub fn renaming(arena: Allocator, bundle: load.Bundle, tenant: Names.Tenant) Allocator.Error!clients.Renaming {
    var out: clients.Renaming = .{};
    const metadata: ObjectMap = if (bundle.metadata == .object) bundle.metadata.object else .empty;
    const source = for (list(metadata, "sources")) |item| {
        if (item == .object and std.mem.eql(u8, text(item.object, "name"), tenant.source)) break item.object;
    } else return out;
    if (child(source, "customization")) |customization| {
        if (child(customization, "root_fields")) |roots| {
            out.namespace = text(roots, "namespace");
            out.root_prefix = text(roots, "prefix");
            out.root_suffix = text(roots, "suffix");
        }
        if (child(customization, "type_names")) |types| {
            out.type_prefix = text(types, "prefix");
            out.type_suffix = text(types, "suffix");
        }
    }
    for (list(source, "tables")) |item| {
        const identity = child(if (item == .object) item.object else .empty, "table") orelse continue;
        if (!std.mem.eql(u8, text(identity, "schema"), tenant.schema)) continue;
        const name = text(identity, "name");
        const custom = text(child(item.object, "configuration") orelse .empty, "custom_name");
        const before = if (custom.len != 0) custom else try schema.collectionName(arena, tenant.schema, name);
        try out.bases.put(arena, before, tenant.collections.map.get(before) orelse name);
    }
    return out;
}

fn lessString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn sortedStrings(arena: Allocator, strings: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try arena.dupe([]const u8, strings);
    std.mem.sort([]const u8, out, {}, lessString);
    return out;
}

/// Drops the tenant's schema and fixes every order that v2 leaves free.
fn logical(arena: Allocator, declared: []const u8, tenant_schema: []const u8) !schema.metadata.Metadata {
    var metadata = try schema.metadata.parse(arena, declared);
    const qualifier = try std.mem.concat(arena, u8, &.{ tenant_schema, "." });
    const tables = try arena.alloc([]const u8, metadata.tables.len);
    var names: std.json.ArrayHashMap([]const u8) = .{};
    for (metadata.tables, tables) |name, *out| {
        out.* = if (std.mem.startsWith(u8, name, qualifier)) name[qualifier.len..] else name;
        const public = metadata.collection_names.map.get(name) orelse out.*;
        if (!std.mem.eql(u8, public, out.*)) try names.map.put(arena, out.*, public);
    }
    std.mem.sort([]const u8, tables, {}, lessString);
    metadata.tables = tables;
    const enums = try arena.alloc([]const u8, metadata.enum_tables.len);
    for (metadata.enum_tables, enums) |name, *out| {
        out.* = if (std.mem.startsWith(u8, name, qualifier)) name[qualifier.len..] else name;
    }
    std.mem.sort([]const u8, enums, {}, lessString);
    metadata.enum_tables = enums;
    var renames: std.json.ArrayHashMap(std.json.ArrayHashMap([]const u8)) = .{};
    for (metadata.column_names.map.keys(), metadata.column_names.map.values()) |name, renamed| {
        try renames.map.put(arena, if (std.mem.startsWith(u8, name, qualifier)) name[qualifier.len..] else name, renamed);
    }
    metadata.column_names = renames;
    var roots: std.json.ArrayHashMap(std.json.ArrayHashMap([]const u8)) = .{};
    for (metadata.root_fields.map.keys(), metadata.root_fields.map.values()) |name, renamed| {
        try roots.map.put(arena, if (std.mem.startsWith(u8, name, qualifier)) name[qualifier.len..] else name, renamed);
    }
    metadata.root_fields = roots;
    metadata.collection_names = names;

    const Relationship = schema.metadata.Metadata.Relationship;
    const relationships = try arena.dupe(Relationship, metadata.relationships);
    std.mem.sort(Relationship, relationships, {}, struct {
        fn less(_: void, a: Relationship, b: Relationship) bool {
            return switch (std.mem.order(u8, a.source, b.source)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, a.name, b.name),
            };
        }
    }.less);
    metadata.relationships = relationships;

    const roles = try arena.dupe(schema.metadata.Role, metadata.roles);
    std.mem.sort(schema.metadata.Role, roles, {}, struct {
        fn less(_: void, a: schema.metadata.Role, b: schema.metadata.Role) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    for (roles) |*role| {
        const Grant = schema.metadata.SelectGrant;
        const grants = try arena.dupe(Grant, role.select);
        std.mem.sort(Grant, grants, {}, struct {
            fn less(_: void, a: Grant, b: Grant) bool {
                return std.mem.lessThan(u8, a.collection, b.collection);
            }
        }.less);
        for (grants) |*grant| {
            grant.columns = try sortedStrings(arena, grant.columns);
            grant.relationships = try sortedStrings(arena, grant.relationships);
            if (grant.insert_columns) |columns| grant.insert_columns = try sortedStrings(arena, columns);
            if (grant.update_columns) |columns| grant.update_columns = try sortedStrings(arena, columns);
        }
        role.select = grants;
    }
    metadata.roles = roles;
    return metadata;
}

fn contract(arena: Allocator, catalog: schema.IntrospectionRows, metadata: schema.metadata.Metadata, tenant_schema: []const u8, why: *engine.Refusal) !engine.bundle.Digest {
    const placed = try engine.tenancy.place(arena, metadata, tenant_schema);
    const project = try engine.compileProject(arena, .{ .rows = catalog, .metadata = placed }, why);
    return (try engine.bundle.manifest(arena, &project, catalog)).contract;
}

pub fn convert(arena: Allocator, bundle: load.Bundle, catalog: schema.IntrospectionRows, names: Names) Allocator.Error!Report {
    var rewrite: Rewrite = .{ .arena = arena };
    var environment: std.StringArrayHashMapUnmanaged(void) = .empty;
    const metadata: ObjectMap = if (bundle.metadata == .object) bundle.metadata.object else .empty;

    if (names.tenants.len == 0) try rewrite.block("tenants", .{}, "no tenants");
    for ([_][]const u8{ "rest_endpoints", "query_collections" }) |key| {
        if (list(metadata, key).len != 0) try rewrite.block("{s}", .{key}, "rewrite these for the stable names");
    }
    // Parent roles are named per tenant, so composing them needs a person.
    if (list(metadata, "inherited_roles").len != 0) try rewrite.block("inherited_roles", .{}, "inherited roles are not converted across tenants");
    if (list(metadata, "actions").len != 0) try rewrite.block("actions", .{}, "actions are not converted across tenants");
    // Nothing the export tracks may be left behind.
    for (list(metadata, "sources"), 0..) |item, index| {
        if (item != .object) continue;
        const source = text(item.object, "name");
        for (list(item.object, "tables"), 0..) |entry, position| {
            const identity = child(if (entry == .object) entry.object else .empty, "table") orelse ObjectMap.empty;
            const claimed = for (names.tenants) |tenant| {
                if (std.mem.eql(u8, tenant.source, source) and std.mem.eql(u8, tenant.schema, text(identity, "schema"))) break true;
            } else false;
            if (!claimed) try rewrite.block("sources[{d}].tables[{d}]", .{ index, position }, "belongs to no tenant");
        }
    }

    var first: ?schema.metadata.Metadata = null;
    var first_json: []const u8 = "";
    var has_allowlist = false;
    var routes: []const conversion.Route = &.{};
    for (names.tenants, 0..) |tenant, index| {
        for (names.tenants[0..index]) |previous| {
            if (std.mem.eql(u8, previous.id, tenant.id) or
                (std.mem.eql(u8, previous.source, tenant.source) and std.mem.eql(u8, previous.schema, tenant.schema)))
                try rewrite.block("tenants[{d}]", .{index}, "two tenants are in one place");
        }
        if (!engine.tenancy.isTenantSchema(tenant.schema)) {
            try rewrite.block("tenant {s}: schema", .{tenant.id}, "not a safe schema name");
            continue;
        }
        const isolated = try isolate(&rewrite, metadata, tenant) orelse continue;
        const report = try conversion.convert(arena, .{ .metadata = isolated, .unread = bundle.unread, .remote_sdls = bundle.remote_sdls }, catalog);
        // Every tenant must declare the same, so one table of routes serves.
        if (routes.len == 0) routes = report.routes;
        for (report.entries) |entry| try rewrite.entries.append(arena, .{
            .path = try std.fmt.allocPrint(arena, "tenant {s}: {s}", .{ tenant.id, entry.path }),
            .class = entry.class,
            .note = entry.note,
        });
        has_allowlist = has_allowlist or report.has_allowlist;
        for (report.environment) |name| try environment.put(arena, name, {});
        const converted_text = report.metadata orelse {
            rewrite.blocked = true;
            continue;
        };
        const converted = logical(arena, converted_text, tenant.schema) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try rewrite.block("tenant {s}", .{tenant.id}, "its project cannot be made logical");
            continue;
        };
        const canonical = try json.textAs(arena, converted, .{ .indent = 1, .nulls = false });
        if (first == null) {
            first = converted;
            first_json = canonical;
        } else if (!std.mem.eql(u8, first_json, canonical)) {
            try rewrite.block("tenant {s}", .{tenant.id}, "grants or relationships differ from the first tenant's");
        }
    }

    var digest: ?[]const u8 = null;
    if (!rewrite.blocked) if (first) |agreed| {
        // The databases must agree as well: types, keys and constraints.
        for (names.tenants) |tenant| {
            var why: engine.Refusal = .{};
            const found = contract(arena, catalog, agreed, tenant.schema, &why) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try rewrite.block("tenant {s}", .{tenant.id}, try std.fmt.allocPrint(arena, "{f}", .{engine.Rejected{ .err = err, .why = why }}));
                continue;
            };
            if (digest) |expected| {
                if (!std.mem.eql(u8, expected, &found))
                    try rewrite.block("tenant {s}", .{tenant.id}, "its database gives a different contract");
            } else digest = try arena.dupe(u8, &found);
        }
    };

    return .{
        .entries = rewrite.entries.items,
        .environment = environment.keys(),
        .routes = if (rewrite.blocked) &.{} else routes,
        .metadata = if (rewrite.blocked) null else first_json,
        .contract = if (rewrite.blocked) null else digest,
        .has_allowlist = has_allowlist,
    };
}
