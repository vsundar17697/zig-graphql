//! Tenants that share tables. The metadata has lost the tenant column from
//! what roles may write (`tenancy.share`); here each compiled table is told
//! which column says whose a row is, and the policies then hold every read and
//! write to the caller's tenant. What cannot be held so stops the server.

const std = @import("std");
const schema = @import("schema");
const executor = @import("executor");
const tenancy = @import("tenancy");
const events = @import("events");
const Project = @import("root.zig").Project;

const log = std.log.scoped(.tenancy);

pub const Error = std.mem.Allocator.Error || error{
    /// A table says neither whose its rows are nor that they are everyone's.
    TableWithoutTenant,
    UnknownTenantTable,
    UnsupportedTenantColumn,
    /// Its SQL writes, and it is not told for whom.
    FunctionWithoutSession,
} || events.Error;

/// Call once, after `compileProject` and before anything is planned.
pub fn apply(arena: std.mem.Allocator, project: *Project, rows: tenancy.Rows) Error!void {
    const model = &project.model;
    model.requires_tenant = true;

    var named: std.StringHashMapUnmanaged(void) = .empty;
    var collections = model.collections.iterator();
    while (collections.next()) |entry| {
        const collection = entry.value_ptr;
        // Rows only a native query produces, and there are none.
        if (collection.logical) continue;
        const table = try tableName(arena, collection);
        try named.put(arena, table, {});
        if (rows.isGlobal(table)) continue;
        const column = collection.apiColumn(rows.columns.map.get(table) orelse rows.column);
        const field = model.object_types.get(collection.object_type).?.fields.get(column) orelse {
            log.err("table {s} has no column {s}: name the one that says whose a row is in shared.columns, or list the table in shared.global", .{ table, column });
            return error.TableWithoutTenant;
        };
        if (field.array or field.computed or field.is_generated or !executor.select_policy.supportsSessionScalar(field.scalar_type)) {
            log.err("{s}.{s} cannot be compared with a tenant", .{ table, column });
            return error.UnsupportedTenantColumn;
        }
        collection.tenant = column;
    }
    // A misspelt name would leave a table to the default, or say it is everyone's in vain.
    for ([_][]const []const u8{ rows.global, rows.columns.map.keys() }) |tables| for (tables) |table| {
        if (named.contains(table)) continue;
        log.err("shared names {s}, which is not a tracked table", .{table});
        return error.UnknownTenantTable;
    };
    for (model.functions.keys(), model.functions.values()) |name, function| {
        if (!function.mutation or function.session_argument != null) continue;
        log.err("function {s} writes, and needs a session argument to be told the tenant", .{name});
        return error.FunctionWithoutSession;
    }
    try warnOfLooseKeys(arena, model);
    try nameEvents(arena, project, rows);
}

/// Has what is captured say whose each row is. Asks nothing of the rest, so
/// that metadata since replaced can still be undone.
pub fn nameEvents(arena: std.mem.Allocator, project: *Project, rows: tenancy.Rows) events.Error!void {
    const model = &project.model;
    const declared = try arena.alloc(schema.metadata.EventTrigger, project.subscriptions.len);
    for (project.subscriptions, declared) |subscription, *out| {
        out.* = subscription.declared;
        const collection = model.collections.getPtr(subscription.declared.table).?;
        const table = try tableName(arena, collection);
        if (rows.isGlobal(table)) continue;
        const column = collection.apiColumn(rows.columns.map.get(table) orelse rows.column);
        if (model.object_types.get(collection.object_type).?.fields.contains(column)) collection.tenant = column;
    }
    project.events = try events.plan(arena, model, declared);
}

fn tableName(arena: std.mem.Allocator, collection: *const schema.Collection) std.mem.Allocator.Error![]const u8 {
    if (std.mem.eql(u8, collection.db_schema, "public")) return collection.db_table;
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ collection.db_schema, collection.db_table });
}

/// A reference that leaves out the tenant may point at another tenant's row.
/// Nobody reads through it, but the other tenant's delete can cascade here.
fn warnOfLooseKeys(arena: std.mem.Allocator, model: *const schema.SchemaModel) std.mem.Allocator.Error!void {
    var loose: std.ArrayListUnmanaged([]const u8) = .empty;
    var sources = model.relationships.iterator();
    while (sources.next()) |source| {
        const from = (model.collections.get(source.key_ptr.*) orelse continue).tenant orelse continue;
        var relationships = source.value_ptr.iterator();
        while (relationships.next()) |entry| {
            const relationship = entry.value_ptr;
            if (relationship.relationship_type != .object) continue;
            const to = (model.collections.get(relationship.target_collection) orelse continue).tenant orelse continue;
            if (relationship.column_mapping.get(from)) |mapped| if (std.mem.eql(u8, mapped, to)) continue;
            try loose.append(arena, try std.fmt.allocPrint(arena, "{s}.{s}", .{ source.key_ptr.*, entry.key_ptr.* }));
        }
    }
    if (loose.items.len == 0) return;
    std.mem.sort([]const u8, loose.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    log.warn("{d} relationships leave out the tenant, so a row can refer to another tenant's: {s}", .{ loose.items.len, try std.mem.join(arena, ", ", loose.items) });
}
