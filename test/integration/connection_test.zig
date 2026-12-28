//! Connection-lifecycle integration tests (docs/archive/roadmap-v1.md milestone 6):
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
