const std = @import("std");
const log = std.log.scoped(.executor);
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
    /// The database no longer places this server's tenant here.
    StalePlacement,
    /// A nested insert needs the keys of a row that was not written.
    NestedInsertWroteNothing,
    /// A nested insert also supplied the column its relationship sets.
    LinkedColumnAssigned,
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
    max_answer_bytes: usize,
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
        .max_answer_bytes = connection.max_answer_bytes,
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
        .variable_ref, .array_variable_ref, .typed_variable_ref, .geo => unreachable,
        // Bound by `readWritten` once the write has run.
        .written_rows => .null_,
    };
}

const Statement = union(enum) {
    sql: Write,
    batch: []const Write,
    /// Rendered row by row, as the keys they need become known.
    nested: []const Read,
    /// A function that writes, answering the rows it returns.
    call: Read,
    procedure: Procedure,
};

const Write = struct {
    kept: bool = false,
    sql: []const u8,
    params: []const pg_wire.QueryParam,
    reads: []const Read = &.{},
};

/// One returning selection, read from the rows the write returned.
const Read = struct {
    kept: bool = false,
    key: []const u8,
    sql: []const u8,
    params: []const pg_wire.QueryParam,
    /// Positions in `params` of the written rows.
    rows: []const usize,
};

/// In which order rules and what is asked are tried, and whether that mattered.
/// `kept`: PostgreSQL keeps the statements that repeat, so all of it can be asked again.
const Attempt = struct { order: sql_gen.Order = .any, ruled: bool = false, kept: bool = false };

fn send(connection: anytype, kept: bool, sql: []const u8, params: []const pg_wire.QueryParam) Error!pg_wire.QueryResult {
    if (kept and @hasDecl(@TypeOf(connection.*), "queryKeptWithin")) return connection.queryKeptWithin(sql, params);
    return connection.query(sql, params);
}

fn prepareWrite(a: std.mem.Allocator, operation: *const ndc_ir.MutationOperation, schema_model: *const schema.SchemaModel, max_answer_bytes: usize, attempt: *Attempt) Error!Write {
    const rendered = try sql_gen.generateMutationIn(attempt.order, a, operation, schema_model);
    attempt.ruled = attempt.ruled or rendered.ruled;
    const params = try a.alloc(pg_wire.QueryParam, rendered.params.len);
    for (rendered.params, 0..) |value, i| params[i] = try toQueryParam(a, value);

    const reads = try prepareReads(a, operation, schema_model, max_answer_bytes, attempt);
    return .{ .sql = try sql_gen.bounded(a, rendered, max_answer_bytes), .params = params, .reads = reads, .kept = attempt.kept };
}

fn prepareReads(a: std.mem.Allocator, operation: *const ndc_ir.MutationOperation, schema_model: *const schema.SchemaModel, max_answer_bytes: usize, attempt: *Attempt) Error![]const Read {
    const reads = try a.alloc(Read, operation.returning.len);
    for (operation.returning, reads) |returning, *read| {
        const query = try sql_gen.generateIn(attempt.order, a, returning.query, schema_model);
        attempt.ruled = attempt.ruled or query.ruled;
        const bound = try a.alloc(pg_wire.QueryParam, query.params.len);
        var rows: std.ArrayListUnmanaged(usize) = .empty;
        for (query.params, 0..) |value, i| {
            if (value == .written_rows) try rows.append(a, i);
            bound[i] = try toQueryParam(a, value);
        }
        read.* = .{ .key = returning.key, .sql = try sql_gen.bounded(a, query, max_answer_bytes), .params = bound, .rows = rows.items, .kept = attempt.kept };
    }
    return reads;
}

/// What `query` reads over `rows`, JSON rows of its collection: the row set a
/// `returning` selection gets of the rows a write made.
pub fn runOverRows(
    a: std.mem.Allocator,
    connection: anytype,
    query: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
    rows: []const u8,
) Error!std.json.Value {
    const rendered = try sql_gen.generate(a, query, schema_model);
    const params = try a.alloc(pg_wire.QueryParam, rendered.params.len);
    for (rendered.params, params) |value, *param|
        param.* = if (value == .written_rows) .{ .text = rows } else try toQueryParam(a, value);
    var result = try connection.query(try sql_gen.bounded(a, rendered, connection.max_answer_bytes), params);
    defer result.deinit();
    return ndc_ir.numbers.parseStored(a, try resultText(&result));
}

/// Renders every operation before the transaction opens, so a request with one
/// invalid operation never touches the database.
fn prepareStatements(a: std.mem.Allocator, request: *const ndc_ir.MutationRequest, schema_model: *const schema.SchemaModel, max_answer_bytes: usize, procedures: []const Procedure, attempt: *Attempt) Error![]const Statement {
    const statements = try a.alloc(Statement, request.operations.len);
    for (request.operations, statements) |*operation, *statement| {
        if (findProcedure(procedures, operation.name)) |procedure| {
            statement.* = .{ .procedure = procedure };
        } else if (operation.call) |query| {
            const rendered = try sql_gen.generateIn(attempt.order, a, query, schema_model);
            attempt.ruled = attempt.ruled or rendered.ruled;
            const params = try a.alloc(pg_wire.QueryParam, rendered.params.len);
            for (rendered.params, params) |value, *param| param.* = try toQueryParam(a, value);
            statement.* = .{ .call = .{ .key = operation.name, .sql = try sql_gen.bounded(a, rendered, max_answer_bytes), .params = params, .rows = &.{}, .kept = attempt.kept } };
        } else if (operation.nested != null) {
            statement.* = .{ .nested = try prepareReads(a, operation, schema_model, max_answer_bytes, attempt) };
        } else if (operation.batch) |batch| {
            const writes = try a.alloc(Write, batch.len);
            for (batch, writes) |*entry, *write| write.* = try prepareWrite(a, entry, schema_model, max_answer_bytes, attempt);
            statement.* = .{ .batch = writes };
        } else {
            statement.* = .{ .sql = try prepareWrite(a, operation, schema_model, max_answer_bytes, attempt) };
        }
    }
    return statements;
}

fn resultText(result: *const pg_wire.QueryResult) Error![]const u8 {
    if (result.rows.len != 1 or result.rows[0].columns.len != 1) return Error.UnexpectedResultShape;
    return result.rows[0].columns[0] orelse Error.ResultTooLarge;
}

/// One write's result document, refused if its check failed.
fn runWrite(a: std.mem.Allocator, connection: anytype, operation: *const ndc_ir.MutationOperation, write: Write) Error!std.json.Value {
    var result = try send(connection, write.kept, write.sql, write.params);
    defer result.deinit();
    var decoded = try ndc_ir.numbers.parseStored(a, try resultText(&result));
    if (operation.post_check != null) {
        if (decoded != .object) return Error.UnexpectedResultShape;
        const checked = decoded.object.fetchOrderedRemove("policy_ok") orelse return Error.UnexpectedResultShape;
        if (checked.value != .bool or !checked.value.bool) return Error.WriteCheckFailed;
    }
    return decoded;
}

/// Replaces the written rows a result carries with what its returning
/// selections read from them, under `returned`.
fn readWritten(a: std.mem.Allocator, connection: anytype, decoded: *std.json.Value, reads: []const Read) Error!void {
    if (reads.len == 0) return;
    if (decoded.* != .object) return Error.UnexpectedResultShape;
    const rows = decoded.object.fetchOrderedRemove("rows") orelse return Error.UnexpectedResultShape;
    if (rows.value != .string) return Error.UnexpectedResultShape;
    var returned: std.json.ObjectMap = .empty;
    for (reads) |read| {
        const params = try a.dupe(pg_wire.QueryParam, read.params);
        for (read.rows) |position| params[position] = .{ .text = rows.value.string };
        var row_set = try send(connection, read.kept, read.sql, params);
        defer row_set.deinit();
        try returned.put(a, read.key, try ndc_ir.numbers.parseStored(a, try resultText(&row_set)));
    }
    try decoded.object.put(a, "returned", .{ .object = returned });
}

fn executeWrite(a: std.mem.Allocator, connection: anytype, operation: *const ndc_ir.MutationOperation, write: Write) Error!std.json.Value {
    var decoded = try runWrite(a, connection, operation, write);
    try readWritten(a, connection, &decoded, write.reads);
    return decoded;
}

/// What a nested insert has written so far.
const Written = struct {
    a: std.mem.Allocator,
    model: *const schema.SchemaModel,
    max_answer_bytes: usize,
    max_rows: usize,
    attempt: *Attempt,
    affected: usize = 0,

    /// Writes `row` and everything linked to it, returning its own result and
    /// the row itself, if one was written and something needs it.
    fn insert(self: *Written, connection: anytype, row: *const ndc_ir.InsertRow, keys: std.json.ObjectMap) Error!struct { result: std.json.Value, row: ?std.json.ObjectMap } {
        const a = self.a;
        var values = try keys.clone(a);
        for (row.before) |link| for (link.rows) |*parent| {
            const written = try self.insert(connection, parent, .empty);
            try copyKeys(a, &values, link.keys, written.row orelse return Error.NestedInsertWroteNothing);
        };

        var operation = row.insert;
        const given = operation.arguments.get("objects") orelse return Error.UnexpectedResultShape;
        if (given != .array or given.array.items.len == 0) return Error.UnexpectedResultShape;
        var records: std.json.Array = .init(a);
        for (given.array.items) |item| {
            if (item != .object) return Error.UnexpectedResultShape;
            var record = try item.object.clone(a);
            for (values.keys(), values.values()) |column, value| {
                // The caller gave none, or planning refused it. What the role presets,
                // or the tenant, holds for both rows: a link may say the same again.
                if (record.get(column)) |preset| if (!sameKey(self.model, operation.name["insert_".len..], column, preset, value)) return Error.LinkedColumnAssigned;
                try record.put(a, column, value);
            }
            try records.append(.{ .object = record });
        }
        operation.arguments = try operation.arguments.clone(a);
        try operation.arguments.put(a, "objects", .{ .array = records });

        const rendered = try sql_gen.generateMutationIn(self.attempt.order, a, &operation, self.model);
        self.attempt.ruled = self.attempt.ruled or rendered.ruled;
        const params = try a.alloc(pg_wire.QueryParam, rendered.params.len);
        for (rendered.params, 0..) |value, i| params[i] = try toQueryParam(a, value);
        const write: Write = .{ .sql = try sql_gen.bounded(a, rendered, self.max_answer_bytes), .params = params, .kept = self.attempt.kept };
        const result = try runWrite(a, connection, &operation, write);
        try countWritten(&self.affected, result, self.max_rows);

        if (!operation.wants_rows) return .{ .result = result, .row = null };
        if (result != .object) return Error.UnexpectedResultShape;
        const rows = result.object.get("rows") orelse return Error.UnexpectedResultShape;
        if (rows != .string) return Error.UnexpectedResultShape;
        // Numbers stay as text: a key may not fit a float.
        const decoded = try std.json.parseFromSliceLeaky(std.json.Value, a, rows.string, .{ .allocate = .alloc_always, .parse_numbers = false });
        if (decoded != .array or decoded.array.items.len > 1) return Error.UnexpectedResultShape;
        const written: ?std.json.ObjectMap = if (decoded.array.items.len == 1) decoded.array.items[0].object else null;

        for (row.after) |link| {
            if (link.rows.len == 0) continue;
            var copied: std.json.ObjectMap = .empty;
            try copyKeys(a, &copied, link.keys, written orelse return Error.NestedInsertWroteNothing);
            for (link.rows) |*child| _ = try self.insert(connection, child, copied);
        }
        return .{ .result = result, .row = written };
    }
};

/// Whether two values of `column` are one: a session gives text for a number,
/// and either case of a UUID.
fn sameKey(model: *const schema.SchemaModel, collection: []const u8, column: []const u8, one: std.json.Value, other: std.json.Value) bool {
    const found = model.collections.get(collection) orelse return false;
    const field = (model.object_types.get(found.object_type) orelse return false).fields.get(column) orelse return false;
    var buffers: [2][24]u8 = undefined;
    const left = scalarText(&buffers[0], one) orelse return false;
    const right = scalarText(&buffers[1], other) orelse return false;
    return if (std.mem.eql(u8, field.scalar_type, "uuid")) std.ascii.eqlIgnoreCase(left, right) else std.mem.eql(u8, left, right);
}

/// The text a scalar is sent as.
fn scalarText(buffer: *[24]u8, value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string, .number_string => |text| text,
        .integer => |number| std.fmt.bufPrint(buffer, "{d}", .{number}) catch unreachable,
        .bool => |held| if (held) "true" else "false",
        else => null,
    };
}

fn copyKeys(a: std.mem.Allocator, into: *std.json.ObjectMap, keys: []const ndc_ir.InsertLink.Key, row: std.json.ObjectMap) Error!void {
    for (keys) |key| {
        const value = row.get(key.from) orelse return Error.UnexpectedResultShape;
        try into.put(a, key.to, switch (value) {
            .number_string => |text| .{ .string = text },
            else => value,
        });
    }
}

/// One result for all the top rows of a nested insert.
fn executeNested(a: std.mem.Allocator, connection: anytype, operation: *const ndc_ir.MutationOperation, reads: []const Read, model: *const schema.SchemaModel, attempt: *Attempt) Error!std.json.Value {
    var written: Written = .{ .a = a, .model = model, .max_answer_bytes = connection.max_answer_bytes, .max_rows = connection.max_written_rows, .attempt = attempt };
    var returning: std.json.Array = .init(a);
    var rows: std.ArrayListUnmanaged(u8) = .empty;
    try rows.append(a, '[');
    for (operation.nested.?) |*row| {
        const result = (try written.insert(connection, row, .empty)).result.object;
        if (result.get("returning")) |value| try returning.appendSlice(value.array.items);
        const text = std.mem.trim(u8, result.get("rows").?.string, " \n");
        const inner = text[1 .. text.len - 1];
        if (inner.len == 0) continue;
        if (rows.items.len > 1) try rows.append(a, ',');
        try rows.appendSlice(a, inner);
        if (rows.items.len > connection.max_answer_bytes) return Error.ResultTooLarge;
    }
    try rows.append(a, ']');

    var out: std.json.ObjectMap = .empty;
    try out.put(a, "affected_rows", .{ .integer = @intCast(written.affected) });
    if (operation.fields != null) try out.put(a, "returning", .{ .array = returning });
    try out.put(a, "rows", .{ .string = rows.items });
    var decoded: std.json.Value = .{ .object = out };
    try readWritten(a, connection, &decoded, reads);
    if (reads.len == 0) _ = decoded.object.orderedRemove("rows");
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
    var attempt: Attempt = .{};
    const write = try prepareWrite(arena, operation, schema_model, transaction.max_answer_bytes, &attempt);
    return executeWrite(arena, transaction, operation, write) catch |err| {
        if (err == error.WriteCheckFailed) transaction.failed = err;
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
    schema_model: *const schema.SchemaModel,
    attempt: *Attempt,
) Error!std.json.Array {
    var results = try std.json.Array.initCapacity(ha, request.operations.len);
    var written: usize = 0;
    for (request.operations, statements) |*operation, prepared| {
        switch (prepared) {
            .sql => |write| {
                const decoded = try executeWrite(ha, connection, operation, write);
                try countWritten(&written, decoded, connection.max_written_rows);
                try results.append(decoded);
            },
            .nested => |reads| {
                const decoded = try executeNested(ha, connection, operation, reads, schema_model, attempt);
                try countWritten(&written, decoded, connection.max_written_rows);
                try results.append(decoded);
            },
            .batch => |writes| {
                var batch = try std.json.Array.initCapacity(ha, writes.len);
                for (operation.batch.?, writes) |*entry, write| {
                    const decoded = try executeWrite(ha, connection, entry, write);
                    try countWritten(&written, decoded, connection.max_written_rows);
                    try batch.append(decoded);
                }
                try results.append(.{ .array = batch });
            },
            .call => |read| {
                var row_set = try send(connection, read.kept, read.sql, read.params);
                defer row_set.deinit();
                try results.append(try ndc_ir.numbers.parseStored(ha, try resultText(&row_set)));
            },
            .procedure => |procedure| {
                var transaction = transactionOn(@TypeOf(connection), connection);
                try results.append(try procedure.invoke(procedure.context, ha, &transaction, operation));
            },
        }
    }
    return results;
}

fn countWritten(written: *usize, decoded: std.json.Value, limit: usize) Error!void {
    if (decoded != .object) return;
    const affected = decoded.object.get("affected_rows") orelse return;
    if (affected != .integer or affected.integer < 0) return Error.UnexpectedResultShape;
    written.* +|= @intCast(affected.integer);
    if (written.* > limit) return Error.ResultTooLarge;
}

fn makeReadOnly(connection: anytype) Error!void {
    // The SELECT takes the snapshot, after which the mode cannot be changed back.
    for ([_][]const u8{ "SET TRANSACTION READ ONLY", "SELECT 1" }) |statement| {
        var result = try connection.query(statement, &.{});
        result.deinit();
    }
}

/// Local to the transaction, so it never reaches the connection's next user.
fn bindSession(connection: anytype, variables: []const u8) Error!void {
    var result = try connection.query("SELECT set_config('hasura.user', $1, true)", &.{.{ .text = variables }});
    result.deinit();
}

/// Asked inside each write's transaction, so a server left behind by a move or
/// a later epoch writes nothing. The lock, held to COMMIT, makes setup wait for
/// writes already past the check; the check is a statement of its own to see
/// what setup committed while this one waited.
fn checkPlacement(connection: anytype, schema_model: *const schema.SchemaModel) Error!void {
    const fence = schema_model.fence orelse return;
    var held = try connection.query("SELECT pg_advisory_xact_lock_shared(" ++ @import("root.zig").placement_lock ++ ")", &.{});
    held.deinit();
    var buffer: [24]u8 = undefined;
    var result = try connection.query("SELECT pggql_control.serves($1, $2, $3::bigint)", &.{
        .{ .text = fence.scope }, .{ .text = fence.tenant }, .{ .text = std.fmt.bufPrint(&buffer, "{d}", .{fence.epoch}) catch unreachable },
    });
    defer result.deinit();
    if (result.rows.len != 1 or !std.mem.eql(u8, result.rows[0].columns[0] orelse "f", "t")) return error.StalePlacement;
}

/// Asked before a mutation that leaves the database, to a handler or a remote
/// service. A call cannot be held to the transaction, so this refuses a server
/// already behind and no more.
pub fn placed(connection: anytype, schema_model: *const schema.SchemaModel) Error!void {
    try connection.begin();
    defer rollbackQuietly(connection);
    try checkPlacement(connection, schema_model);
}

/// A failed rollback keeps the original error; the connection is then not
/// idle and the pool discards it.
fn rollbackQuietly(connection: anytype) void {
    // A rejected COMMIT has already ended the transaction.
    if (connection.isIdle()) return;
    connection.rollback() catch |err| log.warn("rollback failed trace={s}: {t}", .{ pg_wire.trace.id(), err });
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
    // A command may have done more than its transaction undid: it runs once.
    var attempt: Attempt = .{ .kept = procedures.len == 0 };
    return attemptTransaction(allocator, connection, request, schema_model, procedures, read_only, &attempt) catch |err| {
        if (procedures.len != 0 or err != error.ServerError or !connection.isIdle()) return err;
        // Connections of the simulator report no SQLSTATE, so never pass this.
        if (!pg_wire.Connection.mayBeStale() and !(attempt.ruled and @import("run.zig").failedOnValue(err, false))) return err;
        pg_wire.trace.recovered();
        attempt.order = .rule_first;
        attempt.kept = false;
        return attemptTransaction(allocator, connection, request, schema_model, procedures, read_only, &attempt);
    };
}

fn attemptTransaction(
    allocator: std.mem.Allocator,
    connection: anytype,
    request: *const ndc_ir.MutationRequest,
    schema_model: *const schema.SchemaModel,
    procedures: []const Procedure,
    read_only: bool,
    attempt: *Attempt,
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

    const statements = try prepareStatements(a, request, schema_model, connection.max_answer_bytes, procedures, attempt);
    // Allocated before the transaction: nothing may fail after COMMIT.
    var response_obj: std.json.ObjectMap = .empty;
    try response_obj.ensureTotalCapacity(ha, 1);

    try connection.begin();
    if (!read_only) checkPlacement(connection, schema_model) catch |err| {
        rollbackQuietly(connection);
        return err;
    };
    if (read_only) makeReadOnly(connection) catch |err| {
        rollbackQuietly(connection);
        return err;
    };

    if (request.session) |variables| bindSession(connection, variables) catch |err| {
        rollbackQuietly(connection);
        return err;
    };

    const results = executeOperations(ha, connection, request, statements, schema_model, attempt) catch |err| {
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

test "a link may only say again what is preset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fields: std.StringArrayHashMapUnmanaged(schema.ObjectField) = .empty;
    for ([_][2][]const u8{ .{ "n", "Int" }, .{ "u", "uuid" }, .{ "t", "String" } }) |field| try fields.put(a, field[0], .{ .scalar_type = field[1], .nullable = false });
    var model: schema.SchemaModel = .{};
    try model.object_types.put(a, "row", .{ .fields = fields });
    try model.collections.put(a, "row", .{ .object_type = "row", .db_schema = "public", .db_table = "row" });
    const cases = [_]struct { []const u8, std.json.Value, std.json.Value, bool }{
        .{ "n", .{ .string = "7" }, .{ .string = "7" }, true },
        .{ "n", .{ .integer = 7 }, .{ .string = "7" }, true },
        .{ "n", .{ .integer = 7 }, .{ .string = "8" }, false },
        .{ "u", .{ .string = "AB" }, .{ .string = "ab" }, true },
        .{ "t", .{ .string = "AB" }, .{ .string = "ab" }, false },
        .{ "t", .null, .null, false },
        .{ "missing", .{ .string = "a" }, .{ .string = "a" }, false },
    };
    for (cases) |case| try std.testing.expectEqual(case[3], sameKey(&model, "row", case[0], case[1], case[2]));
}
