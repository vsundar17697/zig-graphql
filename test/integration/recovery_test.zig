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
    \\    ELSIF TG_ARGV[1] = 'sleep' THEN PERFORM pg_sleep(0.5);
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
    \\CREATE CONSTRAINT TRIGGER slow_at_commit AFTER INSERT ON recovery_probe DEFERRABLE INITIALLY DEFERRED
    \\  FOR EACH ROW EXECUTE FUNCTION recovery_probe_fault('slow-commit', 'sleep');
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

test "limits: a silent statement is abandoned at the deadline and the next request succeeds" {
    const allocator = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var pool = pg_gql.pg_wire.Pool.init(allocator, fixture.options(), 1);
    defer pool.deinit();

    var lease = try pool.acquire(io);
    const started = pg_gql.pg_wire.monotonicMs();
    lease.conn.deadline_ms = started + 100;
    try std.testing.expectError(error.DeadlineExceeded, lease.conn.query("SELECT pg_sleep(2)", &.{}));
    try std.testing.expect(pg_gql.pg_wire.monotonicMs() - started < 1000);
    // Nothing further is sent once the deadline has passed.
    try std.testing.expectError(error.DeadlineExceeded, lease.conn.query("SELECT 1", &.{}));
    lease.release(io);

    var next = try pool.acquire(io);
    defer next.release(io);
    try std.testing.expectEqual(@as(?i64, null), next.conn.deadline_ms);
    var result = try next.conn.query("SELECT 1", &.{});
    result.deinit();
}

test "limits: PostgreSQL withholds an oversized result, and row budgets undo writes" {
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
    conn.max_answer_bytes = 200;

    var long: [300]u8 = undefined;
    @memset(&long, 'x');
    const large = try insert(a, &.{&long});
    try std.testing.expectError(error.ResultTooLarge, pg_gql.executor.runMutation(allocator, conn, &large, &model));
    try std.testing.expect(conn.isIdle());
    try std.testing.expectEqual(@as(usize, 0), try count(conn));

    conn.max_answer_bytes = 1 << 20;
    conn.max_result_rows = 1;
    conn.max_written_rows = 1;
    const two = try insert(a, &.{ "a", "b" });
    try std.testing.expectError(error.ResultTooLarge, pg_gql.executor.runMutation(allocator, conn, &two, &model));
    try std.testing.expectEqual(@as(usize, 0), try count(conn));

    const read = try pg_gql.graphql_parser.parseToIr(a, "{ album { title } }", &model);
    try std.testing.expectError(error.ResultTooLarge, pg_gql.executor.run(allocator, conn, &read, &model));
    // Parents and nested rows share the budget.
    const nested = try pg_gql.graphql_parser.parseToIr(a, "{ album(limit: 1) { artist { name } } }", &model);
    try std.testing.expectError(error.ResultTooLarge, pg_gql.executor.run(allocator, conn, &nested, &model));
    conn.max_result_rows = 2;
    var allowed = try pg_gql.executor.run(allocator, conn, &nested, &model);
    allowed.deinit();

    // Exactly at the byte limit passes; one byte under does not.
    const rendered = try pg_gql.sql_gen.generate(a, &nested, &model);
    try std.testing.expectEqual(@as(usize, 0), rendered.params.len);
    var text = try conn.query(rendered.sql, &.{});
    const length = text.rows[0].columns[0].?.len;
    text.deinit();
    conn.max_answer_bytes = length;
    var exact = try pg_gql.executor.run(allocator, conn, &nested, &model);
    exact.deinit();
    conn.max_answer_bytes = length - 1;
    try std.testing.expectError(error.ResultTooLarge, pg_gql.executor.run(allocator, conn, &nested, &model));
    try std.testing.expect(conn.isIdle());
}

test "limits: a deadline that passes during COMMIT is an unknown outcome" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    var open = true;
    defer if (open) conn.close();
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

    // The probe's deferred trigger sleeps at COMMIT for this note.
    const late = try insert(a, &.{"slow-commit"});
    conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 150;
    try std.testing.expectError(error.CommitUnknown, pg_gql.executor.runMutation(allocator, conn, &late, &model));
    conn.close();
    open = false;
}

test "kept statements: a repeated read is prepared, and survives what changes under it" {
    const allocator = std.testing.allocator;
    const conn = try Connection.connect(allocator, fixture.options());
    defer conn.close();
    for ([_][]const u8{ "CREATE TEMP TABLE kept (id int, note text)", "INSERT INTO kept VALUES (1, 'a')" }) |statement| {
        var done = try conn.query(statement, &.{});
        done.deinit();
    }
    const read = "SELECT note FROM kept WHERE id = $1";
    const Check = struct {
        fn note(connection: *Connection, id: []const u8, expected: []const u8) !void {
            var found = try connection.queryKept(read, &.{.{ .text = id }});
            defer found.deinit();
            try std.testing.expectEqualStrings(expected, found.rows[0].columns[0].?);
        }
        fn prepared(connection: *Connection) !usize {
            var found = try connection.query("SELECT count(*) FROM pg_prepared_statements", &.{});
            defer found.deinit();
            return std.fmt.parseInt(usize, found.rows[0].columns[0].?, 10);
        }
    };
    try Check.note(conn, "1", "a");
    try std.testing.expectEqual(@as(usize, 0), try Check.prepared(conn));
    try Check.note(conn, "1", "a");
    try Check.note(conn, "1", "a");
    try std.testing.expectEqual(@as(usize, 1), try Check.prepared(conn));

    // What the caller got wrong stays an error, and the statement stays kept.
    try std.testing.expectError(error.ServerError, conn.queryKept(read, &.{.{ .text = "one" }}));
    try Check.note(conn, "1", "a");

    // The parameter was an int. The column no longer is.
    for ([_][]const u8{ "ALTER TABLE kept ALTER id TYPE bigint", "INSERT INTO kept VALUES (9000000000, 'b')" }) |statement| {
        var done = try conn.query(statement, &.{});
        done.deinit();
    }
    try Check.note(conn, "9000000000", "b");
    try Check.note(conn, "9000000000", "b");

    // Another server connection behind a pooler has none of it.
    var gone = try conn.query("DEALLOCATE ALL", &.{});
    gone.deinit();
    try Check.note(conn, "1", "a");
    try Check.note(conn, "1", "a");
    try std.testing.expectEqual(@as(usize, 0), try Check.prepared(conn));
    try std.testing.expect(conn.isIdle());

    // No more than its share, however many reads repeat.
    const other = try Connection.connect(allocator, fixture.options());
    defer other.close();
    for (0..100) |number| {
        var buffer: [32]u8 = undefined;
        const statement = try std.fmt.bufPrint(&buffer, "SELECT {d}", .{number});
        for (0..2) |_| {
            var done = try other.queryKept(statement, &.{});
            done.deinit();
        }
    }
    try std.testing.expectEqual(@as(usize, 64), try Check.prepared(other));
}
