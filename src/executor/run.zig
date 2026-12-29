const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const sql_gen = @import("sql_gen");
const pg_wire = @import("pg_wire");

pub const Error = sql_gen.Error || pg_wire.Error || std.mem.Allocator.Error ||
    std.json.ParseError(std.json.Scanner) || error{ UnexpectedResultShape, UnboundVariable, UnsupportedVariableValue };

/// A parameter as `pg_wire` sends it. A variable has no value here: `run` was
/// given a query that needs `runWithVariables`.
pub fn toQueryParam(value: sql_gen.ast.Value) error{UnboundVariable}!pg_wire.QueryParam {
    return switch (value) {
        .null_ => .null_,
        .text => |text| .{ .text = text },
        .variable, .written_rows, .geo => error.UnboundVariable,
    };
}

/// As `toQueryParam`, with a variable read from `variables` and encoded as a
/// value written in the query is.
fn resolveQueryParam(allocator: std.mem.Allocator, value: sql_gen.ast.Value, variables: *const ndc_ir.VariableSet) Error!pg_wire.QueryParam {
    if (value != .variable) return toQueryParam(value);
    const given = variables.get(value.variable.name) orelse return Error.UnboundVariable;
    return toQueryParam(sql_gen.columnValue(allocator, value.variable.type, given) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => Error.UnsupportedVariableValue,
    });
}

/// Executes already-rendered SQL with the given bound params and decodes the
/// single JSON column every generated statement returns into one NDC RowSet
/// value (`{"rows": [...], "aggregates": {...}}` -- see
/// docs/decisions/0003-json-shaping-sql-in-generator.md and
/// docs/decisions/0008-aggregate-rendering.md). `allocator` owns the decoded
/// value's memory (expected to be an arena the caller controls).
fn executeAndDecodeOne(
    allocator: std.mem.Allocator,
    connection: anytype,
    sql: []const u8,
    params: []const pg_wire.QueryParam,
) !std.json.Value {
    var result = try connection.query(sql, params);
    defer result.deinit();
    return decodeRowSet(allocator, &result);
}

fn decodeRowSet(allocator: std.mem.Allocator, result: *pg_wire.QueryResult) Error!std.json.Value {
    return ndc_ir.numbers.parseStored(allocator, try rowSetText(result));
}

fn rowSetText(result: *const pg_wire.QueryResult) Error![]const u8 {
    if (result.rows.len != 1 or result.rows[0].columns.len != 1) return Error.UnexpectedResultShape;
    // `sql_gen.bounded` answers NULL for an oversized result.
    return result.rows[0].columns[0] orelse Error.ResultTooLarge;
}

/// `run` inside a command's transaction. `arena` owns the returned row set.
pub fn runInTransaction(
    arena: std.mem.Allocator,
    transaction: *@import("mutation.zig").Transaction,
    query: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
) !std.json.Value {
    const rendered = try sql_gen.generate(arena, query, schema_model);
    const params = try arena.alloc(pg_wire.QueryParam, rendered.params.len);
    const none: ndc_ir.VariableSet = .{};
    for (rendered.params, params) |value, *param| param.* = try resolveQueryParam(arena, value, &none);
    const sql = try sql_gen.bounded(arena, rendered, transaction.max_answer_bytes);
    const row_set = try executeAndDecodeOne(arena, transaction, sql, params);
    var budget = transaction.max_result_rows;
    try countRows(query, row_set, &budget);
    return row_set;
}

/// Charges every returned row, at every nesting level, against one budget.
fn countRows(query: *const ndc_ir.Query, row_set: std.json.Value, budget: *usize) error{ResultTooLarge}!void {
    return chargeRows(query, row_set.object.get("rows") orelse return, budget);
}

fn chargeNested(query: *const ndc_ir.Query, bare: bool, answered: std.json.Value, budget: *usize) error{ResultTooLarge}!void {
    if (bare) return chargeRows(query, answered, budget);
    if (answered == .object) try countRows(query, answered, budget);
}

/// `answered` is a list of rows, or one.
fn chargeRows(query: *const ndc_ir.Query, answered: std.json.Value, budget: *usize) error{ResultTooLarge}!void {
    const rows: []const std.json.Value = switch (answered) {
        .array => |array| array.items,
        .object => &.{answered},
        else => return,
    };
    if (rows.len > budget.*) return error.ResultTooLarge;
    budget.* -= rows.len;
    var fields = query.fields.iterator();
    while (fields.next()) |field| switch (field.value_ptr.*) {
        .relationship => |relationship| for (rows) |row| {
            const child = row.object.get(field.key_ptr.*) orelse continue;
            try chargeNested(relationship.query, relationship.bare, child, budget);
        },
        .computed => |computed| if (computed.query) |nested| for (rows) |row| {
            const child = row.object.get(field.key_ptr.*) orelse continue;
            try chargeNested(nested, computed.bare, child, budget);
        },
        else => {},
    };
}

/// Runs an ndc_ir.Query end to end: translate to SQL (sql_gen), execute over
/// the wire (pg_wire), and decode the result (see `executeAndDecodeOne`).
///
/// Returns the full NDC `QueryResponse` shape: a JSON *array* of RowSets (see
/// docs/decisions/0005-query-response-array-of-rowsets.md) -- exactly one
/// element for this entry point; see `runWithVariables` for N variable sets
/// producing N elements from the same rendered SQL.
///
/// The returned `std.json.Parsed` owns its own memory; the caller calls
/// `.deinit()` on it.
pub fn run(
    allocator: std.mem.Allocator,
    connection: *pg_wire.Connection,
    query: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
) Error!std.json.Parsed(std.json.Value) {
    var answer = try ask(allocator, connection, query, schema_model);
    defer answer.deinit();
    return answer.decode(allocator);
}

/// One query's answer as PostgreSQL wrote it, for a caller that may not need
/// it decoded.
pub const Answer = struct {
    result: pg_wire.QueryResult,
    connection: *pg_wire.Connection,
    query: *const ndc_ir.Query,

    pub fn deinit(self: *Answer) void {
        self.result.deinit();
    }

    /// The row set. Valid until `deinit`.
    pub fn text(self: *const Answer) Error![]const u8 {
        return rowSetText(&self.result);
    }

    /// Counts rows read without `decode`. False, and nothing counted, if there
    /// are more than may be returned.
    pub fn charge(self: *Answer, rows: usize) bool {
        const budget = if (self.connection.row_budget) |*shared| shared else return rows <= self.connection.max_result_rows;
        if (rows > budget.*) return false;
        budget.* -= rows;
        return true;
    }

    /// As `run` returns it.
    pub fn decode(self: *Answer, allocator: std.mem.Allocator) Error!std.json.Parsed(std.json.Value) {
        const heap_arena = try allocator.create(std.heap.ArenaAllocator);
        heap_arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer {
            heap_arena.deinit();
            allocator.destroy(heap_arena);
        }
        const row_set = try decodeRowSet(heap_arena.allocator(), &self.result);
        var own_budget = self.connection.max_result_rows;
        try countRows(self.query, row_set, if (self.connection.row_budget) |*shared| shared else &own_budget);

        var response_array = std.json.Array.init(heap_arena.allocator());
        try response_array.append(row_set);
        return .{ .arena = heap_arena, .value = .{ .array = response_array } };
    }
};

/// Whether PostgreSQL may have failed on what one row holds. It may be a row that the
/// caller's role hides, so the statement is then asked again with the rule first.
/// `raised`: also where SQL of the application's own raised it.
pub fn failedOnValue(err: anyerror, raised: bool) bool {
    if (err != error.ServerError) return false;
    const state = pg_wire.trace.sqlstate() orelse return false;
    if (raised and std.mem.eql(u8, state[0..2], "P0")) return true;
    // Data, cardinality, functions, and `XX000`, which PostGIS has for everything.
    for ([_]*const [2]u8{ "22", "21", "38", "39", "XX" }) |class| if (std.mem.eql(u8, state[0..2], class)) return true;
    return false;
}

/// Runs the statement `query` becomes and leaves its answer as text.
pub fn ask(
    allocator: std.mem.Allocator,
    connection: *pg_wire.Connection,
    query: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
) Error!Answer {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rendered = try sql_gen.generate(a, query, schema_model);

    const params = try a.alloc(pg_wire.QueryParam, rendered.params.len + 1);
    for (rendered.params, params[0..rendered.params.len]) |value, *param| param.* = try toQueryParam(value);
    params[rendered.params.len] = .{ .text = try std.fmt.allocPrint(a, "{d}", .{connection.byte_budget orelse connection.max_answer_bytes}) };

    var result = connection.queryKept(try sql_gen.boundedByParam(a, rendered), params) catch |err| again: {
        if (!rendered.ruled or !connection.isIdle() or !failedOnValue(err, true)) return err;
        const ordered = try sql_gen.generateIn(.rule_first, a, query, schema_model);
        // The same values in the same places: only what joins them differs.
        std.debug.assert(ordered.params.len == rendered.params.len);
        pg_wire.trace.recovered();
        break :again try connection.query(try sql_gen.boundedByParam(a, ordered), params);
    };
    errdefer result.deinit();
    if (connection.byte_budget) |*left| left.* -|= (try rowSetText(&result)).len;
    return .{ .result = result, .connection = connection, .query = query };
}

pub const Explained = struct { sql: []const u8, plan: []const u8 };

/// The statement a query becomes and how Postgres would run it, without
/// running it. Both are allocated in `arena`.
pub fn explain(
    arena: std.mem.Allocator,
    connection: *pg_wire.Connection,
    query: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
) Error!Explained {
    const rendered = try sql_gen.generate(arena, query, schema_model);
    const params = try arena.alloc(pg_wire.QueryParam, rendered.params.len);
    for (rendered.params, params) |value, *param| param.* = try toQueryParam(value);
    var found = try connection.query(try std.mem.concat(arena, u8, &.{ "EXPLAIN (FORMAT JSON) ", rendered.sql }), params);
    defer found.deinit();
    return .{ .sql = rendered.sql, .plan = try arena.dupe(u8, found.rows[0].columns[0].?) };
}

/// Renders `query` to SQL exactly once, prepares it server-side once (the
/// unnamed prepared statement, parsed a single time), then executes it once
/// per entry in `variable_sets`, resolving each `variable_ref` against that
/// set's values -- one connection throughout, no re-parsing (client- or
/// server-side) or re-rendering per set. This is the prepared-statement
/// upgrade docs/decisions/0009-query-variables.md anticipated, with the
/// contract unchanged.
///
/// Returns one NDC RowSet per variable set, in order, as the QueryResponse array.
pub fn runWithVariables(
    allocator: std.mem.Allocator,
    connection: *pg_wire.Connection,
    query: *const ndc_ir.Query,
    schema_model: *const schema.SchemaModel,
    variable_sets: []const ndc_ir.VariableSet,
) Error!std.json.Parsed(std.json.Value) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rendered = try sql_gen.generate(a, query, schema_model);

    const heap_arena = try allocator.create(std.heap.ArenaAllocator);
    heap_arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        heap_arena.deinit();
        allocator.destroy(heap_arena);
    }
    const ha = heap_arena.allocator();

    const prepared = try connection.prepare(try sql_gen.bounded(a, rendered, connection.max_answer_bytes));
    var own_budget = connection.max_result_rows;
    const budget = if (connection.row_budget) |*shared| shared else &own_budget;

    var bytes: usize = 0;
    var response_array = try std.json.Array.initCapacity(ha, variable_sets.len);
    for (variable_sets) |*variables| {
        const params = try a.alloc(pg_wire.QueryParam, rendered.params.len);
        for (rendered.params, 0..) |value, i| params[i] = try resolveQueryParam(a, value, variables);

        var result = try prepared.query(params);
        defer result.deinit();
        bytes += (try rowSetText(&result)).len;
        if (bytes > connection.max_answer_bytes) return Error.ResultTooLarge;
        const row_set = try decodeRowSet(ha, &result);
        try countRows(query, row_set, budget);
        try response_array.append(row_set);
    }

    return .{ .arena = heap_arena, .value = .{ .array = response_array } };
}

fn boundTo(arena: std.mem.Allocator, column: schema.ObjectField, json: []const u8) !?[]const u8 {
    var variables: ndc_ir.VariableSet = .{};
    try variables.put(arena, "given", try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}));
    return switch (try resolveQueryParam(arena, .{ .variable = &.{ .name = "given", .type = column } }, &variables)) {
        .null_ => null,
        .text => |text| text,
    };
}

test "a variable is bound as a value of its type is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text: schema.ObjectField = .{ .scalar_type = "String", .nullable = false };
    const texts: schema.ObjectField = .{ .scalar_type = "String", .array = true, .nullable = false };
    const document: schema.ObjectField = .{ .scalar_type = "jsonb", .nullable = false };
    const documents: schema.ObjectField = .{ .scalar_type = "jsonb", .array = true, .nullable = false };
    for ([_]struct { schema.ObjectField, []const u8, []const u8 }{
        .{ text, "1", "1" },
        .{ text, "true", "t" },
        .{ text, "\"hello\"", "hello" },
        .{ texts, "[\"plain\", \"with \\\"quotes\\\" and \\\\slash\", 42, null, true]", "{\"plain\",\"with \\\"quotes\\\" and \\\\slash\",\"42\",NULL,\"t\"}" },
        .{ texts, "\"{a,b}\"", "{a,b}" },
        .{ document, "\"plain text\"", "\"plain text\"" },
        .{ documents, "[\"plain text\", {\"tag\": true}]", "{\"\\\"plain text\\\"\",\"{\\\"tag\\\":true}\"}" },
    }) |case| try std.testing.expectEqualStrings(case[2], (try boundTo(a, case[0], case[1])).?);
    try std.testing.expectEqual(null, try boundTo(a, text, "null"));
    for ([_]struct { schema.ObjectField, []const u8 }{ .{ texts, "1" }, .{ texts, "[[]]" }, .{ texts, "[{}]" }, .{ text, "{}" } }) |case|
        try std.testing.expectError(Error.UnsupportedVariableValue, boundTo(a, case[0], case[1]));
}

test "a variable that no set gives is refused" {
    const missing: sql_gen.ast.Value = .{ .variable = &.{ .name = "missing", .type = .{ .scalar_type = "Int", .nullable = false } } };
    try std.testing.expectError(Error.UnboundVariable, toQueryParam(missing));
    try std.testing.expectError(Error.UnboundVariable, resolveQueryParam(std.testing.allocator, missing, &.{}));
}
