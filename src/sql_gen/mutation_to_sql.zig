const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const ast = @import("ast.zig");
const ir_to_sql = @import("ir_to_sql.zig");

pub const Error = schema.ProcedureError || ir_to_sql.Error || error{
    InvalidWriteFilter,
    UnknownConflictConstraint,
    DuplicateConflictColumn,
    MissingArgument,
    UnexpectedArgumentShape,
    UnknownColumn,
    ColumnNotInsertable,
    MissingPrimaryKeyColumn,
    EmptySetClause,
    DuplicateUpdateColumn,
    InvalidIncrementValue,
    InvalidJsonbUpdate,
    UnsupportedReturningField,
    UnsupportedArgumentValue,
} || std.mem.Allocator.Error;

fn jsonValueToSqlValue(value: std.json.Value) Error!ast.Value {
    return switch (value) {
        .null => .null_,
        .bool => |b| .{ .boolean = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .string, .number_string => |s| .{ .text = s },
        .array, .object => Error.UnsupportedArgumentValue,
    };
}

fn assignmentValue(allocator: std.mem.Allocator, field: schema.ObjectField, value: std.json.Value) Error!ast.Value {
    return ir_to_sql.columnValue(allocator, field, value) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => Error.UnsupportedArgumentValue,
    };
}

fn objectArgument(operation: *const ndc_ir.MutationOperation, key: []const u8) Error!std.json.ObjectMap {
    const value = operation.arguments.get(key) orelse return Error.MissingArgument;
    return switch (value) {
        .object => |o| o,
        else => Error.UnexpectedArgumentShape,
    };
}

fn tableRefFor(collection: schema.Collection) ast.TableRef {
    return .{ .schema = collection.db_schema, .table = collection.db_table, .alias = collection.db_table, .columns = collection.columns, .computed = collection.computed };
}

/// Statements are built with API column names. What names a column of the
/// table being written must say what the database calls it; RETURNING renames
/// it back, so everything that reads the result is unchanged.
fn databaseColumns(allocator: std.mem.Allocator, op: ast.MutationOp, collection: schema.Collection) Error!ast.MutationOp {
    var out = op;
    switch (out) {
        .insert => |*insert| {
            insert.columns = try databaseNames(allocator, insert.columns, collection);
            if (insert.conflict) |*conflict| {
                conflict.update_columns = try databaseNames(allocator, conflict.update_columns, collection);
                const presets = try allocator.dupe(ast.ConflictAssignment, conflict.presets);
                for (presets) |*preset| preset.column = collection.dbColumn(preset.column);
                conflict.presets = presets;
                if (conflict.predicate) |predicate| conflict.predicate = try databaseExpr(allocator, predicate, ast.insert_target_alias, collection);
            }
        },
        .update => |*update| {
            const assignments = try allocator.dupe(ast.UpdateAssignment, update.assignments);
            for (assignments) |*assignment| assignment.column = collection.dbColumn(assignment.column);
            update.assignments = assignments;
            update.pk_columns = try databaseNames(allocator, update.pk_columns, collection);
            if (update.predicate) |predicate| update.predicate = try databaseExpr(allocator, predicate, collection.db_table, collection);
        },
        .delete => |*delete| {
            delete.pk_columns = try databaseNames(allocator, delete.pk_columns, collection);
            if (delete.predicate) |predicate| delete.predicate = try databaseExpr(allocator, predicate, collection.db_table, collection);
        },
    }
    return out;
}

fn databaseNames(allocator: std.mem.Allocator, names: []const []const u8, collection: schema.Collection) Error![]const []const u8 {
    const out = try allocator.alloc([]const u8, names.len);
    for (names, out) |name, *database| database.* = collection.dbColumn(name);
    return out;
}

fn databaseRef(ref: ast.ColumnRef, alias: []const u8, collection: schema.Collection) ast.ColumnRef {
    if (std.mem.eql(u8, ref.table_alias, alias)) if (collection.computedField(ref.column)) |field| if (field.isColumn()) {
        var computed = ref;
        if (field.identity) |identity| computed.identity = identity else computed.call = .{ .schema = field.db_schema, .name = field.db_name };
        return computed;
    };
    if (!std.mem.eql(u8, ref.table_alias, alias)) return ref;
    return .{ .table_alias = ref.table_alias, .column = collection.dbColumn(ref.column), .as_text = ref.as_text, .as_type = ref.as_type };
}

fn databaseExpr(allocator: std.mem.Allocator, expr: ast.SqlExpr, alias: []const u8, collection: schema.Collection) Error!ast.SqlExpr {
    switch (expr) {
        inline .and_, .or_ => |children, tag| {
            const out = try allocator.alloc(ast.SqlExpr, children.len);
            for (children, out) |child, *renamed| renamed.* = try databaseExpr(allocator, child, alias, collection);
            return @unionInit(ast.SqlExpr, @tagName(tag), out);
        },
        .not_ => |child| {
            const out = try allocator.create(ast.SqlExpr);
            out.* = try databaseExpr(allocator, child.*, alias, collection);
            return .{ .not_ = out };
        },
        .ruled => |both| {
            const out = try allocator.alloc(ast.SqlExpr, 2);
            for ([_]*const ast.SqlExpr{ both.rule, both.asked }, out) |child, *renamed| renamed.* = try databaseExpr(allocator, child.*, alias, collection);
            return .{ .ruled = .{ .rule = &out[0], .asked = &out[1] } };
        },
        .binary => |binary| {
            var out = binary;
            out.column = databaseRef(binary.column, alias, collection);
            if (binary.rhs == .column) out.rhs = .{ .column = databaseRef(binary.rhs.column, alias, collection) };
            return .{ .binary = out };
        },
        .in_ => |in| {
            var out = in;
            out.column = databaseRef(in.column, alias, collection);
            return .{ .in_ = out };
        },
        .any_ => |any| {
            var out = any;
            out.column = databaseRef(any.column, alias, collection);
            return .{ .any_ = out };
        },
        .holds => |measured| {
            var out = measured;
            out.column = databaseRef(measured.column, alias, collection);
            return .{ .holds = out };
        },
        .compared => |compared| {
            var out = compared;
            out.measured.column = databaseRef(compared.measured.column, alias, collection);
            return .{ .compared = out };
        },
        .is_null => |ref| return .{ .is_null = databaseRef(ref, alias, collection) },
        .aggregate_exists => |aggregate| {
            const where = aggregate.select.where orelse return expr;
            if (std.mem.eql(u8, aggregate.select.from.alias, alias)) return expr;
            const select = try allocator.create(ast.Select);
            select.* = aggregate.select.*;
            select.where = try databaseExpr(allocator, where, alias, collection);
            const out = try allocator.create(ast.AggregateExists);
            out.* = aggregate.*;
            out.select = select;
            return .{ .aggregate_exists = out };
        },
        .exists => |select| {
            // A subquery under the same alias hides the written table.
            const where = select.where orelse return expr;
            if (std.mem.eql(u8, select.from.alias, alias)) return expr;
            const out = try allocator.create(ast.Select);
            out.* = select.*;
            out.where = try databaseExpr(allocator, where, alias, collection);
            return .{ .exists = out };
        },
    }
}

fn translateConflict(
    allocator: std.mem.Allocator,
    value: std.json.Value,
    collection: schema.Collection,
    object_type: schema.ObjectType,
    operation: *const ndc_ir.MutationOperation,
    name: []const u8,
    schema_model: *const schema.SchemaModel,
) Error!ast.InsertConflict {
    if (value != .object) return Error.UnexpectedArgumentShape;
    const filter = value.object.get("where");
    const given = value.object.get("update_columns");
    if (value.object.count() != 1 + @as(usize, @intFromBool(filter != null)) + @intFromBool(given != null)) return Error.UnexpectedArgumentShape;
    const constraint = value.object.get("constraint") orelse return Error.MissingArgument;
    const columns: std.json.Value = given orelse .{ .array = .init(allocator) };
    if (constraint != .string) return Error.UnexpectedArgumentShape;
    if (!collection.conflict_constraints.contains(constraint.string)) return Error.UnknownConflictConstraint;

    // GraphQL permits a single enum value in a list position.
    const singleton = [_]std.json.Value{columns};
    const selected = switch (columns) {
        .array => |list| list.items,
        .string => &singleton,
        else => return Error.UnexpectedArgumentShape,
    };
    var names: std.StringArrayHashMapUnmanaged(void) = .{};
    for (selected) |column| {
        if (column != .string) return Error.UnexpectedArgumentShape;
        const field = object_type.fields.get(column.string) orelse return Error.UnknownColumn;
        if (field.is_generated) return Error.ColumnNotInsertable;
        const entry = try names.getOrPut(allocator, column.string);
        if (entry.found_existing) return Error.DuplicateConflictColumn;
    }
    const has_filter = if (filter) |item| item != .null else false;
    if (has_filter and (filter.? != .object or operation.conflict_predicate == null)) return Error.InvalidWriteFilter;
    const predicate = if (operation.conflict_predicate) |expr|
        try translateBoundPredicate(allocator, expr, object_type, ast.insert_target_alias, name, schema_model)
    else
        null;

    const presets = try allocator.alloc(ast.ConflictAssignment, operation.conflict_presets.count());
    if (presets.len != 0 and names.count() == 0) return Error.UnexpectedArgumentShape;
    for (operation.conflict_presets.keys(), operation.conflict_presets.values(), presets) |column, preset, *assignment| {
        if (names.contains(column)) return Error.DuplicateConflictColumn;
        const field = object_type.fields.get(column) orelse return Error.UnknownColumn;
        if (field.is_generated) return Error.ColumnNotInsertable;
        assignment.* = .{ .column = column, .value = try assignmentValue(allocator, field, preset) };
    }
    return .{ .constraint = constraint.string, .update_columns = names.keys(), .presets = presets, .predicate = predicate };
}

fn translateInsert(
    allocator: std.mem.Allocator,
    operation: *const ndc_ir.MutationOperation,
    collection: schema.Collection,
    object_type: schema.ObjectType,
    name: []const u8,
    schema_model: *const schema.SchemaModel,
) Error!ast.InsertStatement {
    const conflict: ?ast.InsertConflict = if (operation.arguments.get("on_conflict")) |value| blk: {
        if (!operation.arguments.contains("objects")) return Error.UnexpectedArgumentShape;
        break :blk if (value == .null) null else try translateConflict(allocator, value, collection, object_type, operation, name, schema_model);
    } else null;
    if ((operation.conflict_predicate != null or operation.conflict_presets.count() != 0) and conflict == null) return Error.InvalidWriteFilter;
    if (operation.arguments.count() != @as(usize, if (operation.arguments.contains("on_conflict")) 2 else 1)) {
        return Error.UnexpectedArgumentShape;
    }
    const objects = if (operation.arguments.get("objects")) |value| switch (value) {
        .array => |list| list.items,
        .object => blk: {
            const one = try allocator.alloc(std.json.Value, 1);
            one[0] = value;
            break :blk one;
        },
        else => return Error.UnexpectedArgumentShape,
    } else blk: {
        const one = try allocator.alloc(std.json.Value, 1);
        one[0] = .{ .object = try objectArgument(operation, "object") };
        break :blk one;
    };

    var columns: std.StringArrayHashMapUnmanaged(void) = .{};
    for (objects) |item| {
        if (item != .object) return Error.UnexpectedArgumentShape;
        for (item.object.keys()) |column| {
            const field = object_type.fields.get(column) orelse return Error.UnknownColumn;
            if (field.is_generated) return Error.ColumnNotInsertable;
            try columns.put(allocator, column, {});
        }
    }
    // PostgreSQL allows a multi-row DEFAULT insert by naming a column and
    // supplying DEFAULT per row, including for generated columns.
    if (columns.count() == 0 and objects.len > 1) {
        const first = if (object_type.fields.count() > 0)
            object_type.fields.keys()[0]
        else
            return Error.UnexpectedArgumentShape;
        try columns.put(allocator, first, {});
    }

    const rows = try allocator.alloc([]const ?ast.Value, objects.len);
    for (objects, rows) |item, *out| {
        const values = try allocator.alloc(?ast.Value, columns.count());
        for (columns.keys(), values) |column, *slot| {
            slot.* = if (item.object.get(column)) |value| try assignmentValue(allocator, object_type.fields.get(column).?, value) else null;
        }
        out.* = values;
    }
    return .{
        .table = tableRefFor(collection),
        .columns = columns.keys(),
        .rows = rows,
        .conflict = conflict,
    };
}

const PkColumns = struct { columns: []const []const u8, values: []const ast.Value };

/// Requires `pk_obj` to supply a value for every one of `collection`'s
/// declared primary-key columns, no more and no fewer -- a partial or
/// over-specified `pk_columns` argument is a caller error, not something to
/// silently ignore or pad.
fn translatePkColumns(allocator: std.mem.Allocator, pk_obj: std.json.ObjectMap, collection: schema.Collection) Error!PkColumns {
    if (pk_obj.count() != collection.primary_key.len) return Error.MissingPrimaryKeyColumn;

    const values = try allocator.alloc(ast.Value, collection.primary_key.len);
    errdefer allocator.free(values);
    for (collection.primary_key, values) |column, *value| {
        const input = pk_obj.get(column) orelse return Error.MissingPrimaryKeyColumn;
        if (input == .null) return Error.UnsupportedArgumentValue;
        value.* = try jsonValueToSqlValue(input);
    }
    return .{ .columns = collection.primary_key, .values = values };
}

fn translateUpdate(
    allocator: std.mem.Allocator,
    operation: *const ndc_ir.MutationOperation,
    collection: schema.Collection,
    object_type: schema.ObjectType,
    predicate: ?ast.SqlExpr,
    by_pk: bool,
) Error!ast.UpdateStatement {
    const pk: PkColumns = if (by_pk)
        try translatePkColumns(allocator, try objectArgument(operation, "pk_columns"), collection)
    else
        .{ .columns = &.{}, .values = &.{} };

    const target_arg = if (by_pk) "pk_columns" else "where";
    for (operation.arguments.keys()) |key| {
        if (!std.mem.eql(u8, key, target_arg) and std.meta.stringToEnum(ndc_ir.UpdateOperator, key) == null)
            return Error.UnexpectedArgumentShape;
    }
    var assignments: std.ArrayListUnmanaged(ast.UpdateAssignment) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .{};
    defer seen.deinit(allocator);
    for (std.meta.tags(ndc_ir.UpdateOperator)) |operator| {
        const values = try operation.updateValues(operator);
        for (values.keys(), values.values()) |name, value| {
            const entry = try seen.getOrPut(allocator, name);
            if (entry.found_existing) return Error.DuplicateUpdateColumn;
            const field = object_type.fields.get(name) orelse return Error.UnknownColumn;
            if (field.is_generated) return Error.ColumnNotInsertable;
            const rhs = try updateOperand(allocator, field, operator, value);
            try assignments.append(allocator, .{ .column = name, .rhs = rhs, .operator = operator });
        }
    }

    return .{
        .table = tableRefFor(collection),
        .assignments = try assignments.toOwnedSlice(allocator),
        .predicate = predicate,
        .pk_columns = pk.columns,
        .pk_values = pk.values,
    };
}

fn updateOperand(allocator: std.mem.Allocator, field: schema.ObjectField, operator: ndc_ir.UpdateOperator, value: std.json.Value) Error!ast.BinaryRhs {
    switch (operator) {
        ._set => return .{ .value = try assignmentValue(allocator, field, value) },
        ._inc => {
            const kind = field.incrementKind() orelse return Error.InvalidIncrementValue;
            const valid = switch (value) {
                .integer => true,
                .float => kind != .integer,
                .string, .number_string => kind == .decimal,
                .null => field.nullable,
                else => false,
            };
            if (!valid) return Error.InvalidIncrementValue;
            return .{ .value = try jsonValueToSqlValue(value) };
        },
        else => {},
    }

    if (field.array or !std.mem.eql(u8, field.scalar_type, "jsonb") or value == .null) return Error.InvalidJsonbUpdate;
    return switch (operator) {
        ._append, ._prepend => .{ .value = try ir_to_sql.jsonbValue(allocator, value) },
        ._delete_key => if (value == .string) .{ .value = .{ .text = value.string } } else Error.InvalidJsonbUpdate,
        ._delete_elem => if (value == .integer and std.math.cast(i32, value.integer) != null)
            .{ .value = .{ .integer = value.integer } }
        else
            Error.InvalidJsonbUpdate,
        ._delete_at_path => blk: {
            if (value != .array) return Error.InvalidJsonbUpdate;
            const keys = try allocator.alloc(ast.Value, value.array.items.len);
            for (value.array.items, keys) |item, *key| {
                if (item != .string) return Error.InvalidJsonbUpdate;
                key.* = .{ .text = item.string };
            }
            break :blk .{ .text_array = keys };
        },
        ._set, ._inc => unreachable,
    };
}

fn translateDeleteByPk(
    allocator: std.mem.Allocator,
    operation: *const ndc_ir.MutationOperation,
    collection: schema.Collection,
    predicate: ?ast.SqlExpr,
) Error!ast.DeleteStatement {
    const grouped_key = operation.arguments.get("pk_columns");
    const pk_obj = if (grouped_key != null and grouped_key.? == .object) blk: {
        if (operation.arguments.count() != 1) return Error.UnexpectedArgumentShape;
        break :blk grouped_key.?.object;
    } else operation.arguments;
    const pk = try translatePkColumns(allocator, pk_obj, collection);

    return .{
        .table = tableRefFor(collection),
        .predicate = predicate,
        .pk_columns = pk.columns,
        .pk_values = pk.values,
    };
}

/// A write must never broaden its predicate by dropping a malformed operand.
fn validateWritePredicate(expr: ndc_ir.Expression, object: schema.ObjectType, model: *const schema.SchemaModel, collection: []const u8, depth: usize) Error!void {
    if (depth >= 64) return Error.InvalidWriteFilter;
    switch (expr) {
        .and_, .or_ => |children| for (children) |child| {
            try validateWritePredicate(child, object, model, collection, depth + 1);
        },
        .not_ => |child| try validateWritePredicate(child.*, object, model, collection, depth + 1),
        .ruled => |both| for ([_]*const ndc_ir.Expression{ both.rule, both.asked }) |child|
            try validateWritePredicate(child.*, object, model, collection, depth + 1),
        .exists => |exists| {
            // Only a permission names an unrelated collection; callers'
            // predicates are refused one before they reach here.
            const target_name = switch (exists.in_collection) {
                .related => |rel| related: {
                    const relationships = model.relationships.get(collection) orelse return Error.InvalidWriteFilter;
                    const relationship = relationships.get(rel.relationship) orelse return Error.InvalidWriteFilter;
                    if (relationship.column_mapping.count() == 0) return Error.InvalidWriteFilter;
                    break :related relationship.target_collection;
                },
                .unrelated => |named| named.collection,
            };
            const target = model.collections.get(target_name) orelse return Error.InvalidWriteFilter;
            const target_object = model.object_types.get(target.object_type) orelse return Error.InvalidWriteFilter;
            if (exists.predicate) |child| try validateWritePredicate(child.*, target_object, model, target_name, depth + 1);
        },
        .aggregate => |aggregate| {
            const relationships = model.relationships.get(collection) orelse return Error.InvalidWriteFilter;
            const relationship = relationships.get(aggregate.relationship) orelse return Error.InvalidWriteFilter;
            if (relationship.column_mapping.count() == 0) return Error.InvalidWriteFilter;
            const target = model.collections.get(relationship.target_collection) orelse return Error.InvalidWriteFilter;
            const target_object = model.object_types.get(target.object_type) orelse return Error.InvalidWriteFilter;
            for (aggregate.columns) |column| if (!target_object.fields.contains(column)) return Error.InvalidWriteFilter;
            if (aggregate.filter) |child| try validateWritePredicate(child.*, target_object, model, relationship.target_collection, depth + 1);
            if (aggregate.condition.* != .and_) return Error.InvalidWriteFilter;
        },
        .unary_op => |comparison| {
            _ = try writeFilterScalar(comparison.column, object);
        },
        .binary_op => |comparison| {
            const scalar = try writeFilterScalar(comparison.column, object);
            const value = switch (comparison.value) {
                .scalar => |value| value,
                .variable => return Error.InvalidWriteFilter,
            };
            if (comparison.operator == .in or comparison.operator == .nin) {
                if (value != .array) return Error.InvalidWriteFilter;
                for (value.array.items) |item| {
                    if (!validFilterScalar(item, scalar)) return Error.InvalidWriteFilter;
                }
            } else if (!validFilterScalar(value, scalar)) return Error.InvalidWriteFilter;
        },
    }
}

fn writeFilterScalar(column: ndc_ir.ComparisonTarget, object: schema.ObjectType) Error![]const u8 {
    if (column.path.len != 0) return Error.InvalidWriteFilter;
    const field = object.fields.get(column.name) orelse return Error.UnknownColumn;
    return if (column.measured != null) "Float" else field.scalar_type;
}

fn validFilterScalar(value: std.json.Value, name: []const u8) bool {
    if (schema.isJsonScalar(name)) return value != .null;
    if (schema.isGeoScalar(name)) return value == .object;
    return switch (value) {
        .integer => |n| if (std.mem.eql(u8, name, "Int"))
            std.math.cast(i32, n) != null
        else if (std.mem.eql(u8, name, "smallint"))
            std.math.cast(i16, n) != null
        else
            schema.isNumberScalar(name),
        .float => schema.isFloatScalar(name) or std.mem.eql(u8, name, "numeric") or std.mem.eql(u8, name, "money"),
        // PostgreSQL parses the text of every type that is not a JSON number.
        .string => |text| if (std.mem.eql(u8, name, "uuid"))
            schema.isUuid(text)
        else
            !schema.isIntegerScalar(name) and !schema.isFloatScalar(name) and !std.mem.eql(u8, name, "Boolean"),
        .number_string => schema.isNumberScalar(name),
        .bool => std.mem.eql(u8, name, "Boolean"),
        else => false,
    };
}

fn translateWritePredicate(
    allocator: std.mem.Allocator,
    operation: *const ndc_ir.MutationOperation,
    object: schema.ObjectType,
    collection: schema.Collection,
    name: []const u8,
    schema_model: *const schema.SchemaModel,
) Error!ast.SqlExpr {
    const expr = operation.predicate orelse return Error.InvalidWriteFilter;
    if ((operation.arguments.get("where") orelse return Error.MissingArgument) != .object) {
        return Error.InvalidWriteFilter;
    }
    return translateBoundPredicate(allocator, expr, object, collection.db_table, name, schema_model);
}

fn translateBoundPredicate(
    allocator: std.mem.Allocator,
    expr: ndc_ir.Expression,
    object: schema.ObjectType,
    alias: []const u8,
    name: []const u8,
    schema_model: *const schema.SchemaModel,
) Error!ast.SqlExpr {
    try validateWritePredicate(expr, object, schema_model, name, 0);
    const query: ndc_ir.Query = .{ .collection = name };
    return ir_to_sql.translateExpr(allocator, &query, schema_model, name, alias, expr);
}

/// Only `Field.column` is meaningful for RETURNING in milestone 3 --
/// relationship fields inside `returning` are deferred (see docs/archive/roadmap.md).
fn translateReturning(allocator: std.mem.Allocator, fields: ndc_ir.FieldSelection, object: schema.ObjectType) Error![]const ast.ColumnItem {
    const out = try allocator.alloc(ast.ColumnItem, fields.count());
    var it = fields.iterator();
    var i: usize = 0;
    while (it.next()) |entry| : (i += 1) {
        out[i] = switch (entry.value_ptr.*) {
            // The engine reads what an extension measures back from the written rows.
            .column => |c| if (c.measured != null or !std.meta.eql(c.shape, ndc_ir.Shape{})) return Error.UnsupportedReturningField else .{
                .column = .{ .table_alias = "mutated", .column = c.column },
                .path = c.path,
                .alias = entry.key_ptr.*,
                .stringify = if (object.fields.get(c.column)) |field| field.isExactDecimal() else false,
                .geojson = if (object.fields.get(c.column)) |field| (schema.isGeoScalar(field.scalar_type) and !field.array) else false,
                .array = if (object.fields.get(c.column)) |field| field.array else false,
            },
            .relationship, .computed => return Error.UnsupportedReturningField,
        };
    }
    return out;
}

/// Translates one ndc_ir.MutationOperation into a SQL AST, resolving the
/// procedure name and validating its arguments' shape against the target
/// collection's schema. Pure function, like ir_to_sql.translate -- no I/O.
pub fn translateMutation(
    allocator: std.mem.Allocator,
    operation: *const ndc_ir.MutationOperation,
    schema_model: *const schema.SchemaModel,
) Error!*const ast.MutationStatement {
    const proc = try schema.resolveProcedure(schema_model, operation.name);
    // resolveProcedure already verified the collection exists.
    const collection = schema_model.collections.get(proc.collection).?;
    const object_type = schema_model.object_types.get(collection.object_type) orelse schema.ObjectType{};
    if (operation.conflict_presets.count() != 0 and proc.kind != .insert) return Error.UnexpectedArgumentShape;
    if (operation.predicate != null and proc.kind == .insert) {
        return Error.InvalidWriteFilter;
    }

    if (operation.conflict_predicate != null and proc.kind != .insert) return Error.InvalidWriteFilter;
    if (operation.conflict_check != null and (proc.kind != .insert or operation.post_check == null))
        return Error.InvalidWriteFilter;
    const pk_scope = switch (proc.kind) {
        .update_by_pk, .delete_by_pk => if (operation.predicate) |expr|
            try translateBoundPredicate(allocator, expr, object_type, collection.db_table, proc.collection, schema_model)
        else
            null,
        else => null,
    };
    const op: ast.MutationOp = switch (proc.kind) {
        .insert => .{ .insert = try translateInsert(allocator, operation, collection, object_type, proc.collection, schema_model) },
        .update_by_pk => .{ .update = try translateUpdate(allocator, operation, collection, object_type, pk_scope, true) },
        .delete_by_pk => .{ .delete = try translateDeleteByPk(allocator, operation, collection, pk_scope) },
        .update_where => blk: {
            const predicate = try translateWritePredicate(allocator, operation, object_type, collection, proc.collection, schema_model);
            break :blk .{ .update = try translateUpdate(allocator, operation, collection, object_type, predicate, false) };
        },
        // Planned as one `update_where` per entry.
        .update_many => return Error.UnexpectedArgumentShape,
        .delete_where => blk: {
            if (operation.arguments.count() != 1) return Error.UnexpectedArgumentShape;
            const predicate = try translateWritePredicate(allocator, operation, object_type, collection, proc.collection, schema_model);
            break :blk .{ .delete = .{ .table = tableRefFor(collection), .predicate = predicate } };
        },
    };

    const returning = if (operation.fields) |fields| try translateReturning(allocator, fields, object_type) else null;

    const stmt = try allocator.create(ast.MutationStatement);
    stmt.* = .{
        .op = if (collection.columns.len == 0 and collection.computed.len == 0) op else try databaseColumns(allocator, op, collection),
        .returning = returning,
        .rows = operation.returning.len != 0 or operation.wants_rows,
        .post_check = if (operation.post_check) |expr|
            try translateBoundPredicate(allocator, expr, object_type, "mutated", proc.collection, schema_model)
        else
            null,
        .conflict_check = if (operation.conflict_check) |expr|
            try translateBoundPredicate(allocator, expr, object_type, "mutated", proc.collection, schema_model)
        else
            null,
    };
    return stmt;
}

fn testSchema(allocator: std.mem.Allocator) !schema.SchemaModel {
    var model = schema.SchemaModel{};
    try model.collections.put(allocator, "album", .{
        .db_schema = "public",
        .db_table = "album",
        .object_type = "album",
        .primary_key = &.{"AlbumId"},
    });

    var album_type = schema.ObjectType{};
    try album_type.fields.put(allocator, "AlbumId", .{ .scalar_type = "Int", .nullable = false, .has_default = true });
    try album_type.fields.put(allocator, "Title", .{ .scalar_type = "String", .nullable = false });
    try album_type.fields.put(allocator, "ArtistId", .{ .scalar_type = "Int", .nullable = false });
    try album_type.fields.put(allocator, "SearchText", .{ .scalar_type = "String", .nullable = true, .is_generated = true });
    try model.object_types.put(allocator, "album", album_type);

    return model;
}

fn objectArg(allocator: std.mem.Allocator, pairs: anytype) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    inline for (pairs) |pair| {
        try obj.put(allocator, pair[0], pair[1]);
    }
    return .{ .object = obj };
}

test "translates insert_<t> into an InsertStatement using the object argument's keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_model = try testSchema(allocator);

    var operation = ndc_ir.MutationOperation{ .name = "insert_album" };
    try operation.arguments.put(allocator, "object", try objectArg(allocator, .{
        .{ "Title", std.json.Value{ .string = "Highway to Hell" } },
        .{ "ArtistId", std.json.Value{ .integer = 1 } },
    }));

    const stmt = try translateMutation(allocator, &operation, &schema_model);

    try std.testing.expectEqualStrings("album", stmt.op.insert.table.table);
    try std.testing.expectEqual(@as(usize, 2), stmt.op.insert.columns.len);
    try std.testing.expect(stmt.returning == null);
}

test "insert rejects a generated column supplied in the object argument" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_model = try testSchema(allocator);

    var operation = ndc_ir.MutationOperation{ .name = "insert_album" };
    try operation.arguments.put(allocator, "object", try objectArg(allocator, .{
        .{ "SearchText", std.json.Value{ .string = "hack" } },
    }));

    try std.testing.expectError(Error.ColumnNotInsertable, translateMutation(allocator, &operation, &schema_model));
}

test "insert rejects an unknown column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_model = try testSchema(allocator);

    var operation = ndc_ir.MutationOperation{ .name = "insert_album" };
    try operation.arguments.put(allocator, "object", try objectArg(allocator, .{
        .{ "NotAColumn", std.json.Value{ .integer = 1 } },
    }));

    try std.testing.expectError(Error.UnknownColumn, translateMutation(allocator, &operation, &schema_model));
}

test "insert with a returning selection produces a translateable ColumnItem list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_model = try testSchema(allocator);

    var operation = ndc_ir.MutationOperation{ .name = "insert_album" };
    try operation.arguments.put(allocator, "object", try objectArg(allocator, .{
        .{ "Title", std.json.Value{ .string = "Highway to Hell" } },
    }));
    var fields: ndc_ir.FieldSelection = .{};
    try fields.put(allocator, "id", .{ .column = .{ .column = "AlbumId" } });
    operation.fields = fields;

    const stmt = try translateMutation(allocator, &operation, &schema_model);

    try std.testing.expect(stmt.returning != null);
    try std.testing.expectEqual(@as(usize, 1), stmt.returning.?.len);
    try std.testing.expectEqualStrings("AlbumId", stmt.returning.?[0].column.column);
    try std.testing.expectEqualStrings("id", stmt.returning.?[0].alias);
}

test "translates update_<t>_by_pk into an UpdateStatement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_model = try testSchema(allocator);

    var operation = ndc_ir.MutationOperation{ .name = "update_album_by_pk" };
    try operation.arguments.put(allocator, "pk_columns", try objectArg(allocator, .{
        .{ "AlbumId", std.json.Value{ .integer = 1 } },
    }));
    try operation.arguments.put(allocator, "_set", try objectArg(allocator, .{
        .{ "Title", std.json.Value{ .string = "Renamed" } },
    }));

    const stmt = try translateMutation(allocator, &operation, &schema_model);

    try std.testing.expectEqual(@as(usize, 1), stmt.op.update.assignments.len);
    try std.testing.expectEqual(@as(usize, 1), stmt.op.update.pk_columns.len);
}

test "an update_by_pk that sets nothing writes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_model = try testSchema(allocator);

    var operation = ndc_ir.MutationOperation{ .name = "update_album_by_pk" };
    try operation.arguments.put(allocator, "pk_columns", try objectArg(allocator, .{
        .{ "AlbumId", std.json.Value{ .integer = 1 } },
    }));
    try operation.arguments.put(allocator, "_set", try objectArg(allocator, .{}));

    const statement = try translateMutation(allocator, &operation, &schema_model);
    try std.testing.expectEqual(0, statement.op.update.assignments.len);
}

test "update_by_pk rejects a partial pk_columns argument" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_model = try testSchema(allocator);

    var operation = ndc_ir.MutationOperation{ .name = "update_album_by_pk" };
    try operation.arguments.put(allocator, "pk_columns", try objectArg(allocator, .{}));
    try operation.arguments.put(allocator, "_set", try objectArg(allocator, .{
        .{ "Title", std.json.Value{ .string = "Renamed" } },
    }));

    try std.testing.expectError(Error.MissingPrimaryKeyColumn, translateMutation(allocator, &operation, &schema_model));
}

test "translates delete_<t>_by_pk into a DeleteStatement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_model = try testSchema(allocator);

    var operation = ndc_ir.MutationOperation{ .name = "delete_album_by_pk" };
    try operation.arguments.put(allocator, "pk_columns", try objectArg(allocator, .{
        .{ "AlbumId", std.json.Value{ .integer = 1 } },
    }));

    const stmt = try translateMutation(allocator, &operation, &schema_model);

    try std.testing.expectEqual(@as(usize, 1), stmt.op.delete.pk_columns.len);
}

test "rejects an unknown procedure name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_model = try testSchema(allocator);

    const operation = ndc_ir.MutationOperation{ .name = "nonexistent_procedure" };

    try std.testing.expectError(Error.UnknownProcedure, translateMutation(allocator, &operation, &schema_model));
}
