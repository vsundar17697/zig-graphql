//! What a caller is told of a request that fits the schema and still fails: v2's
//! words and code where it has some, and never a value of a row. What does not fit
//! the schema is worded where it is found, by `graphql_schema.prepare`.
//! See docs/decisions/0049-refusals-say-what-and-where.md.

const std = @import("std");
const graphql_parser = @import("graphql_parser");
const pg_wire = @import("pg_wire");
const commands = @import("commands.zig");

pub const Refusal = graphql_parser.Refusal;

/// Of a project that cannot be served, as JSON: the error's name, and what is wrong
/// and where in the metadata, where that is known.
pub const Rejected = struct {
    err: anyerror,
    why: Refusal = .{},

    pub fn jsonStringify(self: Rejected, json: anytype) !void {
        try json.beginObject();
        try json.objectField("error");
        try json.write(@errorName(self.err));
        if (self.why.message.len != 0) {
            try json.objectField("message");
            try json.write(self.why.message);
            try json.objectField("path");
            try json.write(self.why.path);
        }
        try json.endObject();
    }

    /// In one line.
    pub fn format(self: Rejected, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{t}", .{self.err});
        if (self.why.message.len != 0) try writer.print(": {f}", .{self.why});
    }
};

pub fn of(arena: std.mem.Allocator, err: anyerror, session: ?commands.Session) std.mem.Allocator.Error!Refusal {
    const code: []const u8, const message: []const u8 = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ServerError => return ofDatabase(arena),

        // What a schema cannot say of a request.
        error.InvalidDistinctOrder => .{ "validation-failed", "\"distinct_on\" columns must match initial \"order_by\" columns" },
        error.InvalidCountColumns => .{ "validation-failed", "\"columns\" names no column to count" },
        error.InvalidJsonPath => .{ "validation-failed", "a path is written like $.name[0] or $[\"any name\"]" },
        error.InvalidShape => .{ "validation-failed", "\"digits\" is from 0 to 15, and \"simplify\" is not below 0" },
        error.EmptyFilter => .{ "validation-failed", "a filter compares its column with nothing" },
        error.DuplicateUpdateColumn => .{ "validation-failed", "a column is in more than one update operator" },
        error.ExpectedOneCursorColumn => .{ "validation-failed", "a stream's cursor is one column with a value" },
        error.LinkedColumnAssigned => .{ "validation-failed", "a nested insert gives a column that its relationship already determines" },
        error.TooManyNestedRows => .{ "validation-failed", "a nested insert has too many rows or levels, send it in parts" },
        error.NestedInsertWroteNothing => .{ "not-supported", "a nested insert needs the key of a row that its on_conflict did not write" },
        error.TooManyValues => .{ "validation-failed", std.fmt.comptimePrint("over {d} values in one statement, send it in parts", .{pg_wire.max_values}) },
        error.InvalidPage => .{ "invalid-page", std.fmt.comptimePrint("a page has \"first\" and \"after\", or \"last\" and \"before\", of 1 to {d} rows, in an order of its own columns", .{@import("pages.zig").max_size}) },
        error.CursorTooLarge => .{ "invalid-page", "the values ordered by are too long for a cursor" },
        error.InvalidCursor => .{ "invalid-cursor", "the cursor is not from this page" },
        error.ExpiredCursor => .{ "expired-cursor", "the cursor has expired, start from the first page again" },
        error.InvalidGlobalId => .{ "invalid-global-id", "the id is not of this type" },

        // What a role may not.
        error.MissingSessionClaim => return ofClaims(arena, session, "missing session variable"),
        // Every other value was checked before: a rule's when it was loaded, a request's by the schema.
        error.InvalidSessionClaim, error.UnsupportedComparisonValue => return ofClaims(arena, session, "a session variable is not what its column holds"),
        error.SelectDenied, error.ColumnDenied, error.AggregateDenied => .{ "access-denied", "the role may not read this" },
        error.InsertDenied, error.InsertColumnDenied, error.UpdateDenied, error.UpdateColumnDenied, error.DeleteDenied => .{ "access-denied", "the role may not write this" },
        error.WriteCheckFailed => .{ "permission-error", "check constraint of an insert/update permission has failed" },

        // What is no fault of the request.
        error.DeadlineExceeded => .{ "deadline-exceeded", "the request took too long" },
        error.CommitUnknown => .{ "commit-unknown", "mutation outcome unknown: the commit was not confirmed; verify before retrying" },
        error.StalePlacement => .{ "tenant-unavailable", "the tenant is no longer served from here" },
        error.ConnectionFailed, error.ConnectionLost, error.PoolTimeout => .{ "postgres-error", "no database connection available" },
        else => .{ "unexpected", try std.fmt.allocPrint(arena, "the request failed: {t}", .{err}) },
    };
    return .{ .code = code, .message = message };
}

/// Names the variables that the role's rules use and this session does not have, or
/// has empty.
fn ofClaims(arena: std.mem.Allocator, session: ?commands.Session, words: []const u8) std.mem.Allocator.Error!Refusal {
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    if (session) |bound| {
        var used = bound.role.claim_names.keyIterator();
        while (used.next()) |name| {
            if (bound.claims.get(name.*)) |_| {} else |_| try names.append(arena, name.*);
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn before(_: void, one: []const u8, other: []const u8) bool {
            return std.mem.lessThan(u8, one, other);
        }
    }.before);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(arena, words);
    for (names.items, 0..) |name, index| try out.print(arena, "{s} \"{s}\"", .{ if (index == 0) ":" else ",", name });
    return .{ .code = "access-denied", .message = out.items };
}

/// The start of an SQLSTATE, v2's code for it, and what comes before PostgreSQL's words.
const known = [_][3][]const u8{
    .{ "23001", "constraint-violation", "Can not delete or update due to data being referred. " },
    .{ "23502", "constraint-violation", "Not-NULL violation. " },
    .{ "23503", "constraint-violation", "Foreign key violation. " },
    .{ "23505", "constraint-violation", "Uniqueness violation. " },
    .{ "23514", "permission-error", "Check constraint violation. " },
    .{ "23P01", "constraint-violation", "Exclusion violation. " },
    .{ "23", "constraint-violation", "" },
    .{ "22025", "bad-request", "" },
    .{ "22", "data-exception", "" },
    .{ "21", "data-exception", "" },
    .{ "42501", "permission-error", "the database does not permit this" },
    .{ "40", "concurrent-update", "the write met another one at the same rows, send it again" },
    .{ "57014", "deadline-exceeded", "the request took too long" },
};

fn ofDatabase(arena: std.mem.Allocator) std.mem.Allocator.Error!Refusal {
    const failure = pg_wire.trace.failure() orelse return .{ .code = "unexpected", .message = "database query error" };
    const code, const before = for (known) |entry| {
        if (std.mem.startsWith(u8, &failure.state, entry[0])) break .{ entry[1], entry[2] };
    } else .{ "unexpected", "" };
    if (before.len + failure.words().len != 0) return .{ .code = code, .message = try std.mem.concat(arena, u8, &.{ before, failure.words() }) };
    // The state says what kind of failure it was, and nothing of the data.
    return .{ .code = code, .message = try std.fmt.allocPrint(arena, "database query error: SQLSTATE {s}", .{failure.state}) };
}

test "a database error is worded as v2 words it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer pg_wire.trace.recovered();
    for ([_][4][]const u8{
        .{ "23505", "duplicate key value violates unique constraint \"account_email_key\"", "constraint-violation", "Uniqueness violation. duplicate key value violates unique constraint \"account_email_key\"" },
        .{ "23514", "new row for relation \"item\" violates check constraint \"price\"", "permission-error", "Check constraint violation. new row for relation \"item\" violates check constraint \"price\"" },
        .{ "23000", "something of a trigger's", "constraint-violation", "something of a trigger's" },
        .{ "22P02", "invalid input syntax for type uuid: \"zz\"", "data-exception", "invalid input syntax for type uuid: \"zz\"" },
        .{ "22025", "LIKE pattern must not end with escape character", "bad-request", "LIKE pattern must not end with escape character" },
        // Where the words were kept back.
        .{ "22P02", "", "data-exception", "database query error: SQLSTATE 22P02" },
        .{ "42883", "", "unexpected", "database query error: SQLSTATE 42883" },
        .{ "40P01", "", "concurrent-update", "the write met another one at the same rows, send it again" },
    }) |case| {
        pg_wire.trace.databaseFailed(case[0], case[1]);
        const found = try of(a, error.ServerError, null);
        try std.testing.expectEqualStrings(case[2], found.code);
        try std.testing.expectEqualStrings(case[3], found.message);
    }
    pg_wire.trace.recovered();
    try std.testing.expectEqualStrings("database query error", (try of(a, error.ServerError, null)).message);
}

test "a session is told which variables it lacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var role: @import("roles.zig").Role = .{ .schema_model = .{}, .type_system = .{} };
    for ([_][]const u8{ "x-hasura-user-id", "x-hasura-org-id", "x-hasura-team-id" }) |name| try role.claim_names.put(a, name, {});
    var held: std.json.ObjectMap = .empty;
    try held.put(a, "x-hasura-org-id", .{ .integer = 7 });
    const session: commands.Session = .{ .role = &role, .claims = .{ .signed = held } };
    const found = try of(a, error.MissingSessionClaim, session);
    try std.testing.expectEqualStrings("access-denied", found.code);
    try std.testing.expectEqualStrings("missing session variable: \"x-hasura-team-id\", \"x-hasura-user-id\"", found.message);
    try std.testing.expectEqualStrings("missing session variable", (try of(a, error.MissingSessionClaim, null)).message);
    try std.testing.expectEqualStrings("the request failed: Surprise", (try of(a, error.Surprise, null)).message);
}
