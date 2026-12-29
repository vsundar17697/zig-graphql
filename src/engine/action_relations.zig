//! Relationships from an action's output to tables, as v2 has them. The rows the
//! handler answered are read as rows of the table they join, and the join runs
//! as a mutation's `returning` does: the caller's permissions apply to what it
//! reaches, not to the handler's own values.

const std = @import("std");
const json = @import("json");
const schema = @import("schema");
const ndc_ir = @import("ndc_ir");
const executor = @import("executor");
const graphql_parser = @import("graphql_parser");
const roles_mod = @import("roles.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Model = schema.SchemaModel;
const Relationship = schema.metadata.ActionType.Relationship;

/// The collection the handler's rows are read as. No table can be named so.
pub const answered = "$action";

pub const Caller = struct { role: *const roles_mod.Role, claims: executor.Claims };

/// One selected relationship field, planned.
pub const Join = struct {
    /// The key it answers under, beside the handler's own values.
    key: []const u8,
    /// The one field, to shape its rows as an answer.
    selection: []const graphql_parser.Field,
    query: *const ndc_ir.Query,
    model: *const Model,
    /// The rows to read it over, as JSON, one per value in `into`.
    rows: []const u8,
    into: []const *Value,
};

/// The relationship `field` follows, and whether it asks for its aggregate.
fn followed(relationships: []const Relationship, field: []const u8) ?*const Relationship {
    for (relationships) |*relationship| {
        if (std.mem.eql(u8, relationship.name, field)) return relationship;
    }
    for (relationships) |*relationship| {
        if (relationship.kind == .array and std.mem.endsWith(u8, field, "_aggregate") and
            std.mem.eql(u8, field[0 .. field.len - "_aggregate".len], relationship.name)) return relationship;
    }
    return null;
}

pub fn selected(relationships: []const Relationship, selection: []const graphql_parser.Field) bool {
    for (selection) |field| if (followed(relationships, field.name) != null) return true;
    return false;
}

const Row = struct { raw: std.json.ObjectMap, shaped: *Value };

/// The objects of `shaped`, each beside what the handler answered for it.
fn collect(arena: Allocator, raw: Value, shaped: *Value, out: *std.ArrayListUnmanaged(Row)) Allocator.Error!void {
    switch (shaped.*) {
        .array => |items| if (raw == .array and raw.array.items.len == items.items.len) {
            for (raw.array.items, items.items) |item, *into| try collect(arena, item, into, out);
        },
        .object => if (raw == .object) try out.append(arena, .{ .raw = raw.object, .shaped = shaped }),
        else => {},
    }
}

/// `base` with `$action` in it: a collection over `table`'s row type that
/// reaches `table` itself through `relationship`.
fn extended(arena: Allocator, base: *const Model, relationship: *const Relationship) !*const Model {
    const table = base.collections.get(relationship.target) orelse return error.UnknownCollection;
    const columns = base.object_types.get(table.object_type) orelse return error.UnknownCollection;
    var object: schema.ObjectType = .{};
    var joined: ndc_ir.Relationship = .{ .target_collection = relationship.target, .relationship_type = relationship.kind, .declared = true };
    for (relationship.columns) |pair| {
        var column = columns.fields.get(pair.target) orelse {
            // A role need not see the columns the join reads.
            continue;
        };
        column.nullable = true;
        try object.fields.put(arena, pair.target, column);
    }
    for (relationship.columns) |pair| try joined.column_mapping.put(arena, pair.target, pair.target);

    const out = try arena.create(Model);
    out.* = base.*;
    out.collections = try base.collections.clone(arena);
    out.object_types = try base.object_types.clone(arena);
    out.relationships = try base.relationships.clone(arena);
    try out.collections.put(arena, answered, .{
        .db_schema = table.db_schema,
        .db_table = table.db_table,
        .object_type = answered,
        .primary_key = &.{},
        .columns = table.columns,
    });
    try out.object_types.put(arena, answered, object);
    var links: ndc_ir.RelationshipMap = .{};
    try links.put(arena, relationship.name, joined);
    try out.relationships.put(arena, answered, links);
    return out;
}

/// The joins `selection` asks for over `shaped`, the answer as the caller reads
/// it, where `raw` is what the handler sent.
pub fn plan(
    arena: Allocator,
    model: *const Model,
    caller: ?Caller,
    relationships: []const Relationship,
    selection: []const graphql_parser.Field,
    raw: Value,
    shaped: *Value,
) ![]const Join {
    var rows: std.ArrayListUnmanaged(Row) = .empty;
    try collect(arena, raw, shaped, &rows);
    var out: std.ArrayListUnmanaged(Join) = .empty;
    if (rows.items.len == 0) return out.items;
    for (selection) |field| {
        const relationship = followed(relationships, field.name) orelse continue;
        const table = model.collections.get(relationship.target) orelse return error.UnknownCollection;

        const full = try extended(arena, model, relationship);
        const visible = if (caller) |bound| try extended(arena, &bound.role.schema_model, relationship) else full;
        const query = try arena.create(ndc_ir.Query);
        const only = try arena.dupe(graphql_parser.Field, &.{field});
        query.* = try graphql_parser.lowerReturning(arena, only, answered, visible);
        if (caller) |bound| {
            var grants = try bound.role.grants.clone(arena);
            const columns = try arena.alloc([]const u8, relationship.columns.len);
            for (relationship.columns, columns) |pair, *column| column.* = pair.target;
            const view: executor.View = .{
                .collection = answered,
                .columns = columns,
                .relationships = try arena.dupe([]const u8, &.{relationship.name}),
            };
            try grants.put(arena, answered, .{ .read = view, .written = view });
            // The join's columns are the handler's values, so reading them needs
            // no grant of the table's own: the plan is over the whole model.
            query.* = try executor.select_policy.applyReturning(arena, query, full, grants, bound.claims);
        }
        query.bareNested();

        const sent = try arena.alloc(Value, rows.items.len);
        const into = try arena.alloc(*Value, rows.items.len);
        for (rows.items, sent, into) |row, *object, *target| {
            var values: std.json.ObjectMap = .empty;
            for (relationship.columns) |pair|
                try values.put(arena, table.dbColumn(pair.target), row.raw.get(pair.source) orelse .null);
            object.* = .{ .object = values };
            target.* = row.shaped;
        }
        try out.append(arena, .{
            .key = field.responseKey(),
            .selection = only,
            .query = query,
            .model = full,
            .rows = try json.text(arena, sent),
            .into = into,
        });
    }
    return out.items;
}
