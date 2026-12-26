//! Compile a select grant into a query before SQL generation.
//! The caller supplies policy configuration and verified session claims.
const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const pg_wire = @import("pg_wire");
const executor = @import("run.zig");

pub const Grant = schema.metadata.SelectGrant;

pub const Error = std.mem.Allocator.Error || error{
    SelectDenied,
    ColumnDenied,
    AggregateDenied,
    UnsupportedPolicyQuery,
    MissingSessionClaim,
    InvalidSessionClaim,
    InvalidGrant,
};

pub const GrantMap = std.StringHashMapUnmanaged(Grant);

pub const SessionClaims = union(enum) {
    values: *const std.json.ObjectMap,
    headers: std.StringHashMapUnmanaged([]const u8),

    signed: std.json.ObjectMap,

    /// The session variables a function's session argument receives.
    pub fn document(self: SessionClaims, arena: std.mem.Allocator, role: []const u8) std.mem.Allocator.Error!std.json.Value {
        var out: std.json.ObjectMap = .empty;
        switch (self) {
            .headers => |headers| {
                var entries = headers.iterator();
                while (entries.next()) |entry| if (std.mem.startsWith(u8, entry.key_ptr.*, "x-hasura-"))
                    try out.put(arena, entry.key_ptr.*, .{ .string = entry.value_ptr.* });
            },
            .values => |values| for (values.keys(), values.values()) |key, value| {
                if (std.mem.startsWith(u8, key, "x-hasura-")) try out.put(arena, key, value);
            },
            .signed => |values| for (values.keys(), values.values()) |key, value| {
                if (std.mem.startsWith(u8, key, "x-hasura-")) try out.put(arena, key, value);
            },
        }
        _ = out.orderedRemove("x-hasura-admin-secret");
        try out.put(arena, "x-hasura-role", .{ .string = role });
        return .{ .object = out };
    }

    pub fn scalarValue(self: SessionClaims, scalar: []const u8, name: []const u8) Error!std.json.Value {
        const raw = try self.rawValue(name);
        return coerceScalar(scalar, raw, self != .values);
    }

    fn listValue(self: SessionClaims, arena: std.mem.Allocator, scalar: []const u8, name: []const u8) Error!std.json.Value {
        const raw = try self.rawValue(name);
        const list = if (raw == .string and self != .values)
            std.json.parseFromSliceLeaky(std.json.Value, arena, raw.string, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return Error.InvalidSessionClaim,
            }
        else
            raw;
        if (list != .array) return Error.InvalidSessionClaim;
        var values = try std.json.Array.initCapacity(arena, list.array.items.len);
        for (list.array.items) |item| {
            values.appendAssumeCapacity(try coerceScalar(scalar, item, self != .values));
        }
        return .{ .array = values };
    }

    pub fn rawValue(self: SessionClaims, name: []const u8) Error!std.json.Value {
        return switch (self) {
            .values => |values| values.get(name) orelse Error.MissingSessionClaim,
            .signed => |values| values.get(name) orelse Error.MissingSessionClaim,
            .headers => |headers| if (headers.get(name)) |value| .{ .string = value } else Error.MissingSessionClaim,
        };
    }

    fn coerceScalar(scalar: []const u8, raw: std.json.Value, coerce_strings: bool) Error!std.json.Value {
        const value = if (coerce_strings and raw == .string) blk: {
            if (raw.string.len == 0) return Error.InvalidSessionClaim;
            if (schema.isIntegerScalar(scalar))
                break :blk std.json.Value{ .integer = std.fmt.parseInt(i64, raw.string, 10) catch return Error.InvalidSessionClaim };
            if (std.mem.eql(u8, scalar, "Boolean")) {
                if (std.mem.eql(u8, raw.string, "true")) break :blk std.json.Value{ .bool = true };
                if (std.mem.eql(u8, raw.string, "false")) break :blk std.json.Value{ .bool = false };
                return Error.InvalidSessionClaim;
            }
            break :blk raw;
        } else raw;
        if (!validOwnerValue(scalar, value)) return Error.InvalidSessionClaim;
        return value;
    }
};

/// Produces an arena-scoped query borrowing from the original input and
/// verified claims. Free the arena as a unit after execution.
pub fn apply(
    arena: std.mem.Allocator,
    input: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
    grant: Grant,
    claims: *const std.json.ObjectMap,
) Error!ndc_ir.Query {
    var grants: GrantMap = .{};
    try grants.put(arena, grant.collection, grant);
    return applyRole(arena, input, schema_model, grants, .{ .values = claims });
}

pub fn applyRole(
    arena: std.mem.Allocator,
    input: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
    grants: GrantMap,
    claims: SessionClaims,
) Error!ndc_ir.Query {
    const grant = try readView(arena, grants.get(input.collection) orelse return Error.SelectDenied);
    if (grant.columns.len == 0) return Error.SelectDenied;
    var reached: Reached = .{};
    const planner: Planner = .{ .arena = arena, .schema_model = schema_model, .grants = grants, .claims = claims, .reached = &reached };
    if (grant.reads != null) try reached.put(arena, grant.collection, grant);
    var authorized = try planner.query(input, grant, 0);
    authorized.masks = try planner.masks();
    return authorized;
}

/// Every query root any of the grants offers.
pub fn rootUnion(arena: std.mem.Allocator, grants: []const Grant, comptime which: []const u8) std.mem.Allocator.Error!?[]const schema.metadata.QueryRoot {
    var found = std.enums.EnumArray(schema.metadata.QueryRoot, bool).initFill(false);
    for (grants) |grant| for (@field(grant, which) orelse return null) |root| found.set(root, true);
    var out: std.ArrayListUnmanaged(schema.metadata.QueryRoot) = .empty;
    for (std.enums.values(schema.metadata.QueryRoot)) |root| if (found.get(root)) try out.append(arena, root);
    return out.items;
}

/// What a grant lets its role read. A composed grant reads through its parents,
/// which its own scope (that of its writes) does not describe.
pub fn readView(arena: std.mem.Allocator, grant: Grant) std.mem.Allocator.Error!Grant {
    const parents = grant.reads orelse return grant;
    var columns: std.StringArrayHashMapUnmanaged(void) = .empty;
    var relationships: std.StringArrayHashMapUnmanaged(void) = .empty;
    var out: Grant = .{ .collection = grant.collection, .columns = &.{}, .reads = parents };
    for (parents) |parent| {
        for (parent.columns) |name| try columns.put(arena, name, {});
        for (parent.relationships) |name| try relationships.put(arena, name, {});
        out.allow_aggregates = out.allow_aggregates or parent.allow_aggregates;
        // The largest limit any parent states, as in v2.
        if (parent.limit) |limit| out.limit = @max(out.limit orelse 0, limit);
    }
    out.query_root_fields = try rootUnion(arena, parents, "query_root_fields");
    out.subscription_root_fields = try rootUnion(arena, parents, "subscription_root_fields");
    out.columns = columns.keys();
    out.relationships = relationships.keys();
    return out;
}

/// The composed tables a read reaches, each of which needs its mask.
const Reached = std.StringArrayHashMapUnmanaged(Grant);

/// `applyRole` for the selection a mutation returns. The written rows are not
/// filtered again, but what they reach is.
pub fn applyReturning(
    arena: std.mem.Allocator,
    input: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
    grants: GrantMap,
    claims: SessionClaims,
) Error!ndc_ir.Query {
    var unfiltered = try readView(arena, grants.get(input.collection) orelse return Error.SelectDenied);
    if (unfiltered.columns.len == 0) return Error.SelectDenied;
    unfiltered.row_filter = .{};
    unfiltered.predicate = null;
    unfiltered.owner = null;
    unfiltered.limit = null;
    var reached: Reached = .{};
    const planner: Planner = .{ .arena = arena, .schema_model = schema_model, .grants = grants, .claims = claims, .reached = &reached };
    // A composed role's cells stay masked on the rows it just wrote.
    if (unfiltered.reads != null) try reached.put(arena, unfiltered.collection, unfiltered);
    var authorized = try planner.query(input, unfiltered, 0);
    authorized.masks = try planner.masks();
    authorized.over_written_rows = true;
    return authorized;
}

pub fn scopeCallerPredicate(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    grants: GrantMap,
    claims: SessionClaims,
    grant: Grant,
    predicate: ndc_ir.Expression,
) Error!ndc_ir.Expression {
    const planner: Planner = .{ .arena = arena, .schema_model = model, .grants = grants, .claims = claims };
    return planner.predicate(grant, predicate, 0);
}

const Planner = struct {
    arena: std.mem.Allocator,
    schema_model: *const schema.SchemaModel,
    grants: GrantMap,
    claims: SessionClaims,
    /// Null while authorizing a write's filter, which runs unmasked and so
    /// must not reach a composed table.
    reached: ?*Reached = null,

    /// The grant governing a read of another table.
    fn reading(self: Planner, collection: []const u8) Error!Grant {
        const grant = try readView(self.arena, self.grants.get(collection) orelse return Error.SelectDenied);
        if (grant.reads != null) {
            const reached = self.reached orelse return Error.SelectDenied;
            try reached.put(self.arena, collection, grant);
        }
        return grant;
    }

    /// One mask per composed table: the rows any parent admits, and each column
    /// only on the rows of a parent that grants it.
    fn masks(self: Planner) Error![]const ndc_ir.Mask {
        const found = self.reached.?.values();
        const out = try self.arena.alloc(ndc_ir.Mask, found.len);
        for (found, out) |grant, *mask| {
            const parents = grant.reads.?;
            const object = try self.objectFor(grant);
            const admits = try self.arena.alloc(?ndc_ir.Expression, parents.len);
            for (parents, admits) |parent, *admitted| admitted.* = try self.scanPredicate(parent, null, 0);
            var cells: std.ArrayListUnmanaged(ndc_ir.Mask.Cell) = .empty;
            for (grant.columns) |column| {
                var granting: std.ArrayListUnmanaged(?ndc_ir.Expression) = .empty;
                for (parents, admits) |parent, admitted| {
                    for (parent.columns) |name| if (std.mem.eql(u8, name, column)) {
                        try granting.append(self.arena, admitted);
                        break;
                    };
                }
                // A column every parent grants shows on every admitted row.
                if (granting.items.len == parents.len) continue;
                const when = try self.either(granting.items) orelse continue;
                try cells.append(self.arena, .{ .column = column, .when = when });
            }
            var columns: std.ArrayListUnmanaged([]const u8) = .empty;
            for (object.fields.keys()) |name| try columns.append(self.arena, name);
            mask.* = .{ .collection = grant.collection, .filter = try self.either(admits), .cells = cells.items, .columns = columns.items };
        }
        return out;
    }

    /// Null when one of them admits every row.
    fn either(self: Planner, conditions: []const ?ndc_ir.Expression) Error!?ndc_ir.Expression {
        const terms = try self.arena.alloc(ndc_ir.Expression, conditions.len);
        for (conditions, terms) |condition, *term| term.* = condition orelse return null;
        return if (terms.len == 1) terms[0] else .{ .or_ = terms };
    }

    fn query(self: Planner, input: *const ndc_ir.Query, grant: Grant, depth: usize) Error!ndc_ir.Query {
        if (depth >= 64) return Error.UnsupportedPolicyQuery;
        const object = try self.objectFor(grant);
        const declared = self.schema_model.collections.get(grant.collection) orelse return Error.InvalidGrant;
        for (grant.columns) |column| {
            if (!object.fields.contains(column) and declared.computedField(column) == null) return Error.InvalidGrant;
        }

        var authorized = input.*;
        authorized.fields = .{};
        authorized.relationships = .{}; // Only the server schema defines joins.
        for (input.fields.keys(), input.fields.values()) |alias, field| {
            const scoped: ndc_ir.Field = switch (field) {
                .column => |projection| blk: {
                    if (!projection.join_key) try requireColumn(grant, projection.column);
                    break :blk field;
                },
                .relationship => |rel| blk: {
                    const target = try self.relationshipTarget(grant, rel.relationship);
                    if (!std.mem.eql(u8, target.collection, rel.query.collection)) return Error.UnsupportedPolicyQuery;
                    const child = try self.arena.create(ndc_ir.Query);
                    child.* = try self.query(rel.query, try self.reading(rel.query.collection), depth + 1);
                    break :blk .{ .relationship = .{ .relationship = rel.relationship, .query = child } };
                },
                .computed => |computed| blk: {
                    var scoped_computed = computed;
                    if (computed.query) |nested| {
                        const child = try self.arena.create(ndc_ir.Query);
                        child.* = try self.query(nested, try self.reading(nested.collection), depth + 1);
                        scoped_computed.query = child;
                    } else {
                        // The role's model holds only the computed fields it was granted.
                        var granted = false;
                        for (grant.columns) |name| {
                            const entry = self.schema_model.collections.get(input.collection).?.computedField(name) orelse continue;
                            granted = granted or (std.mem.eql(u8, entry.db_schema, computed.call.schema) and std.mem.eql(u8, entry.db_name, computed.call.name));
                        }
                        if (!granted) return Error.ColumnDenied;
                    }
                    break :blk .{ .computed = scoped_computed };
                },
            };
            try authorized.fields.put(self.arena, alias, scoped);
        }
        authorized.order_by = try self.orderBy(grant, input.order_by);
        for (input.distinct_on) |column| try requireColumn(grant, column);
        if ((input.requires_aggregate_permission or input.aggregates.count() != 0) and !grant.allow_aggregates) return Error.AggregateDenied;
        for (input.aggregates.values()) |aggregate| switch (aggregate) {
            .star_count => {},
            .column_count => |count| try requireColumn(grant, count.column),
            .composite_count => |count| for (count.columns) |column| try requireColumn(grant, column),
            .single_column => |item| try requireColumn(grant, item.column),
        };

        if (grant.limit) |limit| {
            authorized.limit = @min(input.limit orelse limit, limit);
            authorized.aggregate_window = .{ .limit = input.limit };
        }
        authorized.predicate = try self.scanPredicate(grant, input.predicate, depth);
        return authorized;
    }

    fn orderBy(self: Planner, root: Grant, input: []const ndc_ir.OrderByElement) Error![]ndc_ir.OrderByElement {
        const orders = try self.arena.dupe(ndc_ir.OrderByElement, input);
        for (orders) |*order| {
            if (order.target.path.len >= 64 or (order.path_predicates.len != 0 and order.path_predicates.len != order.target.path.len) or order.aggregate_limit != null or
                (order.aggregate != null and order.target.path.len == 0)) return Error.UnsupportedPolicyQuery;
            var grant = root;
            const filters = try self.arena.alloc(?ndc_ir.Expression, order.target.path.len);
            for (order.target.path, filters, 0..) |name, *filter, i| {
                const target = try self.relationshipTarget(grant, name);
                const relationship = self.schema_model.relationships.get(grant.collection).?.get(name).?;
                const is_aggregate_target = order.aggregate != null and i + 1 == filters.len;
                const expected: @TypeOf(relationship.relationship_type) = if (is_aggregate_target) .array else .object;
                if (relationship.relationship_type != expected) return Error.UnsupportedPolicyQuery;
                grant = target;
                const caller_filter = if (order.path_predicates.len == 0) null else order.path_predicates[i];
                const scoped_filter = try self.scanPredicate(grant, caller_filter, 0);
                filter.* = if (grant.limit == 0) .{ .or_ = &.{} } else scoped_filter;
            }
            if (order.aggregate != null) {
                if (!grant.allow_aggregates) return Error.AggregateDenied;
                order.aggregate_limit = grant.limit;
            }
            if (order.aggregate != .count) try requireColumn(grant, order.target.name);
            order.path_predicates = filters;
        }
        return orders;
    }

    fn objectFor(self: Planner, grant: Grant) Error!schema.ObjectType {
        const collection = self.schema_model.collections.get(grant.collection) orelse return Error.InvalidGrant;
        return self.schema_model.object_types.get(collection.object_type) orelse Error.InvalidGrant;
    }

    fn relationshipTarget(self: Planner, grant: Grant, name: []const u8) Error!Grant {
        for (grant.relationships) |allowed| {
            if (std.mem.eql(u8, allowed, name)) break;
        } else return Error.UnsupportedPolicyQuery;
        const relationships = self.schema_model.relationships.get(grant.collection) orelse return Error.InvalidGrant;
        const rel = relationships.get(name) orelse return Error.InvalidGrant;
        if (rel.column_mapping.count() == 0) return Error.InvalidGrant;
        return self.reading(rel.target_collection);
    }

    fn scanPredicate(self: Planner, grant: Grant, input: ?ndc_ir.Expression, depth: usize) Error!?ndc_ir.Expression {
        const scoped = if (input) |value| try self.predicate(grant, value, depth) else null;
        if (grant.reads != null) return scoped;
        return rowCondition(self.arena, self.schema_model, try self.objectFor(grant), grant, self.claims, scoped);
    }

    fn predicate(self: Planner, grant: Grant, expr: ndc_ir.Expression, depth: usize) Error!ndc_ir.Expression {
        if (depth >= 64) return Error.UnsupportedPolicyQuery;
        return switch (expr) {
            .and_, .or_ => |terms| blk: {
                const scoped = try self.arena.alloc(ndc_ir.Expression, terms.len);
                for (terms, scoped) |term, *out| out.* = try self.predicate(grant, term, depth + 1);
                break :blk if (expr == .and_) .{ .and_ = scoped } else .{ .or_ = scoped };
            },
            .not_ => |term| blk: {
                const child = try self.arena.create(ndc_ir.Expression);
                child.* = try self.predicate(grant, term.*, depth + 1);
                break :blk .{ .not_ = child };
            },
            // Only this file makes one, of what it has already scoped.
            .ruled => Error.UnsupportedPolicyQuery,
            .binary_op => |term| blk: {
                try requireTarget(grant, term.column);
                break :blk expr;
            },
            .unary_op => |term| blk: {
                try requireTarget(grant, term.column);
                break :blk expr;
            },
            .exists => |exists| blk: {
                const name = switch (exists.in_collection) {
                    .related => |rel| rel.relationship,
                    .unrelated => return Error.UnsupportedPolicyQuery,
                };
                const target = try self.relationshipTarget(grant, name);
                var scoped = try self.scanPredicate(target, if (exists.predicate) |value| value.* else null, depth + 1);
                if (target.limit == 0) scoped = .{ .or_ = &.{} };
                const child = if (scoped) |value| inner: {
                    const ptr = try self.arena.create(ndc_ir.Expression);
                    ptr.* = value;
                    break :inner ptr;
                } else null;
                break :blk .{ .exists = .{ .in_collection = exists.in_collection, .predicate = child } };
            },
            // Only the caller's own rows of the target are aggregated. As in
            // v2, its row limit does not cap what is counted.
            .aggregate => |aggregate| blk: {
                const target = try self.relationshipTarget(grant, aggregate.relationship);
                if (!target.allow_aggregates) return Error.AggregateDenied;
                for (aggregate.columns) |column| try requireColumn(target, column);
                var scoped = aggregate;
                const filter = try self.scanPredicate(target, if (aggregate.filter) |value| value.* else null, depth + 1);
                scoped.filter = if (filter) |value| inner: {
                    const ptr = try self.arena.create(ndc_ir.Expression);
                    ptr.* = value;
                    break :inner ptr;
                } else null;
                break :blk .{ .aggregate = scoped };
            },
        };
    }
};

fn requireColumn(grant: Grant, name: []const u8) Error!void {
    for (grant.columns) |column| {
        if (std.mem.eql(u8, column, name)) return;
    }
    return Error.ColumnDenied;
}

fn requireTarget(grant: Grant, target: ndc_ir.ComparisonTarget) Error!void {
    if (target.path.len != 0) return Error.UnsupportedPolicyQuery;
    try requireColumn(grant, target.name);
}

pub fn validateCallerPredicate(grant: Grant, predicate: ndc_ir.Expression) Error!void {
    return validatePredicate(grant, predicate, 0);
}

fn validatePredicate(grant: Grant, predicate: ndc_ir.Expression, depth: usize) Error!void {
    if (depth >= 64) return Error.UnsupportedPolicyQuery;
    switch (predicate) {
        .and_, .or_ => |terms| for (terms) |term| {
            try validatePredicate(grant, term, depth + 1);
        },
        .not_ => |term| try validatePredicate(grant, term.*, depth + 1),
        .binary_op => |term| try requireTarget(grant, term.column),
        .unary_op => |term| try requireTarget(grant, term.column),
        .exists, .aggregate, .ruled => return Error.UnsupportedPolicyQuery,
    }
}

pub fn ownerCondition(
    object: schema.ObjectType,
    column: []const u8,
    claim: []const u8,
    claims: *const std.json.ObjectMap,
) Error!ndc_ir.Expression {
    return ownerConditionForSession(object, column, claim, .{ .values = claims });
}

pub fn ownerConditionForSession(
    object: schema.ObjectType,
    column: []const u8,
    claim: []const u8,
    session: SessionClaims,
) Error!ndc_ir.Expression {
    const field = object.fields.get(column) orelse return Error.InvalidGrant;
    if (field.array) return Error.InvalidGrant;
    return equality(column, try session.scalarValue(field.scalar_type, claim));
}

pub fn validateRowFilter(object: schema.ObjectType, filter: schema.metadata.FixedRowFilter) Error!void {
    for (filter.map.keys(), filter.map.values()) |column, value| {
        const field = object.fields.get(column) orelse return Error.InvalidGrant;
        if (value != .null and (field.array or !validOwnerValue(field.scalar_type, value))) return Error.InvalidGrant;
    }
}

/// Applies configured conditions to the physical row, including columns
/// hidden from the role's public schema.
pub fn rowCondition(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    object: schema.ObjectType,
    grant: Grant,
    session: SessionClaims,
    caller: ?ndc_ir.Expression,
) Error!?ndc_ir.Expression {
    const owner = if (grant.owner) |constraint|
        try ownerConditionForSession(object, constraint.column, constraint.claim, session)
    else
        null;
    return grantConditionWithOwner(arena, model, object, grant, session, owner, caller);
}

pub fn grantConditionWithOwner(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    object: schema.ObjectType,
    grant: Grant,
    session: SessionClaims,
    owner: ?ndc_ir.Expression,
    caller: ?ndc_ir.Expression,
) Error!?ndc_ir.Expression {
    const target: PolicyTarget = .{ .model = model, .collection = grant.collection, .object = object };
    const fixed = try target.within(arena, try combineRowFilter(arena, object, grant.row_filter, owner, caller), .{ .session = session });
    const raw = grant.predicate orelse return fixed;
    const configured = try compilePredicate(arena, target, raw, .{ .session = session }, 0);
    return combineRowFilter(arena, object, .{}, configured, fixed);
}

/// Whose rows of `collection` the caller may reach at all. Null where tenants
/// do not share it.
pub fn tenantCondition(
    model: *const schema.SchemaModel,
    collection: []const u8,
    object: schema.ObjectType,
    session: SessionClaims,
) Error!?ndc_ir.Expression {
    const column = (model.collections.get(collection) orelse return Error.InvalidGrant).tenant orelse return null;
    return try ownerConditionForSession(object, column, schema.tenant_claim, session);
}

const ClaimBindings = union(enum) {
    validate: *std.StringHashMapUnmanaged(void),
    session: SessionClaims,
};

/// A grant's extra condition on written rows, bound to the caller.
pub fn writeCondition(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    collection: []const u8,
    object: schema.ObjectType,
    raw: std.json.Value,
    session: SessionClaims,
) Error!ndc_ir.Expression {
    const target: PolicyTarget = .{ .model = model, .collection = collection, .object = object };
    const bindings: ClaimBindings = .{ .session = session };
    return (try target.within(arena, try compilePredicate(arena, target, raw, bindings, 0), bindings)).?;
}

pub fn validateGrantPredicate(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    object: schema.ObjectType,
    grant: Grant,
    claims: *std.StringHashMapUnmanaged(void),
) Error!void {
    for ([_]?std.json.Value{ grant.predicate, grant.insert_predicate, grant.update_predicate, grant.insert_scope, grant.update_filter, grant.delete_filter }) |configured| {
        if (configured) |predicate|
            _ = try compilePredicate(arena, .{ .model = model, .collection = grant.collection, .object = object }, predicate, .{ .validate = claims }, 0);
    }
}

const PolicyTarget = struct {
    model: *const schema.SchemaModel,
    collection: []const u8,
    object: schema.ObjectType,

    fn relationship(self: PolicyTarget, name: []const u8) Error!PolicyTarget {
        const relationships = self.model.relationships.get(self.collection) orelse return Error.InvalidGrant;
        const rel = relationships.get(name) orelse return Error.InvalidGrant;
        if (rel.column_mapping.count() == 0) return Error.InvalidGrant;
        const target = self.model.collections.get(rel.target_collection) orelse return Error.InvalidGrant;
        const object = self.model.object_types.get(target.object_type) orelse return Error.InvalidGrant;
        return .{ .model = self.model, .collection = rel.target_collection, .object = object };
    }

    /// `condition` over the caller's tenant's rows only. Every table a rule
    /// looks into is entered through here, so none sees another tenant's.
    fn within(self: PolicyTarget, arena: std.mem.Allocator, condition: ?ndc_ir.Expression, bindings: ClaimBindings) Error!?ndc_ir.Expression {
        const session = switch (bindings) {
            .session => |session| session,
            .validate => return condition,
        };
        const own = try tenantCondition(self.model, self.collection, self.object, session) orelse return condition;
        const given = condition orelse return own;
        return try ruled(arena, own, given);
    }
};

fn compilePredicate(
    arena: std.mem.Allocator,
    target: PolicyTarget,
    raw: std.json.Value,
    bindings: ClaimBindings,
    depth: usize,
) Error!ndc_ir.Expression {
    if (depth >= 32 or raw != .object) return Error.InvalidGrant;
    const terms = try arena.alloc(ndc_ir.Expression, raw.object.count());
    for (raw.object.keys(), raw.object.values(), terms) |key, value, *term| {
        if (std.mem.eql(u8, key, "_and") or std.mem.eql(u8, key, "_or")) {
            if (value != .array) return Error.InvalidGrant;
            const children = try arena.alloc(ndc_ir.Expression, value.array.items.len);
            for (value.array.items, children) |child, *out| {
                out.* = try compilePredicate(arena, target, child, bindings, depth + 1);
            }
            term.* = if (std.mem.eql(u8, key, "_and")) .{ .and_ = children } else .{ .or_ = children };
        } else if (std.mem.eql(u8, key, "_not")) {
            const child = try arena.create(ndc_ir.Expression);
            child.* = try compilePredicate(arena, target, value, bindings, depth + 1);
            term.* = .{ .not_ = child };
        } else if (std.mem.eql(u8, key, "_exists")) {
            // A row of another collection, whether or not the role can read it.
            if (value != .object or value.object.count() != 2) return Error.InvalidGrant;
            const name = value.object.get("_table") orelse return Error.InvalidGrant;
            const where = value.object.get("_where") orelse return Error.InvalidGrant;
            if (name != .string or where != .object) return Error.InvalidGrant;
            const collection = target.model.collections.get(name.string) orelse return Error.InvalidGrant;
            const object = target.model.object_types.get(collection.object_type) orelse return Error.InvalidGrant;
            const looked_into: PolicyTarget = .{ .model = target.model, .collection = name.string, .object = object };
            const condition = if (where.object.count() != 0) try compilePredicate(arena, looked_into, where, bindings, depth + 1) else null;
            var child: ?*ndc_ir.Expression = null;
            if (try looked_into.within(arena, condition, bindings)) |bounded| {
                child = try arena.create(ndc_ir.Expression);
                child.?.* = bounded;
            }
            term.* = .{ .exists = .{ .in_collection = .{ .unrelated = .{ .collection = name.string } }, .predicate = child } };
        } else if (target.object.fields.get(key)) |field| {
            if (value != .object or value.object.count() == 0) return Error.InvalidGrant;
            // Permission filters over arrays test only for null.
            if (field.array) for (value.object.keys()) |operator| {
                if (!std.mem.eql(u8, operator, "_is_null")) return Error.InvalidGrant;
            };
            const comparisons = try arena.alloc(ndc_ir.Expression, value.object.count());
            for (value.object.keys(), value.object.values(), comparisons) |operator, operand, *comparison| {
                comparison.* = try compilePolicyComparison(arena, key, field.scalar_type, operator, operand, bindings);
            }
            term.* = if (comparisons.len == 1) comparisons[0] else .{ .and_ = comparisons };
        } else {
            const related = try target.relationship(key);
            const child = try arena.create(ndc_ir.Expression);
            child.* = (try related.within(arena, try compilePredicate(arena, related, value, bindings, depth + 1), bindings)).?;
            term.* = .{ .exists = .{ .in_collection = .{ .related = .{ .relationship = key } }, .predicate = child } };
        }
    }
    return if (terms.len == 1) terms[0] else .{ .and_ = terms };
}

fn compilePolicyComparison(
    arena: std.mem.Allocator,
    column: []const u8,
    scalar: []const u8,
    operator: []const u8,
    operand: std.json.Value,
    bindings: ClaimBindings,
) Error!ndc_ir.Expression {
    if (std.mem.eql(u8, operator, "_is_null")) {
        if (operand != .bool) return Error.InvalidGrant;
        const condition: ndc_ir.Expression = .{ .unary_op = .{ .column = .{ .name = column }, .operator = .is_null } };
        if (operand.bool) return condition;
        const boxed = try arena.create(ndc_ir.Expression);
        boxed.* = condition;
        return .{ .not_ = boxed };
    }
    const op = ndc_ir.binaryOperatorFromName(operator) orelse return Error.InvalidGrant;
    const value: std.json.Value = switch (op) {
        .eq, .neq, .gt, .gte, .lt, .lte => try bindPolicyOperand(arena, scalar, operand, bindings),
        .in, .nin => blk: {
            if (!supportsSessionScalar(scalar)) return Error.InvalidGrant;
            if (operand == .object) break :blk try bindPolicyClaim(arena, scalar, operand, bindings, true);
            if (operand != .array) return Error.InvalidGrant;
            var values = try std.json.Array.initCapacity(arena, operand.array.items.len);
            for (operand.array.items) |item| {
                values.appendAssumeCapacity(try bindPolicyOperand(arena, scalar, item, bindings));
            }
            break :blk .{ .array = values };
        },
        else => return Error.InvalidGrant,
    };
    return .{ .binary_op = .{ .column = .{ .name = column }, .operator = op, .value = .{ .scalar = value } } };
}

fn bindPolicyOperand(
    arena: std.mem.Allocator,
    scalar: []const u8,
    operand: std.json.Value,
    bindings: ClaimBindings,
) Error!std.json.Value {
    if (operand != .object) {
        if (!validOwnerValue(scalar, operand)) return Error.InvalidGrant;
        return operand;
    }
    return bindPolicyClaim(arena, scalar, operand, bindings, false);
}

fn bindPolicyClaim(
    arena: std.mem.Allocator,
    scalar: []const u8,
    operand: std.json.Value,
    bindings: ClaimBindings,
    list: bool,
) Error!std.json.Value {
    if (operand.object.count() != 1) return Error.InvalidGrant;
    const claim = operand.object.get("session") orelse return Error.InvalidGrant;
    if (claim != .string or !schema.metadata.validSessionClaimName(claim.string) or
        !supportsSessionScalar(scalar)) return Error.InvalidGrant;
    return switch (bindings) {
        .session => |session| if (list)
            try session.listValue(arena, scalar, claim.string)
        else
            try session.scalarValue(scalar, claim.string),
        .validate => |claims| blk: {
            try claims.put(arena, claim.string, {});
            break :blk .null;
        },
    };
}

pub fn combineRowFilter(
    arena: std.mem.Allocator,
    object: schema.ObjectType,
    filter: schema.metadata.FixedRowFilter,
    owner: ?ndc_ir.Expression,
    caller: ?ndc_ir.Expression,
) Error!?ndc_ir.Expression {
    try validateRowFilter(object, filter);

    var terms: std.ArrayListUnmanaged(ndc_ir.Expression) = .empty;
    const count = filter.map.count() + @as(usize, @intFromBool(owner != null)) + @as(usize, @intFromBool(caller != null));
    if (count == 0) return null;
    if (filter.map.count() == 0 and count == 1) return owner orelse caller;
    try terms.ensureTotalCapacity(arena, count);
    if (owner) |term| terms.appendAssumeCapacity(term);
    for (filter.map.keys(), filter.map.values()) |column, value| {
        terms.appendAssumeCapacity(if (value == .null)
            .{ .unary_op = .{ .column = .{ .name = column }, .operator = .is_null } }
        else
            equality(column, value));
    }
    const rule: ndc_ir.Expression = if (terms.items.len == 1) terms.items[0] else .{ .and_ = terms.items };
    return if (caller) |asked| try ruled(arena, rule, asked) else rule;
}

/// Rows that `rule` admits and `asked` keeps.
pub fn ruled(arena: std.mem.Allocator, rule: ndc_ir.Expression, asked: ndc_ir.Expression) std.mem.Allocator.Error!ndc_ir.Expression {
    const both = try arena.alloc(ndc_ir.Expression, 2);
    both[0] = rule;
    both[1] = asked;
    return .{ .ruled = .{ .rule = &both[0], .asked = &both[1] } };
}

fn equality(column: []const u8, value: std.json.Value) ndc_ir.Expression {
    return .{ .binary_op = .{
        .column = .{ .name = column },
        .operator = .eq,
        .value = .{ .scalar = value },
    } };
}

pub fn supportsSessionScalar(scalar: []const u8) bool {
    return schema.isIntegerScalar(scalar) or schema.isTextScalar(scalar) or
        std.mem.eql(u8, scalar, "uuid") or std.mem.eql(u8, scalar, "Boolean") or schema.isEnumScalar(scalar);
}

fn validOwnerValue(scalar: []const u8, value: std.json.Value) bool {
    return switch (value) {
        // PostgreSQL refuses a label the enum does not have.
        // PostgreSQL refuses text its type cannot read.
        .string => |text| if (std.mem.eql(u8, scalar, "uuid"))
            schema.isUuid(text)
        else
            !schema.isNumberScalar(scalar) and !std.mem.eql(u8, scalar, "Boolean") and !schema.isJsonScalar(scalar),
        .integer => |number| if (std.mem.eql(u8, scalar, "Int"))
            std.math.cast(i32, number) != null
        else if (std.mem.eql(u8, scalar, "smallint"))
            std.math.cast(i16, number) != null
        else
            std.mem.eql(u8, scalar, "bigint"),
        .bool => std.mem.eql(u8, scalar, "Boolean"),
        else => false,
    };
}

pub fn run(
    allocator: std.mem.Allocator,
    connection: *pg_wire.Connection,
    input: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
    grant: Grant,
    claims: *const std.json.ObjectMap,
) (Error || executor.Error)!std.json.Parsed(std.json.Value) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scoped = try apply(arena.allocator(), input, schema_model, grant, claims);
    return executor.run(allocator, connection, &scoped, schema_model);
}

test "what is measured from a column needs the column, wherever it is asked for" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var model: schema.SchemaModel = .{};
    var object: schema.ObjectType = .{};
    try object.fields.put(a, "id", .{ .scalar_type = "Int", .nullable = false });
    try object.fields.put(a, "loc", .{ .scalar_type = "geometry", .nullable = true });
    try model.object_types.put(a, "place", object);
    try model.collections.put(a, "place", .{ .db_schema = "public", .db_table = "place", .object_type = "place" });
    const measured: ndc_ir.Measured = .{ .name = "loc_distance", .value = .null };
    const claims: SessionClaims = .{ .values = &.empty };

    var shown: ndc_ir.Query = .{ .collection = "place" };
    try shown.fields.put(a, "d", .{ .column = .{ .column = "loc", .measured = measured } });
    var sorted: ndc_ir.Query = .{ .collection = "place" };
    var order = [_]ndc_ir.OrderByElement{.{ .target = .{ .name = "loc", .measured = measured }, .direction = .asc }};
    sorted.order_by = &order;
    var filtered: ndc_ir.Query = .{ .collection = "place" };
    filtered.predicate = .{ .unary_op = .{ .column = .{ .name = "loc", .measured = measured }, .operator = .holds } };

    for ([_]*const ndc_ir.Query{ &shown, &sorted, &filtered }) |query| {
        for ([_][]const []const u8{ &.{"id"}, &.{ "id", "loc" } }) |columns| {
            var grants: GrantMap = .{};
            try grants.put(a, "place", .{ .collection = "place", .columns = columns, .predicate = .{ .object = .empty } });
            const result = applyRole(a, query, &model, grants, claims);
            if (columns.len == 1) try std.testing.expectError(Error.ColumnDenied, result) else _ = try result;
        }
    }
}
