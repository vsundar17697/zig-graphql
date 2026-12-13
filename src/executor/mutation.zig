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
    /// A native command refused the request.
    CommandRejected,
    CommandFailed,
    /// A native command ended the request's transaction.
    TransactionEscaped,
};

/// The transaction a native command runs inside: statements and nothing else.
pub const Transaction = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, []const u8, []const pg_wire.QueryParam) Error!pg_wire.QueryResult,
    /// Sticky. PostgreSQL answers COMMIT of a failed transaction with success,
    /// so a failure must end the request even if the command ignores it.
    failed: ?Error = null,
    max_result_bytes: usize,
    max_result_rows: usize,

    pub fn query(self: *Transaction, sql: []const u8, params: []const pg_wire.QueryParam) Error!pg_wire.QueryResult {
        if (self.failed) |err| return err;
        // Refused before it is sent; the status check after covers the rest.
        if (controlsTransaction(sql)) {
            self.failed = error.TransactionEscaped;
            return error.TransactionEscaped;
        }
        return self.run(self.context, sql, params) catch |err| {
            self.failed = err;
            return err;
        };
    }
};

fn controlsTransaction(sql: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, sql, " \t\r\n(;");
    var length: usize = 0;
    while (length < trimmed.len and std.ascii.isAlphabetic(trimmed[length])) length += 1;
    for ([_][]const u8{ "commit", "end", "rollback", "abort", "begin", "start" }) |keyword| {
        if (std.ascii.eqlIgnoreCase(trimmed[0..length], keyword)) return true;
    }
    return false;
}

/// Runs an operation by name instead of generated SQL.
pub const Procedure = struct {
    name: []const u8,
    context: *anyopaque,
    invoke: *const fn (*anyopaque, std.mem.Allocator, *Transaction, *const ndc_ir.MutationOperation) Error!std.json.Value,
};

fn findProcedure(procedures: []const Procedure, name: []const u8) ?Procedure {
    for (procedures) |procedure| {
        if (std.mem.eql(u8, procedure.name, name)) return procedure;
    }
    return null;
}

fn transactionOn(comptime Pointer: type, connection: Pointer) Transaction {
    const Adapter = struct {
        fn run(context: *anyopaque, sql: []const u8, params: []const pg_wire.QueryParam) Error!pg_wire.QueryResult {
            const bound: Pointer = @ptrCast(@alignCast(context));
            var result = try bound.query(sql, params);
            if (bound.isIdle()) {
                result.deinit();
                return error.TransactionEscaped;
            }
            return result;
        }
    };
    return .{
        .context = connection,
        .run = Adapter.run,
        .max_result_bytes = connection.max_result_bytes,
        .max_result_rows = connection.max_result_rows,
    };
}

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

const Statement = union(enum) {
    sql: struct { sql: []const u8, params: []const pg_wire.QueryParam },
    procedure: Procedure,
};

/// Renders every operation before the transaction opens, so a request with one
/// invalid operation never touches the database.
fn prepareStatements(a: std.mem.Allocator, request: *const ndc_ir.MutationRequest, schema_model: *const schema.SchemaModel, max_result_bytes: usize, procedures: []const Procedure) Error![]const Statement {
    const statements = try a.alloc(Statement, request.operations.len);
    for (request.operations, statements) |*operation, *statement| {
        if (findProcedure(procedures, operation.name)) |procedure| {
            statement.* = .{ .procedure = procedure };
            continue;
        }
        const rendered = try sql_gen.generateMutation(a, operation, schema_model);
        const params = try a.alloc(pg_wire.QueryParam, rendered.params.len);
        for (rendered.params, 0..) |value, i| params[i] = try toQueryParam(a, value);
        statement.* = .{ .sql = .{ .sql = try sql_gen.bounded(a, rendered, max_result_bytes), .params = params } };
    }
    return statements;
}

/// One operation's result document, refused if its write check failed.
fn decodeOperation(a: std.mem.Allocator, operation: *const ndc_ir.MutationOperation, result: *pg_wire.QueryResult) Error!std.json.Value {
    if (result.rows.len != 1 or result.rows[0].columns.len != 1) return Error.UnexpectedResultShape;
    const json_text = result.rows[0].columns[0] orelse return Error.ResultTooLarge;

    var decoded = try std.json.parseFromSliceLeaky(std.json.Value, a, json_text, .{});
    if (operation.post_check != null) {
        if (decoded != .object) return Error.UnexpectedResultShape;
        const checked = decoded.object.fetchOrderedRemove("policy_ok") orelse return Error.UnexpectedResultShape;
        if (checked.value != .bool or !checked.value.bool) return Error.WriteCheckFailed;
    }
    return decoded;
}

/// `runMutation`'s generated write, inside a command's transaction. A failed
/// write check ends the request even if the command ignores it: the rows have
/// already changed.
pub fn writeInTransaction(
    arena: std.mem.Allocator,
    transaction: *Transaction,
    operation: *const ndc_ir.MutationOperation,
    schema_model: *const schema.SchemaModel,
) Error!std.json.Value {
    const operations = try arena.dupe(ndc_ir.MutationOperation, &.{operation.*});
    const request = ndc_ir.MutationRequest{ .operations = operations };
    const statement = (try prepareStatements(arena, &request, schema_model, transaction.max_result_bytes, &.{}))[0].sql;
    var result = try transaction.query(statement.sql, statement.params);
    defer result.deinit();
    return decodeOperation(arena, operation, &result) catch |err| {
        transaction.failed = err;
        return err;
    };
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
    for (request.operations, statements) |*operation, prepared| {
        const statement = switch (prepared) {
            .sql => |statement| statement,
            .procedure => |procedure| {
                var transaction = transactionOn(@TypeOf(connection), connection);
                try results.append(try procedure.invoke(procedure.context, ha, &transaction, operation));
                continue;
            },
        };
        var result = try connection.query(statement.sql, statement.params);
        defer result.deinit();
        const decoded = try decodeOperation(ha, operation, &result);
        if (decoded == .object) if (decoded.object.get("affected_rows")) |affected| {
            if (affected != .integer or affected.integer < 0) return Error.UnexpectedResultShape;
            written +|= @intCast(affected.integer);
            if (written > connection.max_result_rows) return Error.ResultTooLarge;
        };
        try results.append(decoded);
    }
    return results;
}

fn makeReadOnly(connection: anytype) Error!void {
    // The SELECT takes the snapshot, after which the mode cannot be changed back.
    for ([_][]const u8{ "SET TRANSACTION READ ONLY", "SELECT 1" }) |statement| {
        var result = try connection.query(statement, &.{});
        result.deinit();
    }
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
    return runMutationWith(allocator, connection, request, schema_model, &.{});
}

/// `runMutation` with operations some native procedures answer.
pub fn runMutationWith(
    allocator: std.mem.Allocator,
    connection: anytype,
    request: *const ndc_ir.MutationRequest,
    schema_model: *const schema.SchemaModel,
    procedures: []const Procedure,
) Error!std.json.Parsed(std.json.Value) {
    return runTransaction(allocator, connection, request, schema_model, procedures, false);
}

/// `runMutationWith` in a transaction PostgreSQL refuses to write in.
pub fn runReadOnlyWith(
    allocator: std.mem.Allocator,
    connection: anytype,
    request: *const ndc_ir.MutationRequest,
    schema_model: *const schema.SchemaModel,
    procedures: []const Procedure,
) Error!std.json.Parsed(std.json.Value) {
    return runTransaction(allocator, connection, request, schema_model, procedures, true);
}

fn runTransaction(
    allocator: std.mem.Allocator,
    connection: anytype,
    request: *const ndc_ir.MutationRequest,
    schema_model: *const schema.SchemaModel,
    procedures: []const Procedure,
    read_only: bool,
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

    const statements = try prepareStatements(a, request, schema_model, connection.max_result_bytes, procedures);
    // Allocated before the transaction: nothing may fail after COMMIT.
    var response_obj: std.json.ObjectMap = .empty;
    try response_obj.ensureTotalCapacity(ha, 1);

    try connection.begin();
    if (read_only) makeReadOnly(connection) catch |err| {
        rollbackQuietly(connection);
        return err;
    };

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
