//! Connection-lifecycle integration tests:
//! statement timeouts, cross-thread cancellation, and unnamed prepared
//! statements, all against the real fixture database.

const std = @import("std");
const pg_gql = @import("pg_gql");
const fixture = @import("fixture.zig");

test "statement_timeout turns a runaway query into a reusable ServerError" {
    const allocator = std.testing.allocator;

    var options = fixture.options();
    options.statement_timeout_ms = 50;
    const conn = try pg_gql.pg_wire.Connection.connect(allocator, options);
    defer conn.close();

    try std.testing.expectError(
        pg_gql.pg_wire.Error.ServerError,
        conn.query("SELECT pg_sleep(5)", &.{}),
    );

    // ServerError, not ConnectionLost: the connection must stay usable.
    var result = try conn.query("SELECT 1 AS one", &.{});
    defer result.deinit();
    try std.testing.expectEqualStrings("1", result.rows[0].columns[0].?);
}

test "cancel from another thread aborts a blocked query as ServerError" {
    const allocator = std.testing.allocator;

    const conn = try pg_gql.pg_wire.Connection.connect(allocator, fixture.options());
    defer conn.close();

    const canceller = try std.Thread.spawn(.{}, struct {
        fn run(target: *pg_gql.pg_wire.Connection) void {
            var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
            const io = threaded.io();
            // Give the main thread time to get pg_sleep onto the wire; a
            // cancel landing before the statement starts is a no-op and the
            // test would then hang for the full sleep.
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(300), .awake) catch {};
            target.cancel();
        }
    }.run, .{conn});

    try std.testing.expectError(
        pg_gql.pg_wire.Error.ServerError,
        conn.query("SELECT pg_sleep(30)", &.{}),
    );
    canceller.join();

    var result = try conn.query("SELECT 2 AS two", &.{});
    defer result.deinit();
    try std.testing.expectEqualStrings("2", result.rows[0].columns[0].?);
}

test "an unnamed prepared statement executes repeatedly with different params" {
    const allocator = std.testing.allocator;

    const conn = try pg_gql.pg_wire.Connection.connect(allocator, fixture.options());
    defer conn.close();

    const prepared = try conn.prepare("SELECT $1::int + 1 AS v");

    var first = try prepared.query(&.{.{ .text = "1" }});
    defer first.deinit();
    try std.testing.expectEqualStrings("2", first.rows[0].columns[0].?);

    var second = try prepared.query(&.{.{ .text = "41" }});
    defer second.deinit();
    try std.testing.expectEqualStrings("42", second.rows[0].columns[0].?);
}

test "preparing invalid SQL is a ServerError and the connection survives" {
    const allocator = std.testing.allocator;

    const conn = try pg_gql.pg_wire.Connection.connect(allocator, fixture.options());
    defer conn.close();

    try std.testing.expectError(
        pg_gql.pg_wire.Error.ServerError,
        conn.prepare("SELECT FROM WHERE"),
    );

    var result = try conn.query("SELECT 3 AS three", &.{});
    defer result.deinit();
    try std.testing.expectEqualStrings("3", result.rows[0].columns[0].?);
}

test "every connection pins standard_conforming_strings and client_encoding" {
    // The SQL generator escapes inline literals by doubling quotes and decodes
    // results as UTF-8; a role or database default must not undo either.
    const allocator = std.testing.allocator;
    {
        const admin = try fixture.connect(allocator);
        defer admin.close();
        try admin.script("DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'pggql_hostile') THEN CREATE ROLE pggql_hostile LOGIN; END IF; END $$");
        // A server that no longer lets this be off has nothing to pin.
        admin.script("ALTER ROLE pggql_hostile SET standard_conforming_strings = off") catch |err|
            if (err != error.ServerError) return err;
        try admin.script("ALTER ROLE pggql_hostile SET client_encoding = 'LATIN1'");
    }
    for ([_]?u32{ null, 5000 }) |timeout| {
        var options = fixture.options();
        options.user = "pggql_hostile";
        options.statement_timeout_ms = timeout;
        const conn = try pg_gql.pg_wire.Connection.connect(allocator, options);
        defer conn.close();
        var result = try conn.query("SELECT current_setting('standard_conforming_strings'), current_setting('client_encoding'), current_setting('statement_timeout')", &.{});
        defer result.deinit();
        try std.testing.expectEqualStrings("on", result.rows[0].columns[0].?);
        try std.testing.expectEqualStrings("UTF8", result.rows[0].columns[1].?);
        if (timeout != null) try std.testing.expectEqualStrings("5s", result.rows[0].columns[2].?);
    }
}

test "text with a zero byte is refused, not cut short" {
    const conn = try pg_gql.pg_wire.Connection.connect(std.testing.allocator, fixture.options());
    defer conn.close();

    try std.testing.expectError(error.ServerError, conn.query("SELECT $1::text", &.{.{ .text = "alice\x00x" }}));
    try std.testing.expectEqualStrings("22021", &pg_gql.pg_wire.trace.sqlstate().?);

    var result = try conn.query("SELECT $1::text", &.{.{ .text = "alice" }});
    defer result.deinit();
    try std.testing.expectEqualStrings("alice", result.rows[0].columns[0].?);
}

fn expectText(conn: *pg_gql.pg_wire.Connection, sql: []const u8, expected: []const u8) !void {
    var result = try conn.query(sql, &.{});
    defer result.deinit();
    try std.testing.expectEqualStrings(expected, result.rows[0].columns[0].?);
}

test "ahead: statements travel with the next one, in order, and only its answer is read" {
    const conn = try pg_gql.pg_wire.Connection.connect(std.testing.allocator, fixture.options());
    defer conn.close();

    try conn.begin();
    try conn.ahead("SELECT set_config('ahead.first', $1, true)", &.{.{ .text = "one" }});
    try conn.ahead("SELECT set_config('ahead.second', current_setting('ahead.first') || ' two', true)", &.{});
    try std.testing.expect(!conn.isIdle());
    try expectText(conn, "SELECT current_setting('ahead.second')", "one two");
    try std.testing.expect(conn.inTransaction());
    // Local to the transaction, so BEGIN came before them.
    try conn.rollback();
    try std.testing.expect(conn.isIdle());
    try expectText(conn, "SELECT coalesce(current_setting('ahead.second', true), '')", "");

    // Nothing follows but the end, a script of several statements, or a kept one.
    try conn.begin();
    try conn.commit();
    try std.testing.expect(conn.isIdle());
    try conn.begin();
    try conn.script("CREATE TEMP TABLE travelled (n int); INSERT INTO travelled VALUES (1), (2)");
    try std.testing.expect(conn.inTransaction());
    try conn.commit();
    for (0..4) |_| {
        try conn.begin();
        var kept = try conn.queryKeptWithin("SELECT count(*) FROM travelled WHERE n < $1", &.{.{ .text = "2" }});
        defer kept.deinit();
        try std.testing.expectEqualStrings("1", kept.rows[0].columns[0].?);
        try conn.commit();
    }

    // More than the buffers between here and the server hold.
    const long = try std.testing.allocator.alloc(u8, 9 * 1024 * 1024);
    defer std.testing.allocator.free(long);
    @memset(long, 'x');
    try conn.begin();
    var length = try conn.query("SELECT length($1), $1", &.{.{ .text = long }});
    defer length.deinit();
    try std.testing.expectEqualStrings("9437184", length.rows[0].columns[0].?);
    try conn.commit();
    try std.testing.expect(conn.isIdle());
}

test "ahead: what fails is told by the next statement, which is not run" {
    const conn = try pg_gql.pg_wire.Connection.connect(std.testing.allocator, fixture.options());
    defer conn.close();
    pg_gql.pg_wire.trace.set("0123456789abcdef0123456789abcdef");
    defer pg_gql.pg_wire.trace.clear();
    try conn.script("CREATE TEMP TABLE reached (n int)");

    for ([_]struct { []const u8, []const u8, *const [5]u8 }{
        .{ "SELECT 1 / 0", "INSERT INTO reached VALUES (1)", "22012" },
        .{ "SELECT 1", "INSERT INTO reached VALUES (1 / 0)", "22012" },
        .{ "SELECT nothing", "INSERT INTO reached VALUES (1)", "42703" },
    }) |case| {
        try conn.begin();
        try conn.ahead(case[0], &.{});
        try conn.ahead("INSERT INTO reached VALUES (1)", &.{});
        try std.testing.expectError(error.ServerError, conn.query(case[1], &.{}));
        try std.testing.expectEqualStrings(case[2], &pg_gql.pg_wire.trace.sqlstate().?);
        try std.testing.expect(!conn.isIdle() and !conn.inTransaction());
        try conn.rollback();
        try std.testing.expect(conn.isIdle());
        try expectText(conn, "SELECT count(*) FROM reached", "0");
    }

    // Refused before anything is sent: what waited goes with the rollback.
    try conn.begin();
    try std.testing.expectError(error.ServerError, conn.query("SELECT $1", &.{.{ .text = "zero \x00 byte" }}));
    try conn.rollback();
    try std.testing.expect(conn.isIdle());
    // Or was the first, and leaves nothing.
    try std.testing.expectError(error.ServerError, conn.ahead("SELECT $1", &.{.{ .text = "zero \x00 byte" }}));
    try conn.script("SELECT 1");
    try expectText(conn, "SELECT 1", "1");
}

test "an answer given up on is never taken for a later statement's" {
    const allocator = std.testing.allocator;
    const observer = try fixture.connect(allocator);
    defer observer.close();
    try observer.script("CREATE TABLE IF NOT EXISTS late_probe (n int); TRUNCATE late_probe");
    defer observer.script("DROP TABLE late_probe") catch {};

    for ([_]bool{ false, true }) |together| {
        const conn = try pg_gql.pg_wire.Connection.connect(allocator, fixture.options());
        defer conn.close();
        if (together) try conn.begin();
        conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 50;
        try std.testing.expectError(error.DeadlineExceeded, conn.query("INSERT INTO late_probe SELECT 1 FROM pg_sleep(0.3) RETURNING 'late'", &.{}));
        // Whoever holds on to the connection against its contract gets no answer, and commits nothing.
        conn.deadline_ms = null;
        try std.testing.expect(!conn.isIdle());
        try std.testing.expectError(error.ConnectionLost, conn.query("SELECT 'mine'", &.{}));
        try std.testing.expectError(error.ConnectionLost, conn.begin());
        try std.testing.expectError(error.ConnectionLost, conn.commit());
        try std.testing.expectError(error.ConnectionLost, conn.script("SELECT 1"));
        try std.testing.expectError(error.ConnectionLost, conn.prepare("SELECT 1"));
        if (together) {
            var threaded: std.Io.Threaded = .init(allocator, .{});
            defer threaded.deinit();
            try std.Io.sleep(threaded.io(), .fromMilliseconds(500), .awake);
            try expectText(observer, "SELECT count(*) FROM late_probe WHERE n = 1", "1"); // the one sent alone
        }
    }
}
