//! Holds a read to what its role was granted: the tables, columns and rows, and
//! the same again through every relationship it follows.
const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const grant_mod = @import("grant.zig");
const session = @import("session.zig");

const Allocator = std.mem.Allocator;
const Expression = ndc_ir.Expression;
const View = grant_mod.View;

pub const Error = session.Error || error{
    SelectDenied,
    ColumnDenied,
    AggregateDenied,
    UnsupportedPolicyQuery,
};

/// The query with the role's rules in it, in `arena` and borrowing from both.
pub fn apply(
    arena: Allocator,
    input: *const ndc_ir.Query,
    model: *const schema.SchemaModel,
    grants: grant_mod.Map,
    claims: session.Claims,
) Error!ndc_ir.Query {
    const view = (grants.getPtr(input.collection) orelse return Error.SelectDenied).read;
    return authorize(arena, input, model, grants, claims, view);
}

/// `apply` for the selection a mutation returns. The written rows are not
/// filtered again, but what they reach is.
pub fn applyReturning(
    arena: Allocator,
    input: *const ndc_ir.Query,
    model: *const schema.SchemaModel,
    grants: grant_mod.Map,
    claims: session.Claims,
) Error!ndc_ir.Query {
    var view = (grants.getPtr(input.collection) orelse return Error.SelectDenied).read;
    view.rows = null;
    view.limit = null;
    var authorized = try authorize(arena, input, model, grants, claims, view);
    authorized.over_written_rows = true;
    return authorized;
}

fn authorize(arena: Allocator, input: *const ndc_ir.Query, model: *const schema.SchemaModel, grants: grant_mod.Map, claims: session.Claims, view: View) Error!ndc_ir.Query {
    if (view.columns.len == 0) return Error.SelectDenied;
    var reached: Reached = .{};
    if (view.parents.len != 0) try reached.put(arena, view.collection, view);
    const planner: Planner = .{ .arena = arena, .model = model, .grants = grants, .claims = claims, .reached = &reached };
    var authorized = try planner.query(input, view, 0);
    authorized.masks = try planner.masks();
    return authorized;
}

/// A caller's own condition on the rows of a write, held to what `view` shows
/// and to what the role reads through its relationships.
pub fn applyFilter(
    arena: Allocator,
    filter: Expression,
    model: *const schema.SchemaModel,
    grants: grant_mod.Map,
    claims: session.Claims,
    view: View,
) Error!Expression {
    const planner: Planner = .{ .arena = arena, .model = model, .grants = grants, .claims = claims };
    return planner.condition(view, filter, 0);
}

/// The composed tables a read reaches, each of which needs its mask.
const Reached = std.StringArrayHashMapUnmanaged(View);

const Planner = struct {
    arena: Allocator,
    model: *const schema.SchemaModel,
    grants: grant_mod.Map,
    claims: session.Claims,
    /// Null while authorizing a write's filter, which runs unmasked and so
    /// must not reach a composed table.
    reached: ?*Reached = null,

    /// What governs a read of another table.
    fn reading(self: Planner, collection: []const u8) Error!View {
        const view = (self.grants.getPtr(collection) orelse return Error.SelectDenied).read;
        if (view.parents.len != 0) {
            const reached = self.reached orelse return Error.SelectDenied;
            try reached.put(self.arena, collection, view);
        }
        return view;
    }

    /// One mask per composed table: the rows any parent admits, and each column
    /// only on the rows of a parent that grants it.
    fn masks(self: Planner) Error![]const ndc_ir.Mask {
        const found = self.reached.?.values();
        const out = try self.arena.alloc(ndc_ir.Mask, found.len);
        for (found, out) |view, *mask| {
            const collection = self.model.collections.get(view.collection) orelse return Error.SelectDenied;
            const object = self.model.object_types.get(collection.object_type) orelse return Error.SelectDenied;
            const admits = try self.arena.alloc(?Expression, view.parents.len);
            for (view.parents, admits) |parent, *admitted| admitted.* = try self.claims.bind(self.arena, parent.rows);
            var cells: std.ArrayListUnmanaged(ndc_ir.Mask.Cell) = .empty;
            for (view.columns) |column| {
                var granting: std.ArrayListUnmanaged(?Expression) = .empty;
                for (view.parents, admits) |parent, admitted| {
                    if (named(parent.columns, column)) try granting.append(self.arena, admitted);
                }
                // A column every parent grants shows on every admitted row.
                if (granting.items.len == view.parents.len) continue;
                const when = try self.either(granting.items) orelse continue;
                try cells.append(self.arena, .{ .column = column, .when = when });
            }
            mask.* = .{ .collection = view.collection, .filter = try self.either(admits), .cells = cells.items, .columns = object.fields.keys() };
        }
        return out;
    }

    /// Null when one of them admits every row.
    fn either(self: Planner, conditions: []const ?Expression) Error!?Expression {
        const terms = try self.arena.alloc(Expression, conditions.len);
        for (conditions, terms) |admitted, *term| term.* = admitted orelse return null;
        return if (terms.len == 1) terms[0] else .{ .or_ = terms };
    }

    fn query(self: Planner, input: *const ndc_ir.Query, view: View, depth: usize) Error!ndc_ir.Query {
        if (depth >= 64) return Error.UnsupportedPolicyQuery;
        var authorized = input.*;
        authorized.fields = .{};
        authorized.relationships = .{}; // Only the server schema defines joins.
        for (input.fields.keys(), input.fields.values()) |alias, field| {
            const scoped: ndc_ir.Field = switch (field) {
                .column => |projection| blk: {
                    if (!projection.join_key) try requireColumn(view, projection.column);
                    break :blk field;
                },
                .relationship => |rel| blk: {
                    const target = try self.relationshipTarget(view, rel.relationship);
                    if (!std.mem.eql(u8, target.collection, rel.query.collection)) return Error.UnsupportedPolicyQuery;
                    const child = try self.arena.create(ndc_ir.Query);
                    child.* = try self.query(rel.query, target, depth + 1);
                    break :blk .{ .relationship = .{ .relationship = rel.relationship, .query = child } };
                },
                .computed => |computed| blk: {
                    var scoped_computed = computed;
                    if (computed.query) |nested| {
                        const child = try self.arena.create(ndc_ir.Query);
                        child.* = try self.query(nested, try self.reading(nested.collection), depth + 1);
                        scoped_computed.query = child;
                    } else if (!self.computes(view, computed.call)) return Error.ColumnDenied;
                    break :blk .{ .computed = scoped_computed };
                },
            };
            try authorized.fields.put(self.arena, alias, scoped);
        }
        authorized.order_by = try self.orderBy(view, input.order_by);
        for (input.distinct_on) |column| try requireColumn(view, column);
        if ((input.requires_aggregate_permission or input.aggregates.count() != 0) and !view.allow_aggregates) return Error.AggregateDenied;
        for (input.aggregates.values()) |aggregate| switch (aggregate) {
            .star_count => {},
            .column_count => |count| try requireColumn(view, count.column),
            .composite_count => |count| for (count.columns) |column| try requireColumn(view, column),
            .single_column => |item| try requireColumn(view, item.column),
        };

        if (view.limit) |limit| {
            authorized.limit = @min(input.limit orelse limit, limit);
            authorized.aggregate_window = .{ .limit = input.limit };
        }
        authorized.predicate = try self.rows(view, input.predicate, depth);
        return authorized;
    }

    /// Whether the role was granted the computed field that this function is.
    fn computes(self: Planner, view: View, call: ndc_ir.FunctionCall) bool {
        const collection = self.model.collections.get(view.collection) orelse return false;
        for (view.columns) |name| {
            const field = collection.computedField(name) orelse continue;
            if (std.mem.eql(u8, field.db_schema, call.schema) and std.mem.eql(u8, field.db_name, call.name)) return true;
        }
        return false;
    }

    fn orderBy(self: Planner, root: View, input: []const ndc_ir.OrderByElement) Error![]ndc_ir.OrderByElement {
        const orders = try self.arena.dupe(ndc_ir.OrderByElement, input);
        for (orders) |*order| {
            if (order.target.path.len >= 64 or (order.path_predicates.len != 0 and order.path_predicates.len != order.target.path.len) or order.aggregate_limit != null or
                (order.aggregate != null and order.target.path.len == 0)) return Error.UnsupportedPolicyQuery;
            var view = root;
            const filters = try self.arena.alloc(?Expression, order.target.path.len);
            for (order.target.path, filters, 0..) |name, *filter, i| {
                const target = try self.relationshipTarget(view, name);
                const relationship = self.model.relationships.get(view.collection).?.get(name).?;
                const is_aggregate_target = order.aggregate != null and i + 1 == filters.len;
                const expected: ndc_ir.RelationshipType = if (is_aggregate_target) .array else .object;
                if (relationship.relationship_type != expected) return Error.UnsupportedPolicyQuery;
                view = target;
                const asked = if (order.path_predicates.len == 0) null else order.path_predicates[i];
                const scoped = try self.rows(view, asked, 0);
                filter.* = if (view.limit == 0) .{ .or_ = &.{} } else scoped;
            }
            if (order.aggregate != null) {
                if (!view.allow_aggregates) return Error.AggregateDenied;
                order.aggregate_limit = view.limit;
            }
            if (order.aggregate != .count) try requireColumn(view, order.target.name);
            order.path_predicates = filters;
        }
        return orders;
    }

    fn relationshipTarget(self: Planner, view: View, name: []const u8) Error!View {
        if (!named(view.relationships, name)) return Error.UnsupportedPolicyQuery;
        const relationships = self.model.relationships.get(view.collection) orelse return Error.UnsupportedPolicyQuery;
        return self.reading((relationships.get(name) orelse return Error.UnsupportedPolicyQuery).target_collection);
    }

    /// The rows that the caller may see and that `asked` keeps. Null is all.
    fn rows(self: Planner, view: View, asked: ?Expression, depth: usize) Error!?Expression {
        const scoped = if (asked) |given| try self.condition(view, given, depth) else null;
        // A composed role's own are narrowed where they are read: see `masks`.
        return ndc_ir.ruled(self.arena, try self.claims.bind(self.arena, view.rows), scoped);
    }

    fn boxed(self: Planner, expression: ?Expression) Error!?*Expression {
        const child = try self.arena.create(Expression);
        child.* = expression orelse return null;
        return child;
    }

    fn condition(self: Planner, view: View, expr: Expression, depth: usize) Error!Expression {
        if (depth >= 64) return Error.UnsupportedPolicyQuery;
        switch (expr) {
            .and_, .or_ => |terms| {
                const scoped = try self.arena.alloc(Expression, terms.len);
                for (terms, scoped) |term, *out| out.* = try self.condition(view, term, depth + 1);
                return if (expr == .and_) .{ .and_ = scoped } else .{ .or_ = scoped };
            },
            .not_ => |term| return .{ .not_ = (try self.boxed(try self.condition(view, term.*, depth + 1))).? },
            // Only this file makes one, of what it has already scoped.
            .ruled => return Error.UnsupportedPolicyQuery,
            inline .binary_op, .unary_op => |term, tag| {
                if (term.column.path.len != 0) return Error.UnsupportedPolicyQuery;
                // Only a rule names another column, which its role may not read.
                if (tag == .binary_op and term.value == .column) return Error.UnsupportedPolicyQuery;
                try requireColumn(view, term.column.name);
                return expr;
            },
            .exists => |exists| {
                const name = switch (exists.in_collection) {
                    .related => |rel| rel.relationship,
                    .unrelated => return Error.UnsupportedPolicyQuery,
                };
                const target = try self.relationshipTarget(view, name);
                const scoped = try self.rows(target, if (exists.predicate) |given| given.* else null, depth + 1);
                return .{ .exists = .{
                    .in_collection = exists.in_collection,
                    .predicate = try self.boxed(if (target.limit == 0) .{ .or_ = &.{} } else scoped),
                } };
            },
            // Only the caller's own rows of the target are aggregated. As in
            // v2, its row limit does not cap what is counted.
            .aggregate => |aggregate| {
                const target = try self.relationshipTarget(view, aggregate.relationship);
                if (!target.allow_aggregates) return Error.AggregateDenied;
                for (aggregate.columns) |column| try requireColumn(target, column);
                var scoped = aggregate;
                scoped.filter = try self.boxed(try self.rows(target, if (aggregate.filter) |given| given.* else null, depth + 1));
                return .{ .aggregate = scoped };
            },
        }
    }
};

fn requireColumn(view: View, name: []const u8) Error!void {
    if (!named(view.columns, name)) return Error.ColumnDenied;
}

pub fn named(names: []const []const u8, expected: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, expected)) return true;
    }
    return false;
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
    const claims: session.Claims = .{ .headers = .empty };

    var shown: ndc_ir.Query = .{ .collection = "place" };
    try shown.fields.put(a, "d", .{ .column = .{ .column = "loc", .measured = measured } });
    var sorted: ndc_ir.Query = .{ .collection = "place" };
    var order = [_]ndc_ir.OrderByElement{.{ .target = .{ .name = "loc", .measured = measured }, .direction = .asc }};
    sorted.order_by = &order;
    var filtered: ndc_ir.Query = .{ .collection = "place" };
    filtered.predicate = .{ .unary_op = .{ .column = .{ .name = "loc", .measured = measured }, .operator = .holds } };

    for ([_]*const ndc_ir.Query{ &shown, &sorted, &filtered }) |query| {
        for ([_][]const []const u8{ &.{"id"}, &.{ "id", "loc" } }) |columns| {
            var grants: grant_mod.Map = .{};
            const view: View = .{ .collection = "place", .columns = columns };
            try grants.put(a, "place", .{ .read = view, .written = view });
            const result = apply(a, query, &model, grants, claims);
            if (columns.len == 1) try std.testing.expectError(Error.ColumnDenied, result) else _ = try result;
        }
    }
}

test "a caller's own filter names no second column" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var model: schema.SchemaModel = .{};
    try model.collections.put(a, "place", .{ .db_schema = "public", .db_table = "place", .object_type = "place" });
    const compared: Expression = .{ .binary_op = .{ .column = .{ .name = "id" }, .operator = .eq, .value = .{ .column = .{ .name = "secret" } } } };
    const claims: session.Claims = .{ .headers = .empty };
    var grants: grant_mod.Map = .{};
    const view: View = .{ .collection = "place", .columns = &.{"id"} };
    try grants.put(a, "place", .{ .read = view, .written = view });

    var asked: ndc_ir.Query = .{ .collection = "place", .predicate = compared };
    try std.testing.expectError(Error.UnsupportedPolicyQuery, apply(a, &asked, &model, grants, claims));
    try std.testing.expectError(Error.UnsupportedPolicyQuery, applyFilter(a, compared, &model, grants, claims, view));
    // A rule may.
    asked.predicate = null;
    grants.getPtr("place").?.read.rows = compared;
    try std.testing.expectEqualDeep(compared, (try apply(a, &asked, &model, grants, claims)).predicate.?);
}
