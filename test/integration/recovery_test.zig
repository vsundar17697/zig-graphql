//! G1.03: transaction certainty and lease reuse under injected faults.
const std = @import("std");
const pg_gql = @import("pg_gql");
const fixture = @import("fixture.zig");

const Connection = pg_gql.pg_wire.Connection;

const setup =
    \\DROP TABLE IF EXISTS recovery_probe;
    \\CREATE TABLE recovery_probe (recovery_probe_id serial PRIMARY KEY, note text NOT NULL);
    \\CREATE OR REPLACE FUNCTION recovery_probe_fault() RETURNS trigger LANGUAGE plpgsql AS $$
    \\BEGIN
    \\  IF NEW.note = TG_ARGV[0] THEN
    \\    IF TG_ARGV[1] = 'kill' THEN PERFORM pg_terminate_backend(pg_backend_pid());
    \\    ELSE RAISE EXCEPTION 'injected'; END IF;
    \\  END IF;
    \\  RETURN NEW;
    \\END $$;
    \\CREATE TRIGGER kill_in_statement BEFORE INSERT ON recovery_probe FOR EACH ROW
    \\  EXECUTE FUNCTION recovery_probe_fault('kill-in-statement', 'kill');
    \\CREATE CONSTRAINT TRIGGER kill_at_commit AFTER INSERT ON recovery_probe DEFERRABLE INITIALLY DEFERRED
    \\  FOR EACH ROW EXECUTE FUNCTION recovery_probe_fault('kill-at-commit', 'kill');
    \\CREATE CONSTRAINT TRIGGER reject_at_commit AFTER INSERT ON recovery_probe DEFERRABLE INITIALLY DEFERRED
    \\  FOR EACH ROW EXECUTE FUNCTION recovery_probe_fault('reject-at-commit', 'raise');
;

/// `query` uses the extended protocol, one statement per call.
fn createProbe(conn: *Connection) !void {
    var rest: []const u8 = setup;
    while (rest.len > 0) {
        const markers = [_][]const u8{ ";\nCREATE", "END $$;\n" };
        var end = rest.len;
        for (markers) |marker| {
            if (std.mem.indexOf(u8, rest, marker)) |at| {
                const boundary = at + if (marker[0] == ';') @as(usize, 1) else marker.len;
                // A function body contains semicolons; only its END closes it.
                if (std.mem.startsWith(u8, rest, "CREATE OR REPLACE FUNCTION") and marker[0] == ';') continue;
                end = @min(end, boundary);
            }
        }
        var result = try conn.query(rest[0..end], &.{});
        result.deinit();
        rest = std.mem.trimStart(u8, rest[end..], "\n");
    }
}

fn count(conn: *Connection) !usize {
    var result = try conn.query("SELECT count(*) FROM recovery_probe", &.{});
    defer result.deinit();
    return std.fmt.parseInt(usize, result.rows[0].columns[0].?, 10);
}

fn insert(a: std.mem.Allocator, notes: []const []const u8) !pg_gql.ndc_ir.MutationRequest {
    const operations = try a.alloc(pg_gql.ndc_ir.MutationOperation, notes.len);
    for (notes, operations) |note, *operation| {
        var object: std.json.ObjectMap = .empty;
        try object.put(a, "note", .{ .string = note });
        var arguments: pg_gql.ndc_ir.ArgumentMap = .{};
        try arguments.put(a, "object", .{ .object = object });
        var fields: pg_gql.ndc_ir.FieldSelection = .{};
        try fields.put(a, "note", .{ .column = .{ .column = "note" } });
        operation.* = .{ .name = "insert_recovery_probe", .arguments = arguments, .fields = fields };
    }
    return .{ .operations = operations };
}

test "recovery: each commit fault is classified, and only idle connections are reused" {
    const allocator = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const observer = try fixture.connect(allocator);
    defer observer.close();
    try createProbe(observer);
    defer if (observer.query("DROP TABLE recovery_probe", &.{})) |result| {
        var owned = result;
        owned.deinit();
    } else |_| {};

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, observer);

    var pool = pg_gql.pg_wire.Pool.init(allocator, fixture.options(), 1);
    defer pool.deinit();

    const Case = struct { note: []const u8, expected: anyerror, discarded: bool };
    for ([_]Case{
        // Rejected by the database: nothing committed, the lease survives.
        .{ .note = "reject-at-commit", .expected = error.ServerError, .discarded = false },
        // Lost mid-statement: ROLLBACK cannot run either.
        .{ .note = "kill-in-statement", .expected = error.ConnectionLost, .discarded = true },
        // Lost during COMMIT: the outcome is unknown to the client.
        .{ .note = "kill-at-commit", .expected = error.CommitUnknown, .discarded = true },
    }) |case| {
        const request = try insert(a, &.{ "first", case.note });
        var lease = try pool.acquire(io);
        const borrowed = lease.conn;
        if (pg_gql.executor.runMutation(allocator, lease.conn, &request, &model)) |result| {
            result.deinit();
            return error.FaultNotInjected;
        } else |err| {
            try std.testing.expectEqual(case.expected, err);
            lease.markBrokenUnless(err);
        }
        lease.release(io);
        try std.testing.expectEqual(@as(usize, 0), try count(observer));

        var next = try pool.acquire(io);
        defer next.release(io);
        try std.testing.expect(next.conn.isIdle() and next.conn.ping());
        if (!case.discarded) try std.testing.expectEqual(borrowed, next.conn);
    }
}

test "recovery: a lease returned mid-transaction is discarded even if reported healthy" {
    const allocator = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var pool = pg_gql.pg_wire.Pool.init(allocator, fixture.options(), 1);
    defer pool.deinit();

    var lease = try pool.acquire(io);
    try lease.conn.begin();
    var result = try lease.conn.query("SELECT set_config('recovery.marker', 'dirty', false)", &.{});
    result.deinit();
    lease.release(io);

    var next = try pool.acquire(io);
    defer next.release(io);
    var marker = try next.conn.query("SELECT coalesce(current_setting('recovery.marker', true), '')", &.{});
    defer marker.deinit();
    try std.testing.expectEqualStrings("", marker.rows[0].columns[0].?);
}

test "recovery: every allocation failure in a mutation leaves it uncommitted" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    try createProbe(conn);
    defer if (conn.query("DROP TABLE recovery_probe", &.{})) |result| {
        var owned = result;
        owned.deinit();
    } else |_| {};

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);
    const request = try insert(a, &.{ "one", "two" });

    var index: usize = 0;
    while (true) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = index });
        if (pg_gql.executor.runMutation(failing.allocator(), conn, &request, &model)) |result| {
            result.deinit();
            try std.testing.expectEqual(@as(usize, 2), try count(conn));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(conn.isIdle());
            try std.testing.expectEqual(@as(usize, 0), try count(conn));
        }
    }
    try std.testing.expect(index > 0);
}

test "recovery: one invalid operation stops the whole request before any statement runs" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    try createProbe(conn);
    defer if (conn.query("DROP TABLE recovery_probe", &.{})) |result| {
        var owned = result;
        owned.deinit();
    } else |_| {};

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);
    const request = try insert(a, &.{ "valid", "invalid" });
    @constCast(&request.operations[1]).name = "insert_missing";

    if (pg_gql.executor.runMutation(allocator, conn, &request, &model)) |result| {
        result.deinit();
        return error.InvalidRequestAccepted;
    } else |_| {}
    // A rolled-back insert would still have consumed a sequence value.
    var sequence = try conn.query("SELECT is_called FROM recovery_probe_recovery_probe_id_seq", &.{});
    defer sequence.deinit();
    try std.testing.expectEqualStrings("f", sequence.rows[0].columns[0].?);
}

test "limits: pool wait and result bytes are bounded and the next request succeeds" {
    const allocator = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var options = fixture.options();
    options.max_result_bytes = 1024;
    var pool = pg_gql.pg_wire.Pool.init(allocator, options, 1);
    defer pool.deinit();
    pool.acquire_timeout_ms = 100;

    var lease = try pool.acquire(io);
    try std.testing.expectError(error.PoolTimeout, pool.acquire(io));
    try std.testing.expectError(error.ResultTooLarge, lease.conn.query("SELECT repeat('x', 1025)", &.{}));
    lease.markBrokenUnless(error.ResultTooLarge);
    const borrowed = lease.conn;
    lease.release(io);

    var next = try pool.acquire(io);
    defer next.release(io);
    try std.testing.expectEqual(borrowed, next.conn);
    var exact = try next.conn.query("SELECT repeat('x', 1024)", &.{});
    defer exact.deinit();
    try std.testing.expectEqual(@as(usize, 1024), exact.rows[0].columns[0].?.len);
}
