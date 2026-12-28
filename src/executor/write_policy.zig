//! Holds a write to what its role was granted: the columns it may set, the rows
//! it may reach, what they must satisfy afterwards, and what the server fills in.
const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const grant_mod = @import("grant.zig");
const select_policy = @import("select_policy.zig");
const session = @import("session.zig");

const Allocator = std.mem.Allocator;
const Expression = ndc_ir.Expression;
const Operation = ndc_ir.MutationOperation;
const named = select_policy.named;

pub const Error = select_policy.Error || error{ InsertDenied, InsertColumnDenied, UpdateDenied, UpdateColumnDenied, DeleteDenied };

pub fn apply(
    arena: Allocator,
    operation: Operation,
    model: *const schema.SchemaModel,
    grants: grant_mod.Map,
    claims: session.Claims,
) Error!Operation {
    const procedure = schema.resolveProcedure(model, operation.name) catch return error.SelectDenied;
    const grant = grants.getPtr(procedure.collection) orelse return error.SelectDenied;
    // These are for the rules to say, and nobody before them.
    if (operation.post_check != null or operation.conflict_check != null or operation.conflict_presets.count() != 0) return error.SelectDenied;
    const writer: Writer = .{ .arena = arena, .model = model, .grants = grants, .claims = claims, .view = grant.written };
    const by_pk = procedure.kind == .update_by_pk or procedure.kind == .delete_by_pk;
    const written = try switch (procedure.kind) {
        .insert => writer.insert(operation, grant.insert orelse return error.InsertDenied, grant.update),
        .update_where, .update_by_pk => writer.update(operation, grant.update orelse return error.UpdateDenied, by_pk),
        .delete_where, .delete_by_pk => writer.delete(operation, grant.delete orelse return error.DeleteDenied, by_pk),
        .update_many => error.SelectDenied,
    };
    if (operation.fields) |fields| for (fields.values()) |field| switch (field) {
        .column => |column| if (!column.join_key and !named(grant.written.columns, column.column)) return error.ColumnDenied,
        .relationship, .computed => return error.UnsupportedPolicyQuery,
    };
    return written;
}

const Writer = struct {
    arena: Allocator,
    model: *const schema.SchemaModel,
    grants: grant_mod.Map,
    claims: session.Claims,
    view: grant_mod.View,

    fn insert(self: Writer, operation: Operation, allowed: grant_mod.Insert, updates: ?grant_mod.Update) Error!Operation {
        const conflict = operation.arguments.get("on_conflict");
        if (operation.arguments.count() != 1 + @as(usize, @intFromBool(conflict != null)) or operation.predicate != null) return error.InsertDenied;
        const given = operation.arguments.get("objects") orelse return error.InsertDenied;
        const rows = switch (given) {
            .object => &.{given},
            .array => |list| list.items,
            else => return error.InsertDenied,
        };
        const presets = try self.filled(allowed.presets);
        var records: std.json.Array = try .initCapacity(self.arena, rows.len);
        for (rows) |row| {
            if (row != .object) return error.InsertDenied;
            var record: std.json.ObjectMap = .empty;
            for (row.object.keys(), row.object.values()) |column, value| {
                if (named(allowed.columns, column)) {
                    try record.put(self.arena, column, value);
                } else if (allowed.owner == null or !std.mem.eql(u8, allowed.owner.?, column) or !try self.same(value, presets.get(column).?))
                    return error.InsertColumnDenied;
            }
            for (presets.keys(), presets.values()) |column, value| try record.put(self.arena, column, value);
            records.appendAssumeCapacity(.{ .object = record });
        }

        var out = operation;
        out.arguments = .{};
        try out.arguments.put(self.arena, "objects", .{ .array = records });
        out.post_check = try self.claims.bind(self.arena, allowed.check);
        const options = conflict orelse .null;
        if (conflict != null) try out.arguments.put(self.arena, "on_conflict", options);
        if (options == .null) return if (operation.conflict_predicate == null) out else error.UpdateDenied;
        if (options != .object) return error.UpdateDenied;

        var reached: ?Expression = null;
        const selected = options.object.get("update_columns") orelse .null;
        const columns = switch (selected) {
            .array => |list| list.items,
            .string => &.{selected},
            .null => &.{},
            else => return error.UpdateDenied,
        };
        // Ignoring the conflict updates nothing, so needs no permission to update.
        if (columns.len != 0) {
            const permitted = updates orelse return error.UpdateDenied;
            for (columns) |column| if (column != .string or !named(permitted.columns, column.string)) return error.UpdateColumnDenied;
            out.conflict_presets = try self.filled(permitted.presets);
            reached = try self.claims.bind(self.arena, permitted.rows);
            if (try self.claims.bind(self.arena, allowed.conflict_check)) |check| {
                out.conflict_check = check;
                out.post_check = out.post_check orelse .{ .and_ = &.{} };
            }
        }
        if (options.object.get("where")) |filter| if (filter != .null and (filter != .object or operation.conflict_predicate == null)) return error.UpdateDenied;
        const asked = if (operation.conflict_predicate) |filter| try self.scoped(filter) else null;
        out.conflict_predicate = try ndc_ir.ruled(self.arena, reached, asked);
        return out;
    }

    fn update(self: Writer, operation: Operation, allowed: grant_mod.Update, by_pk: bool) Error!Operation {
        var assigns = false;
        for (std.enums.values(ndc_ir.UpdateOperator)) |operator| {
            const values = operation.updateValues(operator) catch return error.UpdateDenied;
            assigns = assigns or values.count() != 0;
            for (values.keys()) |column| if (!named(allowed.columns, column)) return error.UpdateColumnDenied;
        }
        if (!assigns) return error.UpdateDenied;
        var out = operation;
        out.predicate = try self.reaching(operation, allowed.rows, by_pk);
        out.post_check = try self.claims.bind(self.arena, allowed.check);
        const presets = try self.filled(allowed.presets);
        if (presets.count() != 0) {
            var assignments = try (operation.updateValues(._set) catch return error.UpdateDenied).clone(self.arena);
            for (presets.keys(), presets.values()) |column, value| try assignments.put(self.arena, column, value);
            out.arguments = try operation.arguments.clone(self.arena);
            try out.arguments.put(self.arena, "_set", .{ .object = assignments });
        }
        return out;
    }

    fn delete(self: Writer, operation: Operation, allowed: grant_mod.Delete, by_pk: bool) Error!Operation {
        var out = operation;
        out.predicate = try self.reaching(operation, allowed.rows, by_pk);
        return out;
    }

    /// Of the rows that `operation` asks for, those the role may write.
    fn reaching(self: Writer, operation: Operation, rule: ?Expression, by_pk: bool) Error!?Expression {
        if (by_pk == (operation.predicate != null) or operation.conflict_predicate != null) return error.SelectDenied;
        const rows = try self.claims.bind(self.arena, rule);
        if (operation.predicate) |filter| return ndc_ir.ruled(self.arena, rows, try self.scoped(filter));
        const collection = self.model.collections.get(self.view.collection) orelse return error.SelectDenied;
        for (collection.primary_key) |column| if (!named(self.view.columns, column)) return error.ColumnDenied;
        return rows;
    }

    fn scoped(self: Writer, filter: Expression) Error!Expression {
        return select_policy.applyFilter(self.arena, filter, self.model, self.grants, self.claims, self.view);
    }

    fn filled(self: Writer, presets: []const grant_mod.Preset) Error!std.json.ObjectMap {
        var out: std.json.ObjectMap = .empty;
        for (presets) |preset| try out.put(self.arena, preset.column, switch (preset.value) {
            .scalar => |value| value,
            .session => |held| try self.claims.fill(self.arena, held),
            .variable, .column => return error.UnsupportedPolicyQuery,
        });
        return out;
    }

    /// Whether the caller states an owner that the server would put in anyway.
    fn same(self: Writer, given: std.json.Value, own: std.json.Value) Error!bool {
        const stated = try session.textOf(self.arena, given);
        const held = try session.textOf(self.arena, own);
        return if (schema.isUuid(held)) std.ascii.eqlIgnoreCase(stated, held) else std.mem.eql(u8, stated, held);
    }
};
