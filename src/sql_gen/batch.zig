//! One statement that runs another for many sets of parameters at once.

const std = @import("std");

/// The parameters of all sets arrive as columns: `$n` is a text array of the
/// inner statement's nth, one element for each set. `types` names what each
/// is cast to. Answers one row for each set: its place, counted from 1, and the
/// SHA-256 of what the inner statement, which answers one value, says for it.
pub fn digests(allocator: std.mem.Allocator, sql: []const u8, types: []const []const u8) std.mem.Allocator.Error![]const u8 {
    std.debug.assert(types.len != 0);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "SELECT \"__pg_gql_each\".\"n\", pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(\"__pg_gql_said\".\"result\"::pg_catalog.text, 'UTF8')), 'hex') FROM ROWS FROM (");
    for (0..types.len) |index| try out.print(allocator, "{s}pg_catalog.unnest(${d}::pg_catalog.text[])", .{ if (index == 0) "" else ", ", index + 1 });
    try out.appendSlice(allocator, ") WITH ORDINALITY AS \"__pg_gql_each\"(");
    for (0..types.len) |index| try out.print(allocator, "\"p{d}\", ", .{index + 1});
    try out.appendSlice(allocator, "\"n\") CROSS JOIN LATERAL (");
    try bind(allocator, &out, sql, types);
    try out.appendSlice(allocator, ") AS \"__pg_gql_said\"(\"result\")");
    return out.toOwnedSlice(allocator);
}

/// Copies `sql` with each parameter replaced by its column. What is quoted, a
/// name or a constant, holds no parameter however it reads.
fn bind(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), sql: []const u8, types: []const []const u8) std.mem.Allocator.Error!void {
    var at: usize = 0;
    while (std.mem.indexOfAnyPos(u8, sql, at, "'\"$")) |found| {
        try out.appendSlice(allocator, sql[at..found]);
        if (sql[found] != '$') {
            // A doubled quote ends one and starts the next.
            const end = std.mem.indexOfScalarPos(u8, sql, found + 1, sql[found]).?;
            try out.appendSlice(allocator, sql[found .. end + 1]);
            at = end + 1;
            continue;
        }
        at = found + 1;
        while (at < sql.len and std.ascii.isDigit(sql[at])) at += 1;
        const index = std.fmt.parseInt(usize, sql[found + 1 .. at], 10) catch unreachable;
        try out.print(allocator, "(\"__pg_gql_each\".\"p{d}\"::{s})", .{ index, types[index - 1] });
    }
    try out.appendSlice(allocator, sql[at..]);
}

test "parameters become columns, and what is quoted stays" {
    const allocator = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try bind(allocator, &out, "SELECT '$1''$2', \"a$1\"\"$1\" FROM t WHERE a = $2 AND b = ANY($1) LIMIT $12", &.{ "text[]", "integer", "", "", "", "", "", "", "", "", "", "bigint" });
    try std.testing.expectEqualStrings("SELECT '$1''$2', \"a$1\"\"$1\" FROM t WHERE a = (\"__pg_gql_each\".\"p2\"::integer) AND b = ANY((\"__pg_gql_each\".\"p1\"::text[])) LIMIT (\"__pg_gql_each\".\"p12\"::bigint)", out.items);
}
