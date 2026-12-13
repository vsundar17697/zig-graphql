const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const sql_gen = @import("sql_gen");
const pg_wire = @import("pg_wire");

pub const Error = sql_gen.MutationError || pg_wire.Error || std.mem.Allocator.Error ||
    std.json.ParseError(std.json.Scanner) || error{
    UnexpectedResultShape,
    WriteCheckFailed,
    /// The connection failed during COMMIT: the writes may or may not be
    /// durable. Callers must not retry.
    CommitUnknown,
};

/// Mutation operations never produce a `variable_ref`/`array_variable_ref`
/// param -- `mutation_to_sql.zig`'s argument translation only ever emits
/// concrete scalar values (see docs/decisions/0010-mutation-procedure-naming.md)
/// -- so unlike `run.zig`'s `toQueryParam`, those cases are truly unreachable
/// here rather than errors.
fn toQueryParam(allocator: std.mem.Allocator, value: sql_gen.ast.Value) Error!pg_wire.QueryParam {
    return switch (value) {
        .null_ => .null_,
        .boolean => |b| .{ .text = if (b) "t" else "f" },
        .integer => |i| .{ .text = try std.fmt.allocPrint(allocator, "{d}", .{i}) },
        .float => |f| .{ .text = try std.fmt.allocPrint(allocator, "{d}", .{f}) },
        .text => |t| .{ .text = t },
        .variable_ref, .array_variable_ref, .typed_variable_ref => unreachable,
    };
}

const Statement = struct { sql: []const u8, params: []const pg_wire.QueryParam };

/// Renders every operation before the transaction opens, so a request with one
/// invalid operation never touches the database.
fn prepareStatements(a: std.mem.Allocator, request: *const ndc_ir.MutationRequest, schema_model: *const schema.SchemaModel, max_result_bytes: usize) Error![]const Statement {
    const statements = try a.alloc(Statement, request.operations.len);
    for (request.operations, statements) |*operation, *statement| {
        const rendered = try sql_gen.generateMutation(a, operation, schema_model);
        const params = try a.alloc(pg_wire.QueryParam, rendered.params.len);
        for (rendered.params, 0..) |value, i| params[i] = try toQueryParam(a, value);
        statement.* = .{ .sql = try sql_gen.bounded(a, rendered, max_result_bytes), .params = params };
    }
    return statements;
}

/// Executes every operation's generated SQL in order, collecting each
/// operation's decoded JSON result (`{"affected_rows": N, "returning": [...]}`
/// -- see docs/decisions/0011-mutation-transactions.md). Does not itself
/// BEGIN/COMMIT/ROLLBACK -- `runMutation` owns the transaction boundary so it
/// can roll back on any error this raises.
fn executeOperations(
    ha: std.mem.Allocator,
    connection: anytype,
    request: *const ndc_ir.MutationRequest,
    statements: []const Statement,
) Error!std.json.Array {
    var results = try std.json.Array.initCapacity(ha, request.operations.len);
    var written: usize = 0;
    for (request.operations, statements) |*operation, statement| {
        var result = try connection.query(statement.sql, statement.params);
        defer result.deinit();

        if (result.rows.len != 1 or result.rows[0].columns.len != 1) return Error.UnexpectedResultShape;
        const json_text = result.rows[0].columns[0] orelse return Error.ResultTooLarge;

        var decoded = try std.json.parseFromSliceLeaky(std.json.Value, ha, json_text, .{});
        if (operation.post_check != null) {
            if (decoded != .object) return Error.UnexpectedResultShape;
            const checked = decoded.object.fetchOrderedRemove("policy_ok") orelse return Error.UnexpectedResultShape;
            if (checked.value != .bool or !checked.value.bool) return Error.WriteCheckFailed;
        }
        if (decoded == .object) if (decoded.object.get("affected_rows")) |affected| {
            if (affected != .integer or affected.integer < 0) return Error.UnexpectedResultShape;
            written +|= @intCast(affected.integer);
            if (written > connection.max_result_rows) return Error.ResultTooLarge;
        };
        try results.append(decoded);
    }
    return results;
}

/// A failed rollback keeps the original error; the connection is then not
/// idle and the pool discards it.
fn rollbackQuietly(connection: anytype) void {
    // A rejected COMMIT has already ended the transaction.
    if (connection.isIdle()) return;
    connection.rollback() catch |err| std.log.warn("rollback failed trace={s}: {t}", .{ pg_wire.trace.id(), err });
}

/// `connection` is a `*pg_wire.Connection`, or the simulator's stand-in.
///
/// Runs an ndc_ir.MutationRequest as one all-or-nothing transaction: `BEGIN`,
/// each operation's generated SQL in order, `COMMIT`; any operation failing
/// rolls back the whole request (see docs/decisions/0011-mutation-transactions.md).
///
/// Returns `{"operation_results": [...]}`, one already NDC-shaped result per
/// operation. The returned `std.json.Parsed` owns its own memory; the caller
/// calls `.deinit()` on it.
pub fn runMutation(
    allocator: std.mem.Allocator,
    connection: anytype,
    request: *const ndc_ir.MutationRequest,
    schema_model: *const schema.SchemaModel,
) Error!std.json.Parsed(std.json.Value) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const heap_arena = try allocator.create(std.heap.ArenaAllocator);
    heap_arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        heap_arena.deinit();
        allocator.destroy(heap_arena);
    }
    const ha = heap_arena.allocator();

    const statements = try prepareStatements(a, request, schema_model, connection.max_result_bytes);
    // Allocated before the transaction: nothing may fail after COMMIT.
    var response_obj: std.json.ObjectMap = .empty;
    try response_obj.ensureTotalCapacity(ha, 1);

    try connection.begin();

    const results = executeOperations(ha, connection, request, statements) catch |err| {
        rollbackQuietly(connection);
        return err;
    };

    // Expired before COMMIT is sent: certainly not committed.
    if (connection.expired()) return error.DeadlineExceeded;
    connection.commit() catch |err| switch (err) {
        error.ConnectionLost, error.DeadlineExceeded => return error.CommitUnknown,
        else => {
            rollbackQuietly(connection);
            return err;
        },
    };

    response_obj.putAssumeCapacity("operation_results", .{ .array = results });

    return .{ .arena = heap_arena, .value = .{ .object = response_obj } };
}
