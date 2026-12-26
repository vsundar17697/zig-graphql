//! Authorize scoped writes and bind ownership independently of the request producer.
const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const select_policy = @import("select_policy.zig");

pub const Error = select_policy.Error || error{ InsertDenied, InsertColumnDenied, UpdateDenied, UpdateColumnDenied, DeleteDenied };

const Scope = struct {
    grants: ?select_policy.GrantMap = null,
    claims: select_policy.SessionClaims,

    fn callerPredicate(self: Scope, arena: std.mem.Allocator, model: *const schema.SchemaModel, grant: schema.metadata.SelectGrant, predicate: ndc_ir.Expression) Error!ndc_ir.Expression {
        if (self.grants) |grants| return select_policy.scopeCallerPredicate(arena, model, grants, self.claims, grant, predicate);
        try select_policy.validateCallerPredicate(grant, predicate);
        return predicate;
    }
};

/// Authorizes a write using the role's source and relationship-target grants.
pub fn applyForRole(
    arena: std.mem.Allocator,
    operation: ndc_ir.MutationOperation,
    model: *const schema.SchemaModel,
    grants: select_policy.GrantMap,
    claims: select_policy.SessionClaims,
) Error!ndc_ir.MutationOperation {
    const procedure = schema.resolveProcedure(model, operation.name) catch return error.SelectDenied;
    const grant = grants.get(procedure.collection) orelse return error.SelectDenied;
    const scope: Scope = .{ .grants = grants, .claims = claims };
    return if (procedure.kind == .insert)
        applyInsert(arena, operation, model, grant, scope)
    else
        applyUpdateOrDelete(arena, operation, model, grant, scope);
}

pub fn apply(
    arena: std.mem.Allocator,
    operation: ndc_ir.MutationOperation,
    model: *const schema.SchemaModel,
    grant: schema.metadata.SelectGrant,
    claims: *const std.json.ObjectMap,
) Error!ndc_ir.MutationOperation {
    return applyInsert(arena, operation, model, grant, .{ .claims = .{ .values = claims } });
}

const Presets = struct {
    literals: schema.metadata.FixedRowFilter,
    session: std.json.ArrayHashMap([]const u8),
    writable: ?[]const []const u8,

    fn insert(grant: schema.metadata.SelectGrant) Presets {
        return .{ .literals = grant.insert_presets, .session = grant.insert_session_presets, .writable = grant.insert_columns };
    }

    fn update(grant: schema.metadata.SelectGrant) Presets {
        return .{ .literals = grant.update_presets, .session = grant.update_session_presets, .writable = grant.update_columns };
    }

    fn validate(self: Presets, object: schema.ObjectType, owner: ?[]const u8) Error!void {
        if (self.literals.map.count() == 0 and self.session.map.count() == 0) return;
        const writable = self.writable orelse return error.InvalidGrant;

        try select_policy.validateRowFilter(object, self.literals);
        for (self.literals.map.keys(), self.literals.map.values()) |name, value| {
            const column = try presetColumn(object, writable, owner, name);
            if (value == .null and !column.nullable) return error.InvalidGrant;
        }
        for (self.session.map.keys(), self.session.map.values()) |name, claim| {
            const column = try presetColumn(object, writable, owner, name);
            if (self.literals.map.contains(name) or !schema.metadata.validSessionClaimName(claim) or
                column.array or !select_policy.supportsSessionScalar(column.scalar_type)) return error.InvalidGrant;
        }
    }

    fn bind(self: Presets, arena: std.mem.Allocator, object: schema.ObjectType, owner: ?[]const u8, claims: select_policy.SessionClaims) Error!std.json.ObjectMap {
        try self.validate(object, owner);
        var values = try self.literals.map.clone(arena);
        for (self.session.map.keys(), self.session.map.values()) |column, claim| {
            const field = object.fields.get(column).?;
            try values.put(arena, column, try claims.scalarValue(field.scalar_type, claim));
        }
        return values;
    }
};

pub fn validatePresets(object: schema.ObjectType, grant: schema.metadata.SelectGrant) Error!void {
    const owner = if (grant.owner) |value| value.column else null;
    try Presets.insert(grant).validate(object, owner);
    try Presets.update(grant).validate(object, owner);
}

fn presetColumn(object: schema.ObjectType, writable: []const []const u8, owner: ?[]const u8, name: []const u8) Error!schema.ObjectField {
    const column = object.fields.get(name) orelse return error.InvalidGrant;
    if (column.is_generated or isOwnerColumn(owner, name) or contains(writable, name))
        return error.InvalidGrant;
    return column;
}

pub fn validateWriteScope(grant: schema.metadata.SelectGrant) Error!void {
    const reads = grant.owner != null or grant.predicate != null or grant.row_filter.map.count() != 0;
    if (grant.update_columns != null and !reads and grant.update_filter == null) return error.InvalidGrant;
    if (grant.allow_delete and !reads and grant.delete_filter == null) return error.InvalidGrant;
    if (grant.insert_columns != null and !reads and grant.insert_scope == null and grant.insert_check.map.count() == 0)
        return error.InvalidGrant;
    // An owner column scopes every operation alike.
    if (grant.owner != null and (grant.insert_scope != null or grant.update_filter != null or grant.delete_filter != null))
        return error.InvalidGrant;
    if (grant.allow_explicit_owner and (grant.owner == null or grant.insert_columns == null))
        return error.InvalidGrant;
}

fn isOwnerColumn(owner: ?[]const u8, name: []const u8) bool {
    return if (owner) |column| std.mem.eql(u8, name, column) else false;
}

fn applyInsert(
    arena: std.mem.Allocator,
    operation: ndc_ir.MutationOperation,
    model: *const schema.SchemaModel,
    grant: schema.metadata.SelectGrant,
    scope: Scope,
) Error!ndc_ir.MutationOperation {
    const writable = grant.insert_columns orelse return error.InsertDenied;
    try validateWriteScope(grant);
    const owner_column = if (grant.owner) |owner| owner.column else null;
    const procedure = schema.resolveProcedure(model, operation.name) catch return error.InsertDenied;
    const conflict = operation.arguments.get("on_conflict");
    if (procedure.kind != .insert or !std.mem.eql(u8, procedure.collection, grant.collection) or
        operation.arguments.count() != @as(usize, if (conflict == null) 1 else 2) or operation.predicate != null or
        operation.post_check != null or operation.conflict_check != null or operation.conflict_presets.count() != 0)
        return error.InsertDenied;

    const collection = model.collections.get(grant.collection) orelse return error.InvalidGrant;
    const object = model.object_types.get(collection.object_type) orelse return error.InvalidGrant;
    for (writable) |name| {
        const column = object.fields.get(name) orelse return error.InvalidGrant;
        if (column.is_generated or isOwnerColumn(owner_column, name)) return error.InvalidGrant;
    }
    try validateReturning(operation, object, grant);

    const check = if (grant.owner) |owner|
        try select_policy.ownerConditionForSession(object, owner.column, owner.claim, scope.claims)
    else
        null;
    const policy = try select_policy.grantConditionWithOwner(arena, model, object, grant, scope.claims, check, null);
    const uuid_owner = if (owner_column) |name|
        std.mem.eql(u8, object.fields.get(name).?.scalar_type, "uuid")
    else
        false;
    const value = operation.arguments.get("objects") orelse return error.InsertDenied;
    const single = [_]std.json.Value{value};
    const rows = switch (value) {
        .object => &single,
        .array => |list| list.items,
        else => return error.InsertDenied,
    };
    const presets = try Presets.insert(grant).bind(arena, object, owner_column, scope.claims);
    const tenant = try select_policy.tenantCondition(model, grant.collection, object, scope.claims);
    var authorized_rows = try std.json.Array.initCapacity(arena, rows.len);
    for (rows) |row| {
        if (row != .object) return error.InsertDenied;
        var record: std.json.ObjectMap = .empty;
        for (row.object.keys(), row.object.values()) |column, cell| {
            if (isOwnerColumn(owner_column, column)) {
                if (!grant.allow_explicit_owner or !matchesOwner(cell, check.?.binary_op.value.scalar, uuid_owner))
                    return error.InsertColumnDenied;
                continue;
            }
            if (!contains(writable, column) or isOwnerColumn(collection.tenant, column)) return error.InsertColumnDenied;
            try record.put(arena, column, cell);
        }
        for (presets.keys(), presets.values()) |column, cell| {
            try record.put(arena, column, cell);
        }
        if (check) |bound| try record.put(arena, owner_column.?, bound.binary_op.value.scalar);
        if (tenant) |bound| try record.put(arena, collection.tenant.?, bound.binary_op.value.scalar);
        try authorized_rows.append(.{ .object = record });
    }

    var authorized = operation;
    authorized.arguments = .{};
    try authorized.arguments.put(arena, "objects", .{ .array = authorized_rows });
    const inserted = if (grant.insert_scope) |raw|
        try select_policy.writeCondition(arena, model, grant.collection, object, raw, scope.claims)
    else
        policy;
    var post_check = (try select_policy.combineRowFilter(arena, object, grant.insert_check, inserted, null)).?;
    if (grant.insert_predicate) |raw|
        post_check = try intersect(arena, post_check, try select_policy.writeCondition(arena, model, grant.collection, object, raw, scope.claims));
    if (conflict) |options| {
        try authorized.arguments.put(arena, "on_conflict", options);
        if (options != .null) {
            if (try validateConflict(options, object, grant, collection.tenant)) {
                authorized.conflict_presets = try Presets.update(grant).bind(arena, object, owner_column, scope.claims);
                if (grant.update_check.map.count() != 0 or grant.update_predicate != null) {
                    // An updated row answers to the update's checks alone.
                    authorized.conflict_check = (try updatedCheck(arena, model, object, grant, policy, scope.claims)) orelse
                        .{ .and_ = &.{} };
                } else if (grant.update_filter == null and grant.insert_scope != null) {
                    // With no check of its own it answers to the insert's, and
                    // stays among the rows read.
                    if (policy) |read| authorized.conflict_check = try intersect(arena, post_check, read);
                }
            }
            if (options.object.get("where")) |filter| {
                if (filter != .null and (filter != .object or operation.conflict_predicate == null))
                    return error.UpdateDenied;
            }
            const updatable = if (grant.update_filter) |raw|
                try select_policy.writeCondition(arena, model, grant.collection, object, raw, scope.claims)
            else
                policy;
            authorized.conflict_predicate = if (operation.conflict_predicate) |predicate| blk: {
                const caller = try scope.callerPredicate(arena, model, grant, predicate);
                break :blk if (updatable) |bound| try select_policy.ruled(arena, bound, caller) else caller;
            } else updatable;
        }
    }
    if (authorized.conflict_predicate != null and (conflict == null or conflict.? == .null))
        return error.UpdateDenied;
    authorized.post_check = post_check;
    return authorized;
}

fn matchesOwner(value: std.json.Value, expected: std.json.Value, uuid: bool) bool {
    return switch (expected) {
        .string => |text| value == .string and (if (uuid) std.ascii.eqlIgnoreCase(value.string, text) else std.mem.eql(u8, value.string, text)),
        .integer => |integer| value == .integer and value.integer == integer,
        .bool => |boolean| value == .bool and value.bool == boolean,
        else => false,
    };
}

fn validateConflict(options: std.json.Value, object: schema.ObjectType, grant: schema.metadata.SelectGrant, tenant: ?[]const u8) Error!bool {
    if (options != .object) return error.UpdateDenied;
    const selected = options.object.get("update_columns") orelse return false;
    const single = [_]std.json.Value{selected};
    const columns = switch (selected) {
        .string => &single,
        .array => |list| list.items,
        else => return error.UpdateDenied,
    };
    // Ignoring the conflict updates nothing, so needs no permission to update.
    if (columns.len == 0) return false;
    const writable = grant.update_columns orelse return error.UpdateDenied;
    const owner_column = if (grant.owner) |owner| owner.column else null;
    for (columns) |name| {
        if (name != .string) return error.UpdateColumnDenied;
        const column = object.fields.get(name.string) orelse return error.UpdateColumnDenied;
        if (column.is_generated or isOwnerColumn(owner_column, name.string) or isOwnerColumn(tenant, name.string) or !contains(writable, name.string))
            return error.UpdateColumnDenied;
    }
    return true;
}

fn intersect(arena: std.mem.Allocator, policy: ndc_ir.Expression, caller: ndc_ir.Expression) Error!ndc_ir.Expression {
    const terms = try arena.alloc(ndc_ir.Expression, 2);
    terms[0] = policy;
    terms[1] = caller;
    return .{ .and_ = terms };
}

/// For filtered and primary-key writes, bind ownership to the target rows and the
/// resulting update. The caller's filter is validated before adding columns
/// used internally by policy.
pub fn applyFiltered(
    arena: std.mem.Allocator,
    operation: ndc_ir.MutationOperation,
    model: *const schema.SchemaModel,
    grant: schema.metadata.SelectGrant,
    claims: *const std.json.ObjectMap,
) Error!ndc_ir.MutationOperation {
    return applyUpdateOrDelete(arena, operation, model, grant, .{ .claims = .{ .values = claims } });
}

fn applyUpdateOrDelete(
    arena: std.mem.Allocator,
    operation: ndc_ir.MutationOperation,
    model: *const schema.SchemaModel,
    grant: schema.metadata.SelectGrant,
    scope: Scope,
) Error!ndc_ir.MutationOperation {
    const procedure = schema.resolveProcedure(model, operation.name) catch return error.SelectDenied;
    if (!std.mem.eql(u8, procedure.collection, grant.collection) or
        operation.conflict_predicate != null or operation.post_check != null or operation.conflict_check != null or
        operation.conflict_presets.count() != 0)
        return error.SelectDenied;
    try validateWriteScope(grant);
    const by_pk = procedure.kind == .update_by_pk or procedure.kind == .delete_by_pk;
    if (by_pk == (operation.predicate != null)) return error.SelectDenied;
    const collection = model.collections.get(grant.collection) orelse return error.InvalidGrant;
    const object = model.object_types.get(collection.object_type) orelse return error.InvalidGrant;
    const owner_column = if (grant.owner) |owner| owner.column else null;

    if (by_pk) {
        for (collection.primary_key) |column| {
            if (!contains(grant.columns, column)) return error.ColumnDenied;
        }
    }

    const is_update = procedure.kind == .update_where or procedure.kind == .update_by_pk;
    switch (procedure.kind) {
        .update_where, .update_by_pk => {
            const writable = grant.update_columns orelse return error.UpdateDenied;
            var has_assignment = false;
            inline for (std.meta.tags(ndc_ir.UpdateOperator)) |operator| {
                const values = operation.updateValues(operator) catch return error.UpdateDenied;
                has_assignment = has_assignment or values.count() != 0;
                for (values.keys()) |name| {
                    const column = object.fields.get(name) orelse return error.UpdateColumnDenied;
                    if (column.is_generated or isOwnerColumn(owner_column, name) or isOwnerColumn(collection.tenant, name) or !contains(writable, name))
                        return error.UpdateColumnDenied;
                }
            }
            if (!has_assignment) return error.UpdateDenied;
        },
        .delete_where, .delete_by_pk => if (!grant.allow_delete) return error.DeleteDenied,
        else => return error.SelectDenied,
    }
    try validateReturning(operation, object, grant);
    const own = if (is_update) grant.update_filter else grant.delete_filter;
    const policy = if (own) |raw|
        try select_policy.writeCondition(arena, model, grant.collection, object, raw, scope.claims)
    else
        (try select_policy.rowCondition(arena, model, object, grant, scope.claims, null)) orelse return error.InvalidGrant;
    var authorized = operation;
    if (operation.predicate) |predicate| {
        const caller = try scope.callerPredicate(arena, model, grant, predicate);
        authorized.predicate = try select_policy.ruled(arena, policy, caller);
    } else {
        // SQL adds the policy predicate alongside every primary-key equality.
        authorized.predicate = policy;
    }
    if (is_update) {
        const presets = try Presets.update(grant).bind(arena, object, owner_column, scope.claims);
        if (presets.count() != 0) {
            authorized.arguments = try operation.arguments.clone(arena);
            const requested = operation.updateValues(._set) catch return error.UpdateDenied;
            var assignments = try requested.clone(arena);
            for (presets.keys(), presets.values()) |column, value| try assignments.put(arena, column, value);
            try authorized.arguments.put(arena, "_set", .{ .object = assignments });
        }
        authorized.post_check = try updatedCheck(arena, model, object, grant, policy, scope.claims);
    }
    return authorized;
}

/// What an updated row must satisfy. Sharing the read scope keeps it there; a
/// filter of the update's own says which rows may change, not what they become.
fn updatedCheck(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    object: schema.ObjectType,
    grant: schema.metadata.SelectGrant,
    read: ?ndc_ir.Expression,
    claims: select_policy.SessionClaims,
) Error!?ndc_ir.Expression {
    // Whatever else an update may do, the row stays its tenant's.
    const kept = if (grant.update_filter == null) read else try select_policy.tenantCondition(model, grant.collection, object, claims);
    const check = try select_policy.combineRowFilter(arena, object, grant.update_check, kept, null);
    const raw = grant.update_predicate orelse return check;
    const condition = try select_policy.writeCondition(arena, model, grant.collection, object, raw, claims);
    return if (check) |bound| try intersect(arena, bound, condition) else condition;
}

fn validateReturning(operation: ndc_ir.MutationOperation, object: schema.ObjectType, grant: schema.metadata.SelectGrant) Error!void {
    if (operation.fields) |fields| for (fields.values()) |field| switch (field) {
        .column => |column| {
            if (!object.fields.contains(column.column) or (!column.join_key and !contains(grant.columns, column.column)))
                return error.ColumnDenied;
        },
        .relationship, .computed => return error.UnsupportedPolicyQuery,
    };
}

fn contains(names: []const []const u8, expected: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, expected)) return true;
    }
    return false;
}
