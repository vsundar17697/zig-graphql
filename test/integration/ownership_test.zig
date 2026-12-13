//! G1.06: fail every allocation in turn. The testing allocator reports any
//! arena or handle that survives a failed call.
const std = @import("std");
const pg_gql = @import("pg_gql");
const c_abi = @import("c_abi");
const fixture = @import("fixture.zig");

const Connection = pg_gql.pg_wire.Connection;

/// Runs `attempt` with the n-th allocation failing until one run succeeds.
fn sweep(context: anytype, comptime attempt: fn (@TypeOf(context), std.mem.Allocator) anyerror!void) !void {
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        if (attempt(context, failing.allocator())) {
            try std.testing.expect(!failing.has_induced_failure);
            break;
        } else |err| if (!failing.has_induced_failure) return err;
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    try std.testing.expect(index > 0);
}

const Reads = struct {
    conn: *Connection,
    model: *const pg_gql.schema.SchemaModel,
    query: *const pg_gql.ndc_ir.Query,
};

fn single(reads: Reads, allocator: std.mem.Allocator) !void {
    var result = try pg_gql.executor.run(allocator, reads.conn, reads.query, reads.model);
    result.deinit();
}

fn batched(reads: Reads, allocator: std.mem.Allocator) !void {
    const set: pg_gql.ndc_ir.VariableSet = .{};
    var result = try pg_gql.executor.runWithVariables(allocator, reads.conn, reads.query, reads.model, &.{ set, set });
    result.deinit();
}

/// The connection's own allocations: results, scratch space and statements.
fn connectionOwned(reads: Reads, allocator: std.mem.Allocator) !void {
    const conn = try Connection.connect(allocator, fixture.options());
    defer conn.close();
    try batched(.{ .conn = conn, .model = reads.model, .query = reads.query }, std.testing.allocator);
}

test "ownership: every allocation failure in a read releases everything" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const model = try pg_gql.executor.introspectLive(arena.allocator(), conn);
    const query = try pg_gql.graphql_parser.parseToIr(arena.allocator(), "{ album { title artist { name } } }", &model);
    const reads = Reads{ .conn = conn, .model = &model, .query = &query };

    try sweep(reads, single);
    try std.testing.expect(conn.isIdle());
    try sweep(reads, batched);
    try std.testing.expect(conn.isIdle());
    try sweep(reads, connectionOwned);
}

test "ownership: a statement cancelled by the server releases everything" {
    const allocator = std.testing.allocator;
    const blocker = try fixture.connect(allocator);
    defer blocker.close();
    var options = fixture.options();
    options.statement_timeout_ms = 50;
    const conn = try Connection.connect(allocator, options);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const model = try pg_gql.executor.introspectLive(arena.allocator(), conn);
    const query = try pg_gql.graphql_parser.parseToIr(arena.allocator(), "{ album { title } }", &model);

    try blocker.begin();
    defer blocker.rollback() catch {};
    var lock = try blocker.query("LOCK TABLE album IN ACCESS EXCLUSIVE MODE", &.{});
    lock.deinit();
    try std.testing.expectError(error.ServerError, pg_gql.executor.run(allocator, conn, &query, &model));
    try std.testing.expectError(error.ServerError, pg_gql.executor.runWithVariables(allocator, conn, &query, &model, &.{.{}}));
    try std.testing.expect(conn.isIdle());
}

fn cCalls(_: void, allocator: std.mem.Allocator) !void {
    const original = c_abi.handle_allocator;
    c_abi.handle_allocator = allocator;
    defer c_abi.handle_allocator = original;

    const options = fixture.options();
    var strings = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer strings.deinit();
    const a = strings.allocator();
    const host = try a.dupeSentinel(u8, options.host, 0);
    const user = try a.dupeSentinel(u8, options.user, 0);
    const password = try a.dupeSentinel(u8, options.password, 0);
    const database = try a.dupeSentinel(u8, options.database, 0);

    const connection = c_abi.pg_gql_connect(host, options.port, user, password, database) orelse return error.CallFailed;
    defer c_abi.pg_gql_close(connection);
    const schema = c_abi.pg_gql_introspect_schema(connection) orelse return error.CallFailed;
    defer c_abi.pg_gql_free_schema(schema);
    const result = c_abi.pg_gql_query_graphql(connection, schema, "{ artist { name } }") orelse return error.CallFailed;
    defer c_abi.pg_gql_free_result(result);
    _ = c_abi.pg_gql_result_json(result) orelse return error.CallFailed;
}

test "ownership: every allocation failure behind the C ABI releases every handle" {
    try fixture.bind(std.testing.allocator);
    // The C ABI takes no TLS settings, so it only reaches a plaintext fixture.
    if (fixture.options().ssl_root_cert != null) return error.SkipZigTest;
    try sweep({}, cCalls);
}
