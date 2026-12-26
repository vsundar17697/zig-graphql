const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const sql_gen = @import("sql_gen");
const pg_wire = @import("pg_wire");
const pg_array = sql_gen.pg_array;

pub const Error = sql_gen.Error || pg_wire.Error || std.mem.Allocator.Error ||
    std.json.ParseError(std.json.Scanner) || error{ UnexpectedResultShape, UnboundVariable, UnsupportedVariableValue };

/// Maps sql_gen's bindable Value to pg_wire's text-format QueryParam. This
/// mapping is the reason `executor` is allowed to depend on both `sql_gen`
/// and `pg_wire` when neither of those may depend on each other directly
/// (see docs/architecture.md). `variable_ref` reaching here means `run` (the
/// no-variables entry point) was given a query that actually needs variables
/// -- see docs/decisions/0009-query-variables.md.
pub fn toQueryParam(allocator: std.mem.Allocator, value: sql_gen.ast.Value) Error!pg_wire.QueryParam {
    return switch (value) {
        .null_ => .null_,
        .boolean => |b| .{ .text = if (b) "t" else "f" },
        .integer => |i| .{ .text = try std.fmt.allocPrint(allocator, "{d}", .{i}) },
        .float => |f| .{ .text = try std.fmt.allocPrint(allocator, "{d}", .{f}) },
        .text => |t| .{ .text = t },
        .variable_ref, .array_variable_ref, .typed_variable_ref, .written_rows, .geo => Error.UnboundVariable,
    };
}

/// Renders one JSON scalar to the text encoding Postgres expects for a bound
/// parameter; JSON null maps to Zig null. Shared between scalar variable
/// resolution and array-element encoding so the two encodings can never
/// drift apart. Nested arrays/objects are rejected -- NDC variable values
/// are scalars or flat scalar arrays, nothing deeper.
fn jsonScalarText(allocator: std.mem.Allocator, value: std.json.Value) Error!?[]const u8 {
    return switch (value) {
        .null => null,
        .bool => |b| if (b) "t" else "f",
        .integer => |i| try std.fmt.allocPrint(allocator, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(allocator, "{d}", .{f}),
        .string => |s| s,
        .number_string => |s| s,
        .array, .object => Error.UnsupportedVariableValue,
    };
}

/// Resolves a `variable_ref`/`array_variable_ref` against one VariableSet's
/// JSON value into a bindable QueryParam; every other Value variant passes
/// through `toQueryParam` unchanged (a variable set only needs to supply
/// values for the columns that actually reference variables). An array
/// variable binds as a single Postgres array-literal text parameter (see
/// pg_array.zig), which `= ANY($N)` consumes server-side.
fn resolveQueryParam(allocator: std.mem.Allocator, value: sql_gen.ast.Value, variables: *const ndc_ir.VariableSet) Error!pg_wire.QueryParam {
    return switch (value) {
        .variable_ref => |name| blk: {
            const json_value = variables.get(name) orelse return Error.UnboundVariable;
            const text = (try jsonScalarText(allocator, json_value)) orelse break :blk .null_;
            break :blk .{ .text = text };
        },
        .typed_variable_ref => |ref| blk: {
            const json = variables.get(ref.name) orelse return Error.UnboundVariable;
            const text = switch (ref.encoding) {
                .jsonb => if (json == .null) break :blk .null_ else try std.json.Stringify.valueAlloc(allocator, json, .{}),
                .text => if (json == .string) json.string else return Error.UnsupportedVariableValue,
                .text_array, .jsonb_array => inner: {
                    if (json != .array) return Error.UnsupportedVariableValue;
                    const elements = try allocator.alloc(?[]const u8, json.array.items.len);
                    for (json.array.items, elements) |item, *element| {
                        element.* = if (ref.encoding == .jsonb_array)
                            if (item == .null) null else try std.json.Stringify.valueAlloc(allocator, item, .{})
                        else if (item == .string)
                            item.string
                        else
                            return Error.UnsupportedVariableValue;
                    }
                    break :inner try pg_array.encodeLiteral(allocator, elements);
                },
            };
            break :blk .{ .text = text };
        },
        .array_variable_ref => |name| blk: {
            const json_value = variables.get(name) orelse return Error.UnboundVariable;
            const array = switch (json_value) {
                .array => |a| a,
                else => return Error.UnsupportedVariableValue,
            };
            const elements = try allocator.alloc(?[]const u8, array.items.len);
            for (array.items, 0..) |item, i| elements[i] = try jsonScalarText(allocator, item);
            break :blk .{ .text = try pg_array.encodeLiteral(allocator, elements) };
        },
        else => try toQueryParam(allocator, value),
    };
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
    const rows = switch (row_set.object.get("rows") orelse return) {
        .array => |array| array.items,
        else => return,
    };
    if (rows.len > budget.*) return error.ResultTooLarge;
    budget.* -= rows.len;
    var fields = query.fields.iterator();
    while (fields.next()) |field| switch (field.value_ptr.*) {
        .relationship => |relationship| for (rows) |row| {
            const child = row.object.get(field.key_ptr.*) orelse continue;
            if (child == .object) try countRows(relationship.query, child, budget);
        },
        .computed => |computed| if (computed.query) |nested| for (rows) |row| {
            const child = row.object.get(field.key_ptr.*) orelse continue;
            if (child == .object) try countRows(nested, child, budget);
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
    for (rendered.params, params[0..rendered.params.len]) |value, *param| param.* = try toQueryParam(a, value);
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
    for (rendered.params, params) |value, *param| param.* = try toQueryParam(arena, value);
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

test "toQueryParam maps every sql_gen.ast.Value variant to a text QueryParam" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqual(pg_wire.QueryParam.null_, try toQueryParam(allocator, .null_));

    const int_param = try toQueryParam(allocator, .{ .integer = 42 });
    try std.testing.expectEqualStrings("42", int_param.text);

    const bool_param = try toQueryParam(allocator, .{ .boolean = true });
    try std.testing.expectEqualStrings("t", bool_param.text);

    const text_param = try toQueryParam(allocator, .{ .text = "hello" });
    try std.testing.expectEqualStrings("hello", text_param.text);
}

test "toQueryParam rejects an unresolved variable_ref" {
    const result = toQueryParam(std.testing.allocator, .{ .variable_ref = "x" });
    try std.testing.expectError(Error.UnboundVariable, result);
}

test "resolveQueryParam resolves a variable_ref against a VariableSet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var variables = ndc_ir.VariableSet{};
    try variables.put(allocator, "artist_id", .{ .integer = 1 });

    const param = try resolveQueryParam(allocator, .{ .variable_ref = "artist_id" }, &variables);
    try std.testing.expectEqualStrings("1", param.text);
}

test "resolveQueryParam rejects a variable name not present in the set" {
    var variables = ndc_ir.VariableSet{};
    const result = resolveQueryParam(std.testing.allocator, .{ .variable_ref = "missing" }, &variables);
    try std.testing.expectError(Error.UnboundVariable, result);
}

test "resolveQueryParam passes non-variable values straight through to toQueryParam" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var variables = ndc_ir.VariableSet{};
    const param = try resolveQueryParam(allocator, .{ .integer = 7 }, &variables);
    try std.testing.expectEqualStrings("7", param.text);
}

test "resolveQueryParam encodes an array variable as one Postgres array literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var items = std.json.Array.init(allocator);
    try items.append(.{ .string = "plain" });
    try items.append(.{ .string = "with \"quotes\" and \\slash" });
    try items.append(.{ .integer = 42 });
    try items.append(.null);
    try items.append(.{ .bool = true });

    var variables = ndc_ir.VariableSet{};
    try variables.put(allocator, "values", .{ .array = items });

    const param = try resolveQueryParam(allocator, .{ .array_variable_ref = "values" }, &variables);
    try std.testing.expectEqualStrings(
        \\{"plain","with \"quotes\" and \\slash","42",NULL,"t"}
    , param.text);
}

test "resolveQueryParam rejects a non-array value bound in array position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var variables = ndc_ir.VariableSet{};
    try variables.put(allocator, "values", .{ .integer = 1 });

    const result = resolveQueryParam(allocator, .{ .array_variable_ref = "values" }, &variables);
    try std.testing.expectError(Error.UnsupportedVariableValue, result);
}

test "resolveQueryParam rejects nested arrays inside an array variable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var inner = std.json.Array.init(allocator);
    var items = std.json.Array.init(allocator);
    try items.append(.{ .array = inner });
    _ = &inner;

    var variables = ndc_ir.VariableSet{};
    try variables.put(allocator, "values", .{ .array = items });

    const result = resolveQueryParam(allocator, .{ .array_variable_ref = "values" }, &variables);
    try std.testing.expectError(Error.UnsupportedVariableValue, result);
}

test "toQueryParam rejects an unresolved array_variable_ref" {
    const result = toQueryParam(std.testing.allocator, .{ .array_variable_ref = "x" });
    try std.testing.expectError(Error.UnboundVariable, result);
}

test "typed JSONB variables preserve JSON strings and reject invalid key lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var vars: ndc_ir.VariableSet = .{};
    try vars.put(a, "input", .{ .string = "plain text" });
    const scalar = try resolveQueryParam(a, .{ .typed_variable_ref = .{ .name = "input", .encoding = .jsonb } }, &vars);
    try std.testing.expectEqualStrings("\"plain text\"", scalar.text);

    const array = try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"plain text\",{\"tag\":true}]", .{});
    try vars.put(a, "input", array);
    const jsonb_array = try resolveQueryParam(a, .{ .typed_variable_ref = .{ .name = "input", .encoding = .jsonb_array } }, &vars);
    try std.testing.expectEqualStrings(
        \\{"\"plain text\"","{\"tag\":true}"}
    , jsonb_array.text);
    try std.testing.expectError(Error.UnsupportedVariableValue, resolveQueryParam(a, .{ .typed_variable_ref = .{ .name = "input", .encoding = .text_array } }, &vars));
}
