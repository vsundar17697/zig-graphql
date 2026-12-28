const std = @import("std");
const pg_gql = @import("pg_gql");
const fixture = @import("fixture.zig");

// M4.6 checkpoint: the same parse -> resolve -> lower -> executor.run ->
// envelope pipeline `http_server/graphql_route.zig` runs per request,
// exercised directly against real Postgres (the HTTP transport layer itself
// is thin glue already covered by compilation + a manual curl smoke test,
// not worth re-deriving a fake HTTP request for).

fn connect(allocator: std.mem.Allocator) !*pg_gql.pg_wire.Connection {
    return fixture.connect(allocator);
}

test "/v1/graphql pipeline: __typename, object relationship reshaping, and multiple root fields" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const schema_model = try pg_gql.executor.introspectLive(a, conn);

    const document = try pg_gql.graphql_parser.parse(a,
        \\{
        \\  album(where: {artist_id: {_eq: 1}}, order_by: [{title: asc}]) {
        \\    __typename
        \\    title
        \\    artist { __typename name }
        \\  }
        \\  artist(where: {name: {_eq: "Accept"}}) { name }
        \\}
    );
    const resolved = try pg_gql.graphql_parser.resolveOperation(a, &document, null, null);
    try std.testing.expectEqual(pg_gql.graphql_parser.OperationType.query, resolved.operation_type);
    try std.testing.expectEqual(@as(usize, 2), resolved.root_fields.len);

    var outcomes: std.ArrayListUnmanaged(pg_gql.graphql_schema.FieldOutcome) = .empty;
    for (resolved.root_fields) |field| {
        const query = try pg_gql.graphql_parser.lowerRootField(a, .query, field, &schema_model);
        var result = try pg_gql.executor.run(allocator, conn, &query, &schema_model);
        defer result.deinit();
        // Deep-copy the row set into the long-lived arena `a` (rather than
        // the per-field `result`'s own arena, which is about to be freed) by
        // round-tripping through JSON text -- adequate for a test, not a
        // pattern the real route uses (see graphql_route.zig, which instead
        // keeps every `result` alive until the whole response is serialized).
        const text = try std.json.Stringify.valueAlloc(allocator, result.value.array.items[0], .{});
        defer allocator.free(text);
        const copied = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
        try outcomes.append(a, .{ .ok = copied });
    }

    const envelope = try pg_gql.graphql_schema.buildQueryEnvelope(a, &schema_model, resolved.root_fields, outcomes.items);
    try std.testing.expect(envelope.object.get("errors") == null);

    const data = envelope.object.get("data").?.object;
    const albums = data.get("album").?.array;
    try std.testing.expectEqual(@as(usize, 2), albums.items.len);
    try std.testing.expectEqualStrings("album", albums.items[0].object.get("__typename").?.string);
    try std.testing.expectEqualStrings("For Those About To Rock We Salute You", albums.items[0].object.get("title").?.string);

    // Object relationship reshapes to a single object, not an array.
    const artist_obj = albums.items[0].object.get("artist").?.object;
    try std.testing.expectEqualStrings("artist", artist_obj.get("__typename").?.string);
    try std.testing.expectEqualStrings("AC/DC", artist_obj.get("name").?.string);

    const artists = data.get("artist").?.array;
    try std.testing.expectEqual(@as(usize, 1), artists.items.len);
    try std.testing.expectEqualStrings("Accept", artists.items[0].object.get("name").?.string);
}

test "/v1/graphql pipeline: aggregate reshaping into the nested GraphQL shape" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const schema_model = try pg_gql.executor.introspectLive(a, conn);

    const document = try pg_gql.graphql_parser.parse(a,
        \\{ album_aggregate(where: {artist_id: {_eq: 1}}, order_by: {album_id: asc}) {
        \\    aggregate { count max { album_id } }
        \\    summary: aggregate {
        \\      total: count highest: max { id: album_id }
        \\      distinctArtists: count(columns: artist_id, distinct: true)
        \\      distinctPairs: count(columns: [artist_id, title], distinct: true)
        \\      pairs: count(columns: [artist_id, title])
        \\    }
        \\    first: nodes { value: artist_id artist { artist_id } }
        \\    second: nodes { value: title __typename }
        \\  }
        \\}
    );
    const resolved = try pg_gql.graphql_parser.resolveOperation(a, &document, null, null);
    const field = resolved.root_fields[0];

    const query = try pg_gql.graphql_parser.lowerRootField(a, .query, field, &schema_model);
    var result = try pg_gql.executor.run(allocator, conn, &query, &schema_model);
    defer result.deinit();

    const envelope = try pg_gql.graphql_schema.buildQueryEnvelope(a, &schema_model, &.{field}, &.{.{ .ok = result.value.array.items[0] }});

    const answered = envelope.object.get("data").?.object.get("album_aggregate").?.object;
    const aggregate = answered.get("aggregate").?.object;
    try std.testing.expectEqual(@as(i64, 2), aggregate.get("count").?.integer);
    try std.testing.expect(aggregate.get("max").?.object.get("album_id").?.integer > 0);
    const summary = answered.get("summary").?.object;
    try std.testing.expectEqual(@as(i64, 2), summary.get("total").?.integer);
    try std.testing.expectEqual(aggregate.get("max").?.object.get("album_id").?.integer, summary.get("highest").?.object.get("id").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.get("distinctArtists").?.integer);
    try std.testing.expectEqual(@as(i64, 2), summary.get("distinctPairs").?.integer);
    try std.testing.expectEqual(@as(i64, 2), summary.get("pairs").?.integer);
    const first = answered.get("first").?.array.items;
    const second = answered.get("second").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), first.len);
    try std.testing.expectEqual(@as(usize, 2), second.len);
    try std.testing.expectEqual(@as(usize, 2), first[0].object.count());
    try std.testing.expectEqual(@as(i64, 1), first[0].object.get("artist").?.object.get("artist_id").?.integer);
    try std.testing.expect(second[0].object.get("value").? == .string);
    try std.testing.expectEqualStrings("album", second[0].object.get("__typename").?.string);

    for ([_][]const u8{
        "{ album_aggregate(limit: 1) { aggregate { max { album_id } } nodes { __typename } } }",
        "{ album_aggregate(limit: 0) { nodes { __typename } } }",
    }, [_]usize{ 1, 0 }) |source, expected_rows| {
        const operation = try pg_gql.graphql_parser.parse(a, source);
        const fields = (try pg_gql.graphql_parser.resolveOperation(a, &operation, null, null)).root_fields;
        const lowered = try pg_gql.graphql_parser.lowerRootField(a, .query, fields[0], &schema_model);
        var row_result = try pg_gql.executor.run(allocator, conn, &lowered, &schema_model);
        defer row_result.deinit();
        const response = try pg_gql.graphql_schema.buildQueryEnvelope(a, &schema_model, fields, &.{.{ .ok = row_result.value.array.items[0] }});
        const nodes = response.object.get("data").?.object.get("album_aggregate").?.object.get("nodes").?.array.items;
        try std.testing.expectEqual(expected_rows, nodes.len);
        if (expected_rows > 0) {
            try std.testing.expectEqual(@as(usize, 1), nodes[0].object.count());
            try std.testing.expectEqualStrings("album", nodes[0].object.get("__typename").?.string);
        }
    }
}

test "/v1/graphql pipeline: a lowering error for one field becomes a path-tagged error, not a request failure" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const schema_model = try pg_gql.executor.introspectLive(a, conn);

    const document = try pg_gql.graphql_parser.parse(a, "{ nonexistent_collection { title } }");
    const resolved = try pg_gql.graphql_parser.resolveOperation(a, &document, null, null);
    const field = resolved.root_fields[0];

    const outcome: pg_gql.graphql_schema.FieldOutcome = if (pg_gql.graphql_parser.lowerRootField(a, .query, field, &schema_model)) |_|
        unreachable
    else |err|
        .{ .err = @errorName(err) };

    const envelope = try pg_gql.graphql_schema.buildQueryEnvelope(a, &schema_model, &.{field}, &.{outcome});
    try std.testing.expect(envelope.object.get("data").?.object.get("nonexistent_collection").? == .null);
    try std.testing.expectEqual(@as(usize, 1), envelope.object.get("errors").?.array.items.len);
}

test "GraphQL singleton order_by executes with explicit null ordering in Postgres" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema_model = try pg_gql.executor.introspectLive(a, conn);
    const query = try pg_gql.graphql_parser.parseToIr(
        a,
        "{ album(order_by: {title: desc_nulls_first}, limit: 2) { title } }",
        &schema_model,
    );
    const rendered = try pg_gql.sql_gen.generate(a, &query, &schema_model);
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, " DESC NULLS FIRST") != null);
    var result = try pg_gql.executor.run(allocator, conn, &query, &schema_model);
    defer result.deinit();
    const rows = result.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("Let There Be Rock", rows[0].object.get("title").?.string);
    try std.testing.expectEqualStrings("For Those About To Rock We Salute You", rows[1].object.get("title").?.string);
}

test "GraphQL by-primary-key returns one nested object or null" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);

    const document = try pg_gql.graphql_parser.parse(a,
        \\query Lookup($id: Int!) {
        \\  hit: album_by_pk(album_id: $id) { __typename title artist { name } }
        \\  miss: album_by_pk(album_id: -1) { title }
        \\}
    );
    const variables = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"id\":1}", .{});
    const resolved = try pg_gql.graphql_parser.resolveOperation(a, &document, null, variables);
    var results: [2]std.json.Parsed(std.json.Value) = undefined;
    var count: usize = 0;
    defer for (results[0..count]) |*result| result.deinit();
    var outcomes: [2]pg_gql.graphql_schema.FieldOutcome = undefined;
    for (resolved.root_fields, &results, &outcomes) |field, *result, *outcome| {
        const query = try pg_gql.graphql_parser.lowerRootField(a, .query, field, &model);
        result.* = try pg_gql.executor.run(allocator, conn, &query, &model);
        count += 1;
        outcome.* = .{ .ok = result.value.array.items[0] };
    }
    const response = try pg_gql.graphql_schema.buildQueryEnvelope(a, &model, resolved.root_fields, &outcomes);
    const data = response.object.get("data").?.object;
    const hit = data.get("hit").?.object;
    try std.testing.expectEqualStrings("album", hit.get("__typename").?.string);
    try std.testing.expectEqualStrings("AC/DC", hit.get("artist").?.object.get("name").?.string);
    try std.testing.expect(data.get("miss").? == .null);
}

test "scoped executor confines equivalent GraphQL and Zig queries to the verified owner" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);
    const policy = pg_gql.executor.select_policy;
    const grant: policy.Grant = .{
        .collection = "album",
        .columns = &.{"title"},
        .owner = .{ .column = "artist_id", .claim = "x-hasura-user-id" },
        .limit = 1,
    };
    const graph = try pg_gql.graphql_parser.parseToIr(a, "{ album(order_by:{title:asc},limit:9) { title } }", &model);
    var builder = pg_gql.query_builder.Builder.init(a, "album");
    try builder.select("title");
    try builder.orderBy(&.{pg_gql.query_builder.column("title").asc()});
    const zig = builder.build();
    var claims: std.json.ObjectMap = .empty;

    try std.testing.expectError(error.MissingSessionClaim, policy.run(allocator, conn, &graph, &model, grant, &claims));
    try claims.put(a, "x-hasura-user-id", .{ .integer = 1 });
    var first = try policy.run(allocator, conn, &graph, &model, grant, &claims);
    defer first.deinit();
    const first_rows = first.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), first_rows.len);
    try std.testing.expectEqualStrings("For Those About To Rock We Salute You", first_rows[0].object.get("title").?.string);

    try claims.put(a, "x-hasura-user-id", .{ .integer = 2 });
    var second = try policy.run(allocator, conn, &zig, &model, grant, &claims);
    defer second.deinit();
    const second_rows = second.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), second_rows.len);
    try std.testing.expectEqualStrings("Balls to the Wall", second_rows[0].object.get("title").?.string);

    const hidden = try pg_gql.graphql_parser.parseToIr(a, "{ album(where:{artist_id:{_eq:1}}) { title } }", &model);
    try std.testing.expectError(error.ColumnDenied, policy.run(allocator, conn, &hidden, &model, grant, &claims));
    const hidden_group = try pg_gql.graphql_parser.parseToIr(a, "{album(distinct_on:artist_id){title}}", &model);
    try std.testing.expectError(error.ColumnDenied, policy.run(allocator, conn, &hidden_group, &model, grant, &claims));
    const relation = try pg_gql.graphql_parser.parseToIr(a, "{ album { title artist { name } } }", &model);
    try std.testing.expectError(error.UnsupportedPolicyQuery, policy.run(allocator, conn, &relation, &model, grant, &claims));
    const aggregate = try pg_gql.graphql_parser.parseToIr(a, "{ album_aggregate { aggregate { count } } }", &model);
    try std.testing.expectError(error.AggregateDenied, policy.run(allocator, conn, &aggregate, &model, grant, &claims));
    const nodes_only = try pg_gql.graphql_parser.parseToIr(a, "{ album_aggregate { nodes { __typename } } }", &model);
    try std.testing.expectError(error.AggregateDenied, policy.run(allocator, conn, &nodes_only, &model, grant, &claims));

    var aggregate_grant = grant;
    aggregate_grant.allow_aggregates = true;
    aggregate_grant.limit = null;
    const hidden_count = try pg_gql.graphql_parser.parseToIr(a, "{ album_aggregate { aggregate { count(columns: [title, artist_id]) } } }", &model);
    try std.testing.expectError(error.ColumnDenied, policy.run(allocator, conn, &hidden_count, &model, aggregate_grant, &claims));
    var counted = try policy.run(allocator, conn, &aggregate, &model, aggregate_grant, &claims);
    defer counted.deinit();
    const aggregates = counted.value.array.items[0].object.get("aggregates").?.object;
    try std.testing.expectEqual(@as(i64, 1), aggregates.get("aggregate.count").?.integer);

    const other_owner = try pg_gql.graphql_parser.parseToIr(a, "{ album(where:{title:{_eq:\"Let There Be Rock\"}}) { title } }", &model);
    var filtered = try policy.run(allocator, conn, &other_owner, &model, grant, &claims);
    defer filtered.deinit();
    try std.testing.expectEqual(@as(usize, 0), filtered.value.array.items[0].object.get("rows").?.array.items.len);
}

test "authorization scopes each nested projection and EXISTS scan" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);
    const policy = pg_gql.executor.select_policy;

    var grants: policy.GrantMap = .{};
    try grants.put(a, "artist", .{
        .collection = "artist",
        .columns = &.{"name"},
        .relationships = &.{"album_by_artist_id"},
    });
    try grants.put(a, "album", .{
        .collection = "album",
        .columns = &.{"title"},
        .owner = .{ .column = "artist_id", .claim = "x-hasura-user-id" },
    });
    var claims: std.json.ObjectMap = .{};
    try claims.put(a, "x-hasura-user-id", .{ .integer = 1 });
    const session: policy.SessionClaims = .{ .values = &claims };
    const projection = try pg_gql.graphql_parser.parseToIr(
        a,
        "{ artist(order_by:{name:asc}) { name album_by_artist_id { title } } }",
        &model,
    );
    const scoped = try policy.applyRole(a, &projection, &model, grants, session);
    var projected = try pg_gql.executor.run(allocator, conn, &scoped, &model);
    defer projected.deinit();
    const artists = projected.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), artists.len);
    for (artists) |artist| {
        const name = artist.object.get("name").?.string;
        const expected: usize = if (std.mem.eql(u8, name, "AC/DC")) 2 else 0;
        try std.testing.expectEqual(expected, artist.object.get("album_by_artist_id").?.object.get("rows").?.array.items.len);
    }

    const filter = try pg_gql.graphql_parser.parseToIr(
        a,
        "{ artist(where:{album_by_artist_id:{}}) { name } }",
        &model,
    );
    const filter_scoped = try policy.applyRole(a, &filter, &model, grants, session);
    var filtered = try pg_gql.executor.run(allocator, conn, &filter_scoped, &model);
    defer filtered.deinit();
    const rows = filtered.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("AC/DC", rows[0].object.get("name").?.string);

    grants.getPtr("album").?.limit = 0;
    const zero_limit = try policy.applyRole(a, &filter, &model, grants, session);
    var excluded = try pg_gql.executor.run(allocator, conn, &zero_limit, &model);
    defer excluded.deinit();
    try std.testing.expectEqual(@as(usize, 0), excluded.value.array.items[0].object.get("rows").?.array.items.len);
}

test "same-table relationships correlate against the outer row" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = try pg_gql.executor.introspectLive(a, conn);
    const metadata = try pg_gql.schema.metadata.parse(a,
        \\{"version":1,"tables":["album"],"relationships":[
        \\ {"source":"album","target":"album","name":"siblings","kind":"array",
        \\  "columns":[{"source":"artist_id","target":"artist_id"}]}
        \\]}
    );
    try pg_gql.schema.metadata.compileRelationships(a, &model, metadata);
    const document = try pg_gql.graphql_parser.parseToIr(
        a,
        "{ album(where:{album_id:{_eq:1}}) { title siblings { title } } }",
        &model,
    );
    const policy = pg_gql.executor.select_policy;
    var grants: policy.GrantMap = .{};
    try grants.put(a, "album", .{
        .collection = "album",
        .columns = &.{ "title", "album_id" },
        .relationships = &.{"siblings"},
    });
    const claims: std.json.ObjectMap = .{};
    const authorized = try policy.applyRole(a, &document, &model, grants, .{ .values = &claims });
    var result = try pg_gql.executor.run(allocator, conn, &authorized, &model);
    defer result.deinit();
    const rows = result.value.array.items[0].object.get("rows").?.array.items;
    const siblings = rows[0].object.get("siblings").?.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), siblings.len);
}

test "distinct groups and empty conditional projections preserve response shapes" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);

    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "{album(distinct_on:artist_id,order_by:[{artist_id:asc},{title:desc}],limit:1){title}}", .expected = "{\"album\":[{\"title\":\"Let There Be Rock\"}]}" },
        .{ .source = "{album(distinct_on:[artist_id],order_by:[{artist_id:asc},{title:desc}],offset:1){title}}", .expected = "{\"album\":[{\"title\":\"Balls to the Wall\"}]}" },
        .{ .source = "{album_aggregate(distinct_on:artist_id,order_by:[{artist_id:asc},{title:desc}]){aggregate{count} nodes{title}}}", .expected = "{\"album_aggregate\":{\"aggregate\":{\"count\":2},\"nodes\":[{\"title\":\"Let There Be Rock\"},{\"title\":\"Balls to the Wall\"}]}}" },
        .{ .source = "{artist_by_pk(artist_id:1){album_by_artist_id(distinct_on:artist_id,order_by:[{artist_id:asc},{title:desc}]){title}}}", .expected = "{\"artist_by_pk\":{\"album_by_artist_id\":[{\"title\":\"Let There Be Rock\"}]}}" },
        .{ .source = "{album(distinct_on:[title,artist_id],order_by:[{artist_id:asc},{title:desc}],limit:1){title}}", .expected = "{\"album\":[{\"title\":\"Let There Be Rock\"}]}" },
        .{ .source = "{album_by_pk(album_id:1){title @skip(if:true)}}", .expected = "{\"album_by_pk\":{}}" },
        .{ .source = "{album(limit:1){title @skip(if:true)}}", .expected = "{\"album\":[{}]}" },
        .{ .source = "{album_by_pk(album_id:1){artist{name @skip(if:true)}}}", .expected = "{\"album_by_pk\":{\"artist\":{}}}" },
        .{ .source = "{artist_by_pk(artist_id:1){album_by_artist_id{title @skip(if:true)}}}", .expected = "{\"artist_by_pk\":{\"album_by_artist_id\":[{},{}]}}" },
        .{ .source = "{album_aggregate(limit:1){aggregate{max{album_id @skip(if:true)}} nodes{title @skip(if:true)}}}", .expected = "{\"album_aggregate\":{\"aggregate\":{\"max\":{}},\"nodes\":[{}]}}" },
    };
    for (cases) |case| {
        const document = try pg_gql.graphql_parser.parse(a, case.source);
        const fields = (try pg_gql.graphql_parser.resolveOperation(a, &document, null, null)).root_fields;
        const query = try pg_gql.graphql_parser.lowerRootField(a, .query, fields[0], &model);
        var result = try pg_gql.executor.run(allocator, conn, &query, &model);
        defer result.deinit();
        const envelope = try pg_gql.graphql_schema.buildQueryEnvelope(a, &model, fields, &.{.{ .ok = result.value.array.items[0] }});
        const actual = try std.json.Stringify.valueAlloc(a, envelope.object.get("data").?, .{});
        try std.testing.expectEqualStrings(case.expected, actual);
    }

    try std.testing.expectError(error.InvalidDistinctOrder, pg_gql.graphql_parser.parseToIr(a, "{album(distinct_on:artist_id,order_by:{title:asc}){title}}", &model));
    const unknown = try pg_gql.graphql_parser.parseToIr(a, "{album(distinct_on:unknown){title}}", &model);
    try std.testing.expectError(error.InvalidDistinctColumn, pg_gql.executor.run(allocator, conn, &unknown, &model));
}

test "ordering by a related object hides denied targets from the sort key" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var model = try pg_gql.executor.introspectLive(a, conn);
    const metadata = try pg_gql.schema.metadata.parse(a,
        \\{"version":1,"tables":["album"],"relationships":[
        \\ {"source":"album","target":"album","name":"same_album","kind":"object",
        \\  "columns":[{"source":"album_id","target":"album_id"}]}
        \\]}
    );
    try pg_gql.schema.metadata.compileRelationships(a, &model, metadata);
    const doc = try pg_gql.graphql_parser.parse(a,
        \\query Ranked($order:[album_order_by!]) {
        \\  album(order_by:$order) { title }
        \\}
    );
    const vars = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"order\":[{\"artist\":{\"artist_id\":\"desc_nulls_last\"}},{\"album_id\":\"asc\"}]}", .{});
    const fields = (try pg_gql.graphql_parser.resolveOperation(a, &doc, null, vars)).root_fields;
    const query = try pg_gql.graphql_parser.lowerRootField(a, .query, fields[0], &model);
    var admin = try pg_gql.executor.run(allocator, conn, &query, &model);
    defer admin.deinit();
    const admin_rows = admin.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqualStrings("Balls to the Wall", admin_rows[0].object.get("title").?.string);
    const multi_hop = try pg_gql.graphql_parser.parseToIr(a, "{album(order_by:{same_album:{artist:{artist_id:desc}}},limit:1){title}}", &model);
    var nested = try pg_gql.executor.run(allocator, conn, &multi_hop, &model);
    defer nested.deinit();
    const ranked = nested.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqualStrings("Balls to the Wall", ranked[0].object.get("title").?.string);

    const policy = pg_gql.executor.select_policy;
    var grants: policy.GrantMap = .{};
    try grants.put(a, "album", .{ .collection = "album", .columns = &.{ "title", "album_id" }, .relationships = &.{"artist"} });
    var claims: std.json.ObjectMap = .empty;
    try claims.put(a, "owner", .{ .integer = 1 });
    const session: policy.SessionClaims = .{ .values = &claims };
    try std.testing.expectError(error.SelectDenied, policy.applyRole(a, &query, &model, grants, session));
    try grants.put(a, "artist", .{
        .collection = "artist",
        .columns = &.{"name"},
        .owner = .{ .column = "artist_id", .claim = "owner" },
    });
    try std.testing.expectError(error.ColumnDenied, policy.applyRole(a, &query, &model, grants, session));

    grants.getPtr("artist").?.columns = &.{"artist_id"};
    const scoped = try policy.applyRole(a, &query, &model, grants, session);
    var ordered = try pg_gql.executor.run(allocator, conn, &scoped, &model);
    defer ordered.deinit();
    const scoped_rows = ordered.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), scoped_rows.len);
    try std.testing.expectEqualStrings("For Those About To Rock We Salute You", scoped_rows[0].object.get("title").?.string);
    try std.testing.expectEqualStrings("Balls to the Wall", scoped_rows[2].object.get("title").?.string);
}

test "ordering by array aggregates uses related grants and their row caps" {
    const allocator = std.testing.allocator;
    const conn = try connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);
    const policy = pg_gql.executor.select_policy;
    var grants: policy.GrantMap = .{};
    try grants.put(a, "artist", .{ .collection = "artist", .columns = &.{ "artist_id", "name" }, .relationships = &.{"album_by_artist_id"} });
    try grants.put(a, "album", .{ .collection = "album", .columns = &.{"title"} });
    var claims: std.json.ObjectMap = .empty;
    try claims.put(a, "artist", .{ .integer = 2 });
    const session: policy.SessionClaims = .{ .values = &claims };
    const query = try pg_gql.graphql_parser.parseToIr(
        a,
        "{artist(order_by:[{album_by_artist_id_aggregate:{count:desc}},{artist_id:desc}],limit:1){name}}",
        &model,
    );
    try std.testing.expectError(error.AggregateDenied, policy.applyRole(a, &query, &model, grants, session));

    const albums = grants.getPtr("album").?;
    albums.allow_aggregates = true;
    for ([_]?u32{ null, 1 }, [_][]const u8{ "AC/DC", "Accept" }) |cap, expected| {
        albums.limit = cap;
        const scoped = try policy.applyRole(a, &query, &model, grants, session);
        var rows = try pg_gql.executor.run(allocator, conn, &scoped, &model);
        defer rows.deinit();
        const first = rows.value.array.items[0].object.get("rows").?.array.items[0].object;
        try std.testing.expectEqualStrings(expected, first.get("name").?.string);
    }
    albums.limit = null;
    albums.owner = .{ .column = "artist_id", .claim = "artist" };
    const filtered = try policy.applyRole(a, &query, &model, grants, session);
    var filtered_rows = try pg_gql.executor.run(allocator, conn, &filtered, &model);
    defer filtered_rows.deinit();
    try std.testing.expectEqualStrings("Accept", filtered_rows.value.array.items[0].object.get("rows").?.array.items[0].object.get("name").?.string);

    const max = try pg_gql.graphql_parser.parseToIr(a, "{artist(order_by:{album_by_artist_id_aggregate:{max:{album_id:desc}}},limit:1){name}}", &model);
    try std.testing.expectError(error.ColumnDenied, policy.applyRole(a, &max, &model, grants, session));
    albums.columns = &.{"album_id"};
    albums.limit = 1;
    const scoped_max = try policy.applyRole(a, &max, &model, grants, session);
    var max_rows = try pg_gql.executor.run(allocator, conn, &scoped_max, &model);
    defer max_rows.deinit();
    // PostgreSQL sorts the empty maximum first for DESC with default nulls.
    try std.testing.expectEqualStrings("AC/DC", max_rows.value.array.items[0].object.get("rows").?.array.items[0].object.get("name").?.string);

    const path_filter: pg_gql.ndc_ir.Expression = .{ .binary_op = .{
        .column = .{ .name = "title" },
        .operator = .eq,
        .value = .{ .scalar = .{ .string = "Balls to the Wall" } },
    } };
    query.order_by[0].path_predicates = &.{path_filter};
    try std.testing.expectError(error.ColumnDenied, policy.applyRole(a, &query, &model, grants, session));
    albums.columns = &.{"title"};
    const with_filter = try policy.applyRole(a, &query, &model, grants, session);
    var with_filter_rows = try pg_gql.executor.run(allocator, conn, &with_filter, &model);
    defer with_filter_rows.deinit();
    try std.testing.expectEqualStrings("Accept", with_filter_rows.value.array.items[0].object.get("rows").?.array.items[0].object.get("name").?.string);

    const invalid = try pg_gql.graphql_parser.parseToIr(a, "{artist(order_by:{album_by_artist_id_aggregate:{sum:{title:desc}}}){name}}", &model);
    try std.testing.expectError(error.InvalidOrderColumn, pg_gql.executor.run(allocator, conn, &invalid, &model));
}
