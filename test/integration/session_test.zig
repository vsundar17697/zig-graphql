//! G1.02: Zig and C callers bound to a role get exactly what HTTP returned for
//! the same role, claims and documents (test/replay/expected.json), and are
//! denied what HTTP denies.
const std = @import("std");
const pg_gql = @import("pg_gql");
const c_abi = @import("c_abi");
const fixture = @import("fixture.zig");

const claims_json = "{\"x-hasura-artist-id\":\"1\"}";

const Case = struct { name: []const u8, root: []const u8, query: []const u8 };
const allowed = [_]Case{
    .{ .name = "role rows filtered", .root = "album", .query = "{album(order_by:{album_id:asc}){album_id title}}" },
    .{ .name = "role relationship", .root = "album", .query = "{album(order_by:{album_id:asc}){title artist{name}}}" },
};
const denied = [_]struct { claims: []const u8 = claims_json, query: []const u8 }{
    .{ .query = "{album_aggregate{aggregate{count}}}" }, // not granted
    .{ .query = "{album(order_by:{nope:asc}){album_id}}" }, // unknown sort key
    .{ .query = "{artist{album_by_artist_id{title}}}" }, // ungranted join
    .{ .query = "mutation{insert_artist_one(object:{name:\"x\"}){artist_id}}" },
    .{ .claims = "{}", .query = "{album{album_id}}" },
};

/// Equal values, ignoring key order and the NDC `{"rows": [...]}` wrapper
/// around an object relationship.
fn expectSame(want: std.json.Value, got: std.json.Value) !void {
    switch (want) {
        .object => |fields| {
            const actual = if (got.object.get("rows")) |rows| rows.array.items[0] else got;
            try std.testing.expectEqual(fields.count(), actual.object.count());
            var it = fields.iterator();
            while (it.next()) |entry| try expectSame(entry.value_ptr.*, actual.object.get(entry.key_ptr.*).?);
        },
        .array => |items| {
            try std.testing.expectEqual(items.items.len, got.array.items.len);
            for (items.items, got.array.items) |a, b| try expectSame(a, b);
        },
        .integer => |value| try std.testing.expectEqual(value, got.integer),
        .string => |value| try std.testing.expectEqualStrings(value, got.string),
        else => return error.UnexpectedFixtureValue,
    }
}

fn expectRows(a: std.mem.Allocator, expected: std.json.Value, case: Case, actual: []const u8) !void {
    const http = expected.object.get("cases").?.object.get(case.name).?.object.get("zig").?.object.get("body").?;
    const want = http.object.get("data").?.object.get(case.root).?;
    const got = try std.json.parseFromSliceLeaky(std.json.Value, a, actual, .{});
    // The library returns the NDC row set; HTTP wraps the same rows in `data`.
    const row_set = if (got == .array) got.array.items[0] else got;
    try expectSame(want, row_set.object.get("rows").?);
}

test "session: HTTP, Zig and C agree on rows and denials for one role" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const metadata_json = @embedFile("replay_metadata.json");
    const metadata = try pg_gql.schema.metadata.parse(a, metadata_json);
    const expected = try std.json.parseFromSliceLeaky(std.json.Value, a, @embedFile("replay_expected.json"), .{});

    const conn = try fixture.connect(allocator);
    defer conn.close();
    const model = try pg_gql.executor.introspectLive(a, conn);
    const types = try pg_gql.graphql_schema.buildTypeSystem(a, &model);
    const registry = try pg_gql.engine.compileRoles(a, &model, metadata.roles);
    const role = registry.getPtr("artist").?;

    for (allowed) |case| {
        const claims = try std.json.parseFromSliceLeaky(std.json.Value, a, claims_json, .{});
        const query = try pg_gql.engine.planDocument(a, &model, &types, case.query, .{ .role = role, .claims = .{ .signed = claims.object } });
        var result = try pg_gql.executor.run(allocator, conn, &query, &model);
        defer result.deinit();
        try expectRows(a, expected, case, try std.json.Stringify.valueAlloc(a, result.value, .{}));
    }
    for (denied) |case| {
        const claims = try std.json.parseFromSliceLeaky(std.json.Value, a, case.claims, .{});
        const outcome = pg_gql.engine.planDocument(a, &model, &types, case.query, .{ .role = role, .claims = .{ .signed = claims.object } });
        try std.testing.expect(std.meta.isError(outcome));
    }

    // The C ABI takes no TLS settings, so it only reaches a plaintext fixture.
    const options = fixture.options();
    if (options.ssl_root_cert != null) return;
    const connection = c_abi.pg_gql_connect(
        try a.dupeSentinel(u8, options.host, 0),
        options.port,
        try a.dupeSentinel(u8, options.user, 0),
        try a.dupeSentinel(u8, options.password, 0),
        try a.dupeSentinel(u8, options.database, 0),
    ) orelse return error.CallFailed;
    defer c_abi.pg_gql_close(connection);
    const schema = c_abi.pg_gql_introspect_schema(connection) orelse return error.CallFailed;
    defer c_abi.pg_gql_free_schema(schema);
    // Roles must be loaded before anyone can be bound to one.
    try std.testing.expect(c_abi.pg_gql_query_graphql_as(connection, schema, "artist", claims_json, "{album{album_id}}") == null);
    try std.testing.expectEqual(@as(c_int, 0), c_abi.pg_gql_load_roles(schema, try a.dupeSentinel(u8, metadata_json, 0)));

    for (allowed) |case| {
        const result = c_abi.pg_gql_query_graphql_as(connection, schema, "artist", claims_json, try a.dupeSentinel(u8, case.query, 0)) orelse return error.CallFailed;
        defer c_abi.pg_gql_free_result(result);
        const json = c_abi.pg_gql_result_json(result) orelse return error.CallFailed;
        try expectRows(a, expected, case, std.mem.span(json));
    }
    for (denied) |case|
        try std.testing.expect(c_abi.pg_gql_query_graphql_as(connection, schema, "artist", try a.dupeSentinel(u8, case.claims, 0), try a.dupeSentinel(u8, case.query, 0)) == null);
    try std.testing.expect(c_abi.pg_gql_query_graphql_as(connection, schema, "nobody", claims_json, "{album{album_id}}") == null);
}
