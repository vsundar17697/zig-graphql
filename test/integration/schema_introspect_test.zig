const std = @import("std");
const pg_gql = @import("pg_gql");
const fixture = @import("fixture.zig");

test "introspection discovers the seeded schema and both directions of the album <-> artist relationship" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const schema_model = try pg_gql.executor.introspectLive(arena.allocator(), conn);

    try std.testing.expect(schema_model.collections.contains("album"));
    try std.testing.expect(schema_model.collections.contains("artist"));

    const album_object_type = schema_model.object_types.get("album").?;
    try std.testing.expect(album_object_type.fields.contains("title"));
    try std.testing.expect(album_object_type.fields.contains("artist_id"));

    const album_collection = schema_model.collections.get("album").?;
    try std.testing.expectEqualStrings("album_id", album_collection.primary_key[0]);

    const album_relationships = schema_model.relationships.get("album").?;
    const rel = album_relationships.get("artist").?;
    try std.testing.expectEqualStrings("artist", rel.target_collection);
    try std.testing.expectEqual(pg_gql.ndc_ir.RelationshipType.object, rel.relationship_type);
    try std.testing.expectEqualStrings("artist_id", rel.column_mapping.get("artist_id").?);

    // `artist` has no outgoing FK, but does get the reverse (array) relationship
    // derived from album's FK, always qualified by column (see
    // docs/decisions/0012-permanent-relationship-naming.md).
    const artist_relationships = schema_model.relationships.get("artist").?;
    const reverse_rel = artist_relationships.get("album_by_artist_id").?;
    try std.testing.expectEqualStrings("album", reverse_rel.target_collection);
    try std.testing.expectEqual(pg_gql.ndc_ir.RelationshipType.array, reverse_rel.relationship_type);
    try std.testing.expectEqualStrings("artist_id", reverse_rel.column_mapping.get("artist_id").?);
}

// has_default/is_generated must be populated from a LIVE
// database, not just fixture rows (see docs/decisions/0010's insertability
// policy and the M4 plan's pre-work item -- the live columns_query previously
// never selected column_default/is_identity/is_generated at all, so these
// silently defaulted to false against real Postgres despite being correctly
// threaded through by schema.buildSchemaModel).
test "live introspection populates has_default for a serial primary key and false for a plain NOT NULL column" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const schema_model = try pg_gql.executor.introspectLive(arena.allocator(), conn);

    const album_object_type = schema_model.object_types.get("album").?;
    try std.testing.expect(album_object_type.fields.get("album_id").?.has_default);
    try std.testing.expect(!album_object_type.fields.get("title").?.has_default);
    try std.testing.expect(!album_object_type.fields.get("album_id").?.is_generated);
}

test "explicit tracking validates the allowlist and excludes foreign keys to untracked tables" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tracked = try pg_gql.executor.introspectTrackedLive(a, conn, &.{"album"});
    try std.testing.expectEqual(@as(usize, 1), tracked.collections.count());
    try std.testing.expect(tracked.collections.get("album").?.primary_key.len == 1);
    try std.testing.expect(!tracked.relationships.contains("album"));
    try std.testing.expect(!tracked.relationships.contains("artist"));
    try std.testing.expectError(error.UnknownTrackedTable, pg_gql.executor.introspectTrackedLive(a, conn, &.{"missing_table"}));
    try std.testing.expectError(error.DuplicateTrackedTable, pg_gql.executor.introspectTrackedLive(a, conn, &.{ "album", "album" }));
}

test "metadata declares a relationship and executes it against Postgres" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const metadata = try pg_gql.schema.metadata.parse(a,
        \\{
        \\  "version": 1,
        \\  "tables": ["album", "artist"],
        \\  "relationships": [
        \\    {"source":"artist","name":"recordings","target":"album","kind":"array",
        \\     "columns":[{"source":"artist_id","target":"artist_id"}]}
        \\  ]
        \\}
    );
    var model = try pg_gql.executor.introspectTrackedLive(a, conn, metadata.tables);
    try pg_gql.schema.metadata.compileRelationships(a, &model, metadata, .none);
    const type_system = try pg_gql.graphql_schema.buildTypeSystem(a, &model, .none);
    _ = type_system;
    const query = try pg_gql.graphql_parser.parseToIr(
        a,
        "{ artist(where:{name:{_eq:\"Accept\"}}) { recordings { title } } }",
        &model,
    );
    var result = try pg_gql.executor.run(allocator, conn, &query, &model);
    defer result.deinit();
    const artists = result.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), artists.len);
    const recordings = artists[0].object.get("recordings").?.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), recordings.len);
    try std.testing.expectEqualStrings("Balls to the Wall", recordings[0].object.get("title").?.string);

    const invalid = try pg_gql.schema.metadata.parse(a,
        \\{"version":1,"tables":["album"],"relationships":[
        \\  {"source":"album","name":"performer","target":"artist","kind":"object",
        \\   "columns":[{"source":"artist_id","target":"artist_id"}]}]}
    );
    var invalid_model = try pg_gql.executor.introspectTrackedLive(a, conn, invalid.tables);
    try std.testing.expectError(
        error.UnknownRelationshipTarget,
        pg_gql.schema.metadata.compileRelationships(a, &invalid_model, invalid, .none),
    );
}

test "saved catalog rows rebuild the same tracked GraphQL schema" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = try pg_gql.executor.introspectRows(a, conn);
    const live = try pg_gql.schema.buildTrackedSchemaModel(a, catalog, .{ .tables = &.{ "album", "artist" } });
    const serialized = try pg_gql.schema.snapshot.serialize(a, catalog, &live, &.{});
    const stored = try pg_gql.schema.snapshot.parse(a, serialized);
    try std.testing.expectEqual(@as(usize, 2), stored.tables.len);
    const rebuilt = try pg_gql.schema.buildSchemaModel(a, stored);
    const live_types = try pg_gql.graphql_schema.buildTypeSystem(a, &live, .none);
    const rebuilt_types = try pg_gql.graphql_schema.buildTypeSystem(a, &rebuilt, .none);
    try std.testing.expectEqualStrings(
        try pg_gql.graphql_schema.renderSdl(a, &live_types),
        try pg_gql.graphql_schema.renderSdl(a, &rebuilt_types),
    );
    try std.testing.expectError(error.UnsupportedSchemaSnapshotVersion, pg_gql.schema.snapshot.parse(a, "{\"version\":2,\"rows\":{\"tables\":[],\"columns\":[]}}"));
}
