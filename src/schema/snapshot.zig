//! Serializable PostgreSQL catalog input for the schema compiler.
const std = @import("std");
const introspect = @import("introspect.zig");
const model = @import("model.zig");

pub const Snapshot = struct {
    version: u32,
    rows: introspect.IntrospectionRows,
};

pub const max_bytes = 16 * 1024 * 1024;

/// The caller owns the parsed rows through its arena.
pub fn parse(allocator: std.mem.Allocator, json: []const u8) !introspect.IntrospectionRows {
    const snapshot = try std.json.parseFromSliceLeaky(Snapshot, allocator, json, .{ .allocate = .alloc_always });
    if (snapshot.version != 1) return error.UnsupportedSchemaSnapshotVersion;
    return snapshot.rows;
}

pub fn serialize(allocator: std.mem.Allocator, rows: introspect.IntrospectionRows, visible: *const model.SchemaModel, also_functions: []const []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const temporary = arena.allocator();
    const filtered: introspect.IntrospectionRows = .{
        .tables = try trackedRows(temporary, introspect.TableRow, rows.tables, visible),
        .columns = try trackedRows(temporary, introspect.ColumnRow, rows.columns, visible),
        .foreign_keys = try trackedRows(temporary, introspect.ForeignKeyRow, rows.foreign_keys, visible),
        .primary_keys = try trackedRows(temporary, introspect.PrimaryKeyRow, rows.primary_keys, visible),
        .conflict_constraints = try trackedRows(temporary, introspect.ConflictConstraintRow, rows.conflict_constraints, visible),
        .enum_values = try trackedRows(temporary, introspect.EnumValueRow, rows.enum_values, visible),
        .functions = try trackedFunctions(temporary, rows.functions, visible, also_functions),
        .native_columns = rows.native_columns,
        .callables = rows.callables,
    };
    const json = try std.json.Stringify.valueAlloc(allocator, Snapshot{ .version = 1, .rows = filtered }, .{ .whitespace = .indent_2 });
    if (json.len > max_bytes) {
        allocator.free(json);
        return error.SchemaSnapshotTooLarge;
    }
    return json;
}

fn trackedFunctions(allocator: std.mem.Allocator, rows: []const introspect.FunctionRow, visible: *const model.SchemaModel, also: []const []const u8) ![]const introspect.FunctionRow {
    var retained: std.ArrayListUnmanaged(introspect.FunctionRow) = .empty;
    defer retained.deinit(allocator);
    for (rows) |row| {
        const listed = for (also) |name| {
            if (introspect.matchesFunction(name, row)) break true;
        } else false;
        if (listed or visible.usesFunction(row.schema_name, row.function_name)) try retained.append(allocator, row);
    }
    return retained.toOwnedSlice(allocator);
}

fn trackedRows(allocator: std.mem.Allocator, comptime Row: type, rows: []const Row, visible: *const model.SchemaModel) ![]const Row {
    var retained: std.ArrayListUnmanaged(Row) = .empty;
    defer retained.deinit(allocator);
    for (rows) |row| {
        if (introspect.findCollection(visible, row.schema_name, row.table_name) == null) continue;
        if (Row == introspect.ForeignKeyRow and
            introspect.findCollection(visible, row.foreign_schema_name, row.foreign_table_name) == null) continue;
        try retained.append(allocator, row);
    }
    return retained.toOwnedSlice(allocator);
}
