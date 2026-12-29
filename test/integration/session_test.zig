//! G1.02: Zig and C callers bound to a role get exactly what HTTP returned for
//! the same role, claims and documents (test/replay/expected.json), and are
//! denied what HTTP denies.
const std = @import("std");
const builtin = @import("builtin");
const json = @import("pg_gql").json;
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
    const got = try json.parse(a, actual);
    // The library returns the NDC row set; HTTP wraps the same rows in `data`.
    const row_set = if (got == .array) got.array.items[0] else got;
    try expectSame(want, row_set.object.get("rows").?);
}

test "session: HTTP, Zig and C agree on rows and denials for one role" {
    try fixture.bind(std.testing.allocator);
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const metadata_json = @embedFile("replay_metadata.json");
    const metadata = try pg_gql.schema.metadata.parse(a, metadata_json);
    const expected = try json.parse(a, @embedFile("replay_expected.json"));

    const conn = try fixture.connect(allocator);
    defer conn.close();
    const model = try pg_gql.executor.introspectLive(a, conn);
    const types = try pg_gql.graphql_schema.buildTypeSystem(a, &model, .none);
    const registry = try pg_gql.engine.compileRoles(a, &model, metadata.roles, .none);
    const role = registry.getPtr("artist").?;

    for (allowed) |case| {
        const claims = try json.parse(a, claims_json);
        const query = try pg_gql.engine.planDocument(a, &model, &types, case.query, .{ .role = role, .claims = .{ .signed = claims.object } }, null);
        var result = try pg_gql.executor.run(allocator, conn, &query, &model);
        defer result.deinit();
        try expectRows(a, expected, case, try json.text(a, result.value));
    }
    for (denied) |case| {
        const claims = try json.parse(a, case.claims);
        const outcome = pg_gql.engine.planDocument(a, &model, &types, case.query, .{ .role = role, .claims = .{ .signed = claims.object } }, null);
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
    // A schema without metadata has no roles to bind.
    const bare = c_abi.pg_gql_introspect_schema(connection) orelse return error.CallFailed;
    defer c_abi.pg_gql_free_schema(bare);
    try std.testing.expect(c_abi.pg_gql_query_graphql_as(connection, bare, "artist", claims_json, "{album{album_id}}") == null);
    const schema = c_abi.pg_gql_load_project(connection, try a.dupeSentinel(u8, metadata_json, 0)) orelse return error.CallFailed;
    defer c_abi.pg_gql_free_schema(schema);

    for (allowed) |case| {
        const result = c_abi.pg_gql_query_graphql_as(connection, schema, "artist", claims_json, try a.dupeSentinel(u8, case.query, 0)) orelse return error.CallFailed;
        defer c_abi.pg_gql_free_result(result);
        const text = c_abi.pg_gql_result_json(result) orelse return error.CallFailed;
        try expectRows(a, expected, case, std.mem.span(text));
    }
    for (denied) |case|
        try std.testing.expect(c_abi.pg_gql_query_graphql_as(connection, schema, "artist", try a.dupeSentinel(u8, case.claims, 0), try a.dupeSentinel(u8, case.query, 0)) == null);
    try std.testing.expect(c_abi.pg_gql_query_graphql_as(connection, schema, "nobody", claims_json, "{album{album_id}}") == null);
}

const writer_metadata =
    \\{"version":1,"tables":["artist"],"roles":[{"name":"writer","select":[{
    \\"collection":"artist","columns":["artist_id","name"],"update_columns":["name"],
    \\"owner":{"column":"artist_id","claim":"x-hasura-artist-id"}}]}]}
;
const rename = "mutation{update_artist(where:{},_set:{name:\"Bound\"}){affected_rows returning{artist_id name}}}";

test "session: Zig and C bound writes change the same rows and refuse the same documents" {
    try fixture.bind(std.testing.allocator);
    const allocator = std.testing.allocator;
    if (fixture.options().ssl_root_cert != null) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const conn = try fixture.connect(allocator);
    defer conn.close();
    var original = try conn.query("SELECT name FROM artist WHERE artist_id = 1", &.{});
    defer original.deinit();
    const name = original.rows[0].columns[0].?;
    const restore = "UPDATE artist SET name = $1 WHERE artist_id = 1";

    const metadata = try pg_gql.schema.metadata.parse(a, writer_metadata);
    const rows = try pg_gql.executor.introspectRowsWithScope(a, conn, true);
    const project = try pg_gql.engine.compileProject(a, .{ .rows = rows, .metadata = metadata }, null);
    const claims = try json.parse(a, claims_json);
    const session: pg_gql.engine.Session = .{ .role = project.roles.getPtr("writer").?, .claims = .{ .signed = claims.object } };

    const request = try pg_gql.engine.planMutationDocument(a, &project.model, &project.types, rename, session, null);
    var zig_result = try pg_gql.executor.runMutation(allocator, conn, &request, &project.model);
    defer zig_result.deinit();
    var undone = try conn.query(restore, &.{.{ .text = name }});
    undone.deinit();

    const options = fixture.options();
    const connection = c_abi.pg_gql_connect(
        try a.dupeSentinel(u8, options.host, 0),
        options.port,
        try a.dupeSentinel(u8, options.user, 0),
        try a.dupeSentinel(u8, options.password, 0),
        try a.dupeSentinel(u8, options.database, 0),
    ) orelse return error.CallFailed;
    defer c_abi.pg_gql_close(connection);
    const schema = c_abi.pg_gql_load_project(connection, writer_metadata) orelse return error.CallFailed;
    defer c_abi.pg_gql_free_schema(schema);
    const result = c_abi.pg_gql_mutate_graphql_as(connection, schema, "writer", claims_json, rename) orelse return error.CallFailed;
    defer c_abi.pg_gql_free_result(result);
    const c_json = std.mem.span(c_abi.pg_gql_result_json(result) orelse return error.CallFailed);
    var again = try conn.query(restore, &.{.{ .text = name }});
    again.deinit();

    const zig_json = try json.text(a, zig_result.value);
    try std.testing.expectEqualStrings(zig_json, c_json);
    // Ownership limits an unfiltered update to the caller's single row.
    try std.testing.expect(std.mem.indexOf(u8, zig_json, "\"affected_rows\":1") != null);

    for ([_][:0]const u8{
        "mutation{delete_artist_by_pk(artist_id:1){name}}",
        "mutation{insert_artist(objects:[{name:\"x\"}]){affected_rows}}",
        "mutation{update_artist(where:{},_set:{artist_id:9}){affected_rows}}",
    }) |document| {
        try std.testing.expect(std.meta.isError(pg_gql.engine.planMutationDocument(a, &project.model, &project.types, document, session, null)));
        try std.testing.expect(c_abi.pg_gql_mutate_graphql_as(connection, schema, "writer", claims_json, document) == null);
    }
}

test "session: joins supplied by a caller are replaced by the server's" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const metadata = try pg_gql.schema.metadata.parse(a, @embedFile("replay_metadata.json"));
    const conn = try fixture.connect(allocator);
    defer conn.close();
    const model = try pg_gql.executor.introspectLive(a, conn);
    const role = (try pg_gql.engine.compileRoles(a, &model, metadata.roles, .none)).get("artist").?;
    const claims = try json.parse(a, claims_json);

    var query = try pg_gql.graphql_parser.parseToIr(a, allowed[1].query, &model);
    // Point the join at an unrelated column, as a hostile builder caller could.
    var forged = query.relationships.get("artist").?;
    forged.column_mapping = .{};
    try forged.column_mapping.put(a, "album_id", "artist_id");
    try query.relationships.put(a, "artist", forged);

    const authorized = try pg_gql.executor.select_policy.apply(a, &query, &model, role.grants, .{ .signed = claims.object });
    var result = try pg_gql.executor.run(allocator, conn, &authorized, &model);
    defer result.deinit();
    const expected = try json.parse(a, @embedFile("replay_expected.json"));
    try expectRows(a, expected, allowed[1], try json.text(a, result.value));
}

test "session: a C caller's thread reads a value however deep it nests" {
    try fixture.bind(std.testing.allocator);
    if (fixture.options().ssl_root_cert != null) return error.SkipZigTest;
    const conn = try fixture.connect(std.testing.allocator);
    defer conn.close();
    try conn.script("DROP TABLE IF EXISTS deep_probe; CREATE TABLE deep_probe AS SELECT (repeat('[', 3000) || repeat(']', 3000))::jsonb AS body");
    defer conn.script("DROP TABLE deep_probe") catch {};

    // The library that C callers link needs little. The calls of a debug build take far more,
    // and a Zig program's own signal stack comes out of it on Linux.
    const needed: usize = if (builtin.mode == .debug) 4 << 20 else 256 << 10;
    const stack = needed + (std.options.signal_stack_size orelse 0);
    var read: ?usize = null;
    (try std.Thread.spawn(.{ .stack_size = stack }, struct {
        fn run(found: *?usize) void {
            const options = fixture.options();
            var texts: [4][:0]const u8 = undefined;
            for (&texts, [_][]const u8{ options.host, options.user, options.password, options.database }) |*text, given|
                text.* = std.heap.c_allocator.dupeSentinel(u8, given, 0) catch return;
            defer for (texts) |text| std.heap.c_allocator.free(text);
            const connection = c_abi.pg_gql_connect(texts[0], options.port, texts[1], texts[2], texts[3]) orelse return;
            defer c_abi.pg_gql_close(connection);
            const schema = c_abi.pg_gql_load_project(connection, "{\"version\":1,\"tables\":[\"deep_probe\"]}") orelse return;
            defer c_abi.pg_gql_free_schema(schema);
            const result = c_abi.pg_gql_query_graphql(connection, schema, "{ deep_probe { body } }") orelse return;
            defer c_abi.pg_gql_free_result(result);
            found.* = std.mem.count(u8, std.mem.span(c_abi.pg_gql_result_json(result) orelse return), &@as([3000]u8, @splat('[')));
        }
    }.run, .{&read})).join();
    try std.testing.expectEqual(1, read);
}
