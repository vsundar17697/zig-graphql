const std = @import("std");
const pg_gql = @import("pg_gql");
const fixture = @import("fixture.zig");

fn insertOperation(allocator: std.mem.Allocator, title: []const u8, artist_id: i64) !pg_gql.ndc_ir.MutationOperation {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "title", .{ .string = title });
    try object.put(allocator, "artist_id", .{ .integer = artist_id });

    var arguments: pg_gql.ndc_ir.ArgumentMap = .{};
    try arguments.put(allocator, "object", .{ .object = object });

    var fields: pg_gql.ndc_ir.FieldSelection = .{};
    try fields.put(allocator, "album_id", .{ .column = .{ .column = "album_id" } });
    try fields.put(allocator, "title", .{ .column = .{ .column = "title" } });

    return .{ .name = "insert_album", .arguments = arguments, .fields = fields };
}

test "runMutation: insert_album returns affected_rows and the new row via returning" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();

    var schema_arena = std.heap.ArenaAllocator.init(allocator);
    defer schema_arena.deinit();
    const schema_model = try pg_gql.executor.introspectLive(schema_arena.allocator(), conn);

    var op_arena = std.heap.ArenaAllocator.init(allocator);
    defer op_arena.deinit();
    const oa = op_arena.allocator();

    const operation = try insertOperation(oa, "Back in Black", 1);
    const operations = try oa.dupe(pg_gql.ndc_ir.MutationOperation, &.{operation});
    const request = pg_gql.ndc_ir.MutationRequest{ .operations = operations };

    var parsed = try pg_gql.executor.runMutation(allocator, conn, &request, &schema_model);
    defer parsed.deinit();

    const results = parsed.value.object.get("operation_results").?.array;
    try std.testing.expectEqual(@as(usize, 1), results.items.len);

    const first = results.items[0].object;
    try std.testing.expectEqual(@as(i64, 1), first.get("affected_rows").?.integer);
    const returning = first.get("returning").?.array;
    try std.testing.expectEqual(@as(usize, 1), returning.items.len);
    try std.testing.expectEqualStrings("Back in Black", returning.items[0].object.get("title").?.string);

    // Clean up -- other integration tests assert exact album counts for
    // artist_id 1 against the seed data; leaving this insert in place would
    // silently corrupt every test run after this one.
    const new_album_id = returning.items[0].object.get("album_id").?.integer;
    var cleanup_pk: std.json.ObjectMap = .empty;
    try cleanup_pk.put(oa, "album_id", .{ .integer = new_album_id });
    var cleanup_args: pg_gql.ndc_ir.ArgumentMap = .{};
    try cleanup_args.put(oa, "pk_columns", .{ .object = cleanup_pk });
    const cleanup_operations = try oa.dupe(pg_gql.ndc_ir.MutationOperation, &.{.{ .name = "delete_album_by_pk", .arguments = cleanup_args }});
    var cleanup_request = pg_gql.ndc_ir.MutationRequest{ .operations = cleanup_operations };
    var cleanup_result = try pg_gql.executor.runMutation(allocator, conn, &cleanup_request, &schema_model);
    cleanup_result.deinit();
}

test "runMutation: update_album_by_pk changes the row, delete_album_by_pk removes it" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();

    var schema_arena = std.heap.ArenaAllocator.init(allocator);
    defer schema_arena.deinit();
    const schema_model = try pg_gql.executor.introspectLive(schema_arena.allocator(), conn);

    var op_arena = std.heap.ArenaAllocator.init(allocator);
    defer op_arena.deinit();
    const oa = op_arena.allocator();

    // Insert a row to update/delete, capturing its generated album_id.
    const insert_op = try insertOperation(oa, "Highway to Hell", 1);
    const insert_operations = try oa.dupe(pg_gql.ndc_ir.MutationOperation, &.{insert_op});
    var insert_request = pg_gql.ndc_ir.MutationRequest{ .operations = insert_operations };
    var insert_result = try pg_gql.executor.runMutation(allocator, conn, &insert_request, &schema_model);
    defer insert_result.deinit();
    const album_id = insert_result.value.object.get("operation_results").?.array.items[0].object.get("returning").?.array.items[0].object.get("album_id").?.integer;

    // update_album_by_pk.
    var pk_obj: std.json.ObjectMap = .empty;
    try pk_obj.put(oa, "album_id", .{ .integer = album_id });
    var set_obj: std.json.ObjectMap = .empty;
    try set_obj.put(oa, "title", .{ .string = "Renamed Title" });
    var update_args: pg_gql.ndc_ir.ArgumentMap = .{};
    try update_args.put(oa, "pk_columns", .{ .object = pk_obj });
    try update_args.put(oa, "_set", .{ .object = set_obj });
    var update_fields: pg_gql.ndc_ir.FieldSelection = .{};
    try update_fields.put(oa, "title", .{ .column = .{ .column = "title" } });

    const update_operations = try oa.dupe(pg_gql.ndc_ir.MutationOperation, &.{.{ .name = "update_album_by_pk", .arguments = update_args, .fields = update_fields }});
    var update_request = pg_gql.ndc_ir.MutationRequest{ .operations = update_operations };
    var update_result = try pg_gql.executor.runMutation(allocator, conn, &update_request, &schema_model);
    defer update_result.deinit();

    const update_first = update_result.value.object.get("operation_results").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 1), update_first.get("affected_rows").?.integer);
    try std.testing.expectEqualStrings("Renamed Title", update_first.get("returning").?.array.items[0].object.get("title").?.string);

    // delete_album_by_pk.
    var delete_pk_obj: std.json.ObjectMap = .empty;
    try delete_pk_obj.put(oa, "album_id", .{ .integer = album_id });
    var delete_args: pg_gql.ndc_ir.ArgumentMap = .{};
    try delete_args.put(oa, "pk_columns", .{ .object = delete_pk_obj });

    const delete_operations = try oa.dupe(pg_gql.ndc_ir.MutationOperation, &.{.{ .name = "delete_album_by_pk", .arguments = delete_args }});
    var delete_request = pg_gql.ndc_ir.MutationRequest{ .operations = delete_operations };
    var delete_result = try pg_gql.executor.runMutation(allocator, conn, &delete_request, &schema_model);
    defer delete_result.deinit();
    try std.testing.expectEqual(@as(i64, 1), delete_result.value.object.get("operation_results").?.array.items[0].object.get("affected_rows").?.integer);

    // delete_album_by_pk on the now-nonexistent row is a normal affected_rows: 0, not an error.
    const redelete_operations = try oa.dupe(pg_gql.ndc_ir.MutationOperation, &.{.{ .name = "delete_album_by_pk", .arguments = delete_args }});
    var redelete_request = pg_gql.ndc_ir.MutationRequest{ .operations = redelete_operations };
    var redelete_result = try pg_gql.executor.runMutation(allocator, conn, &redelete_request, &schema_model);
    defer redelete_result.deinit();
    try std.testing.expectEqual(@as(i64, 0), redelete_result.value.object.get("operation_results").?.array.items[0].object.get("affected_rows").?.integer);
}

// The correctness point docs/decisions/0011-mutation-transactions.md exists
// for: a multi-operation request is all-or-nothing, AND the connection must
// remain fully usable afterward (proving the pg_wire protocol-resync fix --
// without it, every query after this test's failed transaction would
// desynchronize and start returning wrong results).
test "runMutation: a transaction with a later FK violation rolls back the earlier operation, and the connection stays usable" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();

    var schema_arena = std.heap.ArenaAllocator.init(allocator);
    defer schema_arena.deinit();
    const schema_model = try pg_gql.executor.introspectLive(schema_arena.allocator(), conn);

    var op_arena = std.heap.ArenaAllocator.init(allocator);
    defer op_arena.deinit();
    const oa = op_arena.allocator();

    const good_op = try insertOperation(oa, "Should Be Rolled Back", 1);
    const bad_op = try insertOperation(oa, "Never Committed", 999999); // no artist 999999 -- FK violation

    const operations = try oa.dupe(pg_gql.ndc_ir.MutationOperation, &.{ good_op, bad_op });
    const request = pg_gql.ndc_ir.MutationRequest{ .operations = operations };

    const result = pg_gql.executor.runMutation(allocator, conn, &request, &schema_model);
    try std.testing.expectError(pg_gql.pg_wire.Error.ServerError, result);

    // The first (otherwise valid) operation must not have been committed.
    var check_arena = std.heap.ArenaAllocator.init(allocator);
    defer check_arena.deinit();
    var builder = pg_gql.query_builder.Builder.init(check_arena.allocator(), "album");
    try builder.select("album_id");
    builder.where(pg_gql.query_builder.column("title").eq("Should Be Rolled Back"));
    const check_query = builder.build();

    var check_result = try pg_gql.executor.run(allocator, conn, &check_query, &schema_model);
    defer check_result.deinit();
    const rows = check_result.value.array.items[0].object.get("rows").?.array;
    try std.testing.expectEqual(@as(usize, 0), rows.items.len);

    // The connection must still be protocol-synced: an ordinary query right
    // after the failed transaction must succeed and return correct data.
    var sanity_arena = std.heap.ArenaAllocator.init(allocator);
    defer sanity_arena.deinit();
    var sanity_builder = pg_gql.query_builder.Builder.init(sanity_arena.allocator(), "artist");
    try sanity_builder.select("name");
    sanity_builder.where(pg_gql.query_builder.column("artist_id").eq(1));
    const sanity_query = sanity_builder.build();

    var sanity_result = try pg_gql.executor.run(allocator, conn, &sanity_query, &schema_model);
    defer sanity_result.deinit();
    const sanity_rows = sanity_result.value.array.items[0].object.get("rows").?.array;
    try std.testing.expectEqual(@as(usize, 1), sanity_rows.items.len);
    try std.testing.expectEqualStrings("AC/DC", sanity_rows.items[0].object.get("name").?.string);
}

test "bulk insert preserves per-row defaults and rolls back on a failed row" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);

    const invalid = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  insert_album(objects:[{title:"bulk rollback",artist_id:1},{title:"bad FK",artist_id:-1}]) {
        \\    affected_rows
        \\  }
        \\}
    );
    try std.testing.expectError(error.ServerError, pg_gql.executor.runMutation(allocator, conn, &invalid, &model));
    var absent = try conn.query("SELECT count(*) FROM album WHERE title = 'bulk rollback'", &.{});
    defer absent.deinit();
    try std.testing.expectEqualStrings("0", absent.rows[0].columns[0].?);

    defer {
        var cleanup = conn.query("DELETE FROM album WHERE title IN ('bulk test explicit', 'bulk test default')", &.{}) catch unreachable;
        cleanup.deinit();
    }
    const valid = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  insert_album(objects:[
        \\    {album_id:-42,title:"bulk test explicit",artist_id:1},
        \\    {title:"bulk test default",artist_id:1}
        \\  ]) { affected_rows returning { album_id title } }
        \\}
    );
    var inserted = try pg_gql.executor.runMutation(allocator, conn, &valid, &model);
    defer inserted.deinit();
    const operation = inserted.value.object.get("operation_results").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 2), operation.get("affected_rows").?.integer);
    const rows = operation.get("returning").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(@as(i64, -42), rows[0].object.get("album_id").?.integer);
    try std.testing.expect(rows[1].object.get("album_id").?.integer > 0);

    const empty = try pg_gql.graphql_parser.parseToMutationIr(a, "mutation { insert_album(objects:[]) { affected_rows returning { title } } }");
    var result = try pg_gql.executor.runMutation(allocator, conn, &empty, &model);
    defer result.deinit();
    const empty_op = result.value.object.get("operation_results").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 0), empty_op.get("affected_rows").?.integer);
    try std.testing.expectEqual(@as(usize, 0), empty_op.get("returning").?.array.items.len);
}

test "filtered update and delete preserve rows outside their predicates" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);
    const setup = "INSERT INTO album(title,artist_id) VALUES ('where-write target',1), ('where-write control',2)";
    var seeded = try conn.query(setup, &.{});
    seeded.deinit();
    defer {
        var cleanup = conn.query("DELETE FROM album WHERE title LIKE 'where-write %'", &.{}) catch unreachable;
        cleanup.deinit();
    }

    const operation = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  update_album(where:{title:{_eq:"where-write target"},artist_id:{_in:[1,3]}},
        \\               _set:{title:"where-write changed"}) { affected_rows returning { title } }
        \\  delete_album(where:{title:{_eq:"where-write changed"}}) { affected_rows returning { title } }
        \\  none: delete_album(where:{_or:[]}) { affected_rows }
        \\}
    );
    var result = try pg_gql.executor.runMutation(allocator, conn, &operation, &model);
    defer result.deinit();
    const rows = result.value.object.get("operation_results").?.array.items;
    try std.testing.expectEqual(@as(i64, 1), rows[0].object.get("affected_rows").?.integer);
    try std.testing.expectEqual(@as(i64, 1), rows[1].object.get("affected_rows").?.integer);
    try std.testing.expectEqualStrings("where-write changed", rows[1].object.get("returning").?.array.items[0].object.get("title").?.string);
    try std.testing.expectEqual(@as(i64, 0), rows[2].object.get("affected_rows").?.integer);
    var remaining = try conn.query("SELECT title FROM album WHERE title LIKE 'where-write %'", &.{});
    defer remaining.deinit();
    try std.testing.expectEqual(@as(usize, 1), remaining.rows.len);
    try std.testing.expectEqualStrings("where-write control", remaining.rows[0].columns[0].?);

    const malformed = try pg_gql.graphql_parser.parseToMutationIr(
        a,
        "mutation { delete_album(where:{title:{_eq:null}}) { affected_rows } }",
    );
    try std.testing.expectError(error.UnsupportedComparisonValue, pg_gql.executor.runMutation(allocator, conn, &malformed, &model));
    try std.testing.expectError(error.EmptyFilter, pg_gql.graphql_parser.parseToMutationIr(
        a,
        "mutation { delete_album(where:{typo:{}}) { affected_rows } }",
    ));
}

test "upsert uses a discovered constraint and supports update and ignore" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);
    try std.testing.expect(model.collections.get("album").?.conflict_constraints.contains("album_pkey"));

    defer {
        var cleanup = conn.query("DELETE FROM album WHERE album_id = -43", &.{}) catch unreachable;
        cleanup.deinit();
    }
    const mutation = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  first: insert_album(objects:{album_id:-43,title:"first",artist_id:1},
        \\    on_conflict:{constraint:album_pkey,update_columns:[title]}) { returning { album_id title } }
        \\  second: insert_album(objects:{album_id:-43,title:"second",artist_id:2},
        \\    on_conflict:{constraint:album_pkey,update_columns:title}) { returning { album_id title artist_id } }
        \\  ignored: insert_album(objects:{album_id:-43,title:"ignored",artist_id:2},
        \\    on_conflict:{constraint:album_pkey,update_columns:[]}) { affected_rows returning { title } }
        \\}
    );
    var result = try pg_gql.executor.runMutation(allocator, conn, &mutation, &model);
    defer result.deinit();
    const operations = result.value.object.get("operation_results").?.array.items;
    const updated = operations[1].object.get("returning").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, -43), updated.get("album_id").?.integer);
    try std.testing.expectEqualStrings("second", updated.get("title").?.string);
    try std.testing.expectEqual(@as(i64, 1), updated.get("artist_id").?.integer);
    try std.testing.expectEqual(@as(i64, 0), operations[2].object.get("affected_rows").?.integer);
    try std.testing.expectEqual(@as(usize, 0), operations[2].object.get("returning").?.array.items.len);

    const invalid = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation { insert_album(objects:[],on_conflict:{constraint:artist_pkey,update_columns:[]}) { affected_rows } }
    );
    try std.testing.expectError(error.UnknownConflictConstraint, pg_gql.executor.runMutation(allocator, conn, &invalid, &model));
}

test "conflict predicate evaluates against the stored row and preserves it on a miss" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.executor.introspectLive(a, conn);
    defer {
        var cleanup = conn.query("DELETE FROM album WHERE album_id = -44", &.{}) catch unreachable;
        cleanup.deinit();
    }
    const document = try pg_gql.graphql_parser.parse(a,
        \\mutation ($expected: String!) {
        \\  seed: insert_album(objects:{album_id:-44,title:"first",artist_id:1}) { affected_rows }
        \\  hit: insert_album(objects:{album_id:-44,title:"second",artist_id:1},
        \\    on_conflict:{constraint:album_pkey,update_columns:[title],where:{title:{_eq:$expected}}}) {
        \\    affected_rows returning { title }
        \\  }
        \\  miss: insert_album(objects:{album_id:-44,title:"overwritten",artist_id:1},
        \\    on_conflict:{constraint:album_pkey,update_columns:[title],where:{title:{_eq:$expected}}}) {
        \\    affected_rows returning { title }
        \\  }
        \\}
    );
    const variables = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"expected\":\"first\"}", .{});
    const mutation = try pg_gql.graphql_parser.lowerMutation(a, document, variables, null);
    var result = try pg_gql.executor.runMutation(allocator, conn, &mutation, &model);
    defer result.deinit();
    const operations = result.value.object.get("operation_results").?.array.items;
    try std.testing.expectEqual(@as(i64, 1), operations[1].object.get("affected_rows").?.integer);
    try std.testing.expectEqual(@as(i64, 0), operations[2].object.get("affected_rows").?.integer);
    try std.testing.expectEqual(@as(usize, 0), operations[2].object.get("returning").?.array.items.len);
    var stored = try conn.query("SELECT title FROM album WHERE album_id = -44", &.{});
    defer stored.deinit();
    try std.testing.expectEqualStrings("second", stored.rows[0].columns[0].?);

    try std.testing.expectError(error.InvalidVariableValue, pg_gql.graphql_parser.lowerMutation(a, document, null, null));
}

test "ownership grants scope writes and roll back failed post-write checks" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try pg_gql.schema.buildSchemaModel(a, .{
        .tables = &.{.{ .schema_name = "pg_temp", .table_name = "owned_note" }},
        .conflict_constraints = &.{.{ .schema_name = "pg_temp", .table_name = "owned_note", .name = "owned_note_title_key" }},
        .columns = &.{
            .{ .schema_name = "pg_temp", .table_name = "owned_note", .column_name = "title", .pg_type = "text", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "owned_note", .column_name = "owner", .pg_type = "text", .nullable = false },
        },
    });
    const setup = [_][]const u8{
        "CREATE TEMP TABLE owned_note (title text UNIQUE NOT NULL, owner text NOT NULL)",
        "CREATE FUNCTION pg_temp.reassign_note() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN IF NEW.title = 'reassign' THEN NEW.owner := 'other'; END IF; RETURN NEW; END $$",
        "CREATE TRIGGER reassign_note BEFORE INSERT OR UPDATE ON owned_note FOR EACH ROW EXECUTE FUNCTION pg_temp.reassign_note()",
    };
    for (setup) |sql| {
        var result = try conn.query(sql, &.{});
        result.deinit();
    }
    const grants = try fixture.grants(a, &model, &.{.{
        .collection = "owned_note",
        .columns = &.{"title"},
        .insert_columns = &.{"title"},
        .update_columns = &.{"title"},
        .allow_delete = true,
        .owner = .{ .column = "owner", .claim = "x-hasura-user-id" },
    }});
    var claims: std.json.ObjectMap = .{};
    try claims.put(a, "x-hasura-user-id", .{ .string = "alice" });
    const alice: pg_gql.executor.Claims = .{ .signed = claims };
    const write_policy = pg_gql.executor.write_policy;
    const original = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  good: insert_owned_note(objects:{title:"kept"}) { returning { title } }
        \\  provisional: insert_owned_note(objects:{title:"rolled back"}) { affected_rows }
        \\  bad: insert_owned_note(objects:{title:"reassign"}) { affected_rows }
        \\}
    );
    const operations = try a.alloc(pg_gql.ndc_ir.MutationOperation, original.operations.len);
    for (operations, original.operations) |*out, operation| {
        out.* = try write_policy.apply(a, operation, &model, grants, alice);
    }
    var inserted = try pg_gql.executor.runMutation(allocator, conn, &.{ .operations = operations[0..1] }, &model);
    defer inserted.deinit();
    const response = inserted.value.object.get("operation_results").?.array.items[0].object;
    try std.testing.expect(response.get("policy_ok") == null);
    try std.testing.expectEqualStrings("kept", response.get("returning").?.array.items[0].object.get("title").?.string);
    try std.testing.expectError(
        error.WriteCheckFailed,
        pg_gql.executor.runMutation(allocator, conn, &.{ .operations = operations[1..] }, &model),
    );
    var stored = try conn.query("SELECT title, owner FROM owned_note", &.{});
    defer stored.deinit();
    try std.testing.expectEqual(@as(usize, 1), stored.rows.len);
    try std.testing.expectEqualStrings("kept", stored.rows[0].columns[0].?);
    try std.testing.expectEqualStrings("alice", stored.rows[0].columns[1].?);

    const denied = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation { insert_owned_note(objects:{title:"invalid",owner:"other"}) { affected_rows } }
    );
    try std.testing.expectError(error.InsertColumnDenied, write_policy.apply(a, denied.operations[0], &model, grants, alice));

    var other = try conn.query("INSERT INTO owned_note VALUES ('control','bob')", &.{});
    other.deinit();
    const writes = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  denied_update: update_owned_note(where:{title:{_eq:"control"}},_set:{title:"inaccessible"}) { affected_rows }
        \\  denied_delete: delete_owned_note(where:{title:{_eq:"control"}}) { affected_rows }
        \\  allowed_update: update_owned_note(where:{},_set:{title:"updated"}) { affected_rows returning { title } }
        \\  reassign: update_owned_note(where:{},_set:{title:"reassign"}) { affected_rows }
        \\  allowed_delete: delete_owned_note(where:{}) { affected_rows }
        \\}
    );
    const scoped = try a.alloc(pg_gql.ndc_ir.MutationOperation, writes.operations.len);
    for (scoped, writes.operations) |*out, operation| {
        out.* = try write_policy.apply(a, operation, &model, grants, alice);
    }
    var updated = try pg_gql.executor.runMutation(allocator, conn, &.{ .operations = scoped[0..3] }, &model);
    defer updated.deinit();
    const outcomes = updated.value.object.get("operation_results").?.array.items;
    for (outcomes[0..2]) |outcome| try std.testing.expectEqual(@as(i64, 0), outcome.object.get("affected_rows").?.integer);
    try std.testing.expectEqual(@as(i64, 1), outcomes[2].object.get("affected_rows").?.integer);
    try std.testing.expectError(error.WriteCheckFailed, pg_gql.executor.runMutation(allocator, conn, &.{ .operations = scoped[3..4] }, &model));
    var preserved = try conn.query("SELECT title FROM owned_note WHERE owner = 'alice'", &.{});
    defer preserved.deinit();
    try std.testing.expectEqualStrings("updated", preserved.rows[0].columns[0].?);
    var deleted = try pg_gql.executor.runMutation(allocator, conn, &.{ .operations = scoped[4..] }, &model);
    defer deleted.deinit();
    try std.testing.expectEqual(@as(i64, 1), deleted.value.object.get("operation_results").?.array.items[0].object.get("affected_rows").?.integer);
    var remaining = try conn.query("SELECT title FROM owned_note", &.{});
    defer remaining.deinit();
    try std.testing.expectEqual(@as(usize, 1), remaining.rows.len);
    try std.testing.expectEqualStrings("control", remaining.rows[0].columns[0].?);

    const conflicting = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  insert_owned_note(objects:{title:"control"}, on_conflict:{
        \\    constraint:owned_note_title_key,update_columns:[title]
        \\  }) { affected_rows returning { title } }
        \\}
    );
    conflicting.operations[0] = try write_policy.apply(a, conflicting.operations[0], &model, grants, alice);
    var conflict_result = try pg_gql.executor.runMutation(allocator, conn, &conflicting, &model);
    defer conflict_result.deinit();
    const outcome = conflict_result.value.object.get("operation_results").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 0), outcome.get("affected_rows").?.integer);
    try std.testing.expectEqual(@as(usize, 0), outcome.get("returning").?.array.items.len);

    const denied_conflict = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  insert_owned_note(objects:{title:"control"}, on_conflict:{
        \\    constraint:owned_note_title_key,update_columns:[owner]
        \\  }) { affected_rows }
        \\}
    );
    try std.testing.expectError(error.UpdateColumnDenied, write_policy.apply(a, denied_conflict.operations[0], &model, grants, alice));
}

test "atomic increments support filtered and primary-key updates with scoped permissions" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var setup = try conn.query(
        "CREATE TEMP TABLE counters (id int PRIMARY KEY, owner int, total int, score double precision, label text)",
        &.{},
    );
    setup.deinit();
    var seeded = try conn.query("INSERT INTO counters VALUES (1,10,4,1.25,'before'), (2,20,40,NULL,'other')", &.{});
    seeded.deinit();
    const model = try pg_gql.schema.buildSchemaModel(a, .{
        .tables = &.{.{ .schema_name = "pg_temp", .table_name = "counters" }},
        .primary_keys = &.{.{ .schema_name = "pg_temp", .table_name = "counters", .column_name = "id" }},
        .columns = &.{
            .{ .schema_name = "pg_temp", .table_name = "counters", .column_name = "id", .pg_type = "integer", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "counters", .column_name = "owner", .pg_type = "integer", .nullable = true },
            .{ .schema_name = "pg_temp", .table_name = "counters", .column_name = "total", .pg_type = "integer", .nullable = true },
            .{ .schema_name = "pg_temp", .table_name = "counters", .column_name = "score", .pg_type = "double precision", .nullable = true },
            .{ .schema_name = "pg_temp", .table_name = "counters", .column_name = "label", .pg_type = "text", .nullable = true },
        },
    });
    const grant: pg_gql.schema.metadata.SelectGrant = .{
        .collection = "counters",
        .columns = &.{ "total", "score", "label" },
        .update_columns = &.{ "total", "score", "label" },
        .owner = .{ .column = "owner", .claim = "x-hasura-user-id" },
    };
    const grants = try fixture.grants(a, &model, &.{grant});
    var claims: std.json.ObjectMap = .empty;
    try claims.put(a, "x-hasura-user-id", .{ .integer = 10 });
    const ten: pg_gql.executor.Claims = .{ .signed = claims };
    const write_policy = pg_gql.executor.write_policy;
    const mutation = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  update_counters(where:{}, _inc:{total:3, score:0.5}, _set:{label:"after"}) {
        \\    affected_rows returning { total score label }
        \\  }
        \\  update_counters_by_pk(pk_columns:{id:2}, _inc:{total:-1, score:2}) { total score }
        \\}
    );
    mutation.operations[0] = try write_policy.apply(a, mutation.operations[0], &model, grants, ten);
    var updated = try pg_gql.executor.runMutation(allocator, conn, &mutation, &model);
    defer updated.deinit();
    const results = updated.value.object.get("operation_results").?.array.items;
    try std.testing.expectEqual(@as(i64, 1), results[0].object.get("affected_rows").?.integer);
    const row = results[0].object.get("returning").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 7), row.get("total").?.integer);
    try std.testing.expectEqual(@as(f64, 1.75), row.get("score").?.float);
    try std.testing.expectEqualStrings("after", row.get("label").?.string);
    const other = results[1].object.get("returning").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 39), other.get("total").?.integer);
    try std.testing.expect(other.get("score").? == .null);
    const document = try pg_gql.graphql_parser.parse(a, "mutation { update_counters_by_pk(pk_columns:{id:2},_inc:{total:-1}){total kind:__typename} }");
    const fields = (try pg_gql.graphql_parser.resolveOperation(a, &document, null, null)).root_fields;
    const shaped = try pg_gql.graphql_schema.projectMutationRow(a, fields[0], results[1], "counters");
    try std.testing.expectEqual(@as(i64, 39), shaped.object.get("total").?.integer);
    try std.testing.expectEqualStrings("counters", shaped.object.get("kind").?.string);
    const missing = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"affected_rows\":0,\"returning\":[]}", .{});
    try std.testing.expect((try pg_gql.graphql_schema.projectMutationRow(a, fields[0], missing, "counters")) == .null);

    const denied = try pg_gql.graphql_parser.parseToMutationIr(a, "mutation { update_counters(where:{},_inc:{owner:1}) {affected_rows} }");
    try std.testing.expectError(error.UpdateColumnDenied, write_policy.apply(a, denied.operations[0], &model, grants, ten));
    const duplicate = try pg_gql.graphql_parser.parseToMutationIr(a, "mutation { update_counters(where:{},_inc:{total:1},_set:{total:0}) {affected_rows} }");
    try std.testing.expectError(error.DuplicateUpdateColumn, pg_gql.executor.runMutation(allocator, conn, &duplicate, &model));
    const nonnumeric = try pg_gql.graphql_parser.parseToMutationIr(a, "mutation { update_counters(where:{},_inc:{label:1}) {affected_rows} }");
    try std.testing.expectError(error.InvalidIncrementValue, pg_gql.executor.runMutation(allocator, conn, &nonnumeric, &model));

    const overflow = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  first: update_counters_by_pk(pk_columns:{id:1},_inc:{total:1}){total}
        \\  overflow: update_counters_by_pk(pk_columns:{id:2},_inc:{total:2147483647}){total}
        \\}
    );
    try std.testing.expectError(error.ServerError, pg_gql.executor.runMutation(allocator, conn, &overflow, &model));
    var stored = try conn.query("SELECT total FROM counters WHERE id = 1", &.{});
    defer stored.deinit();
    try std.testing.expectEqualStrings("7", stored.rows[0].columns[0].?);

    const denied_key = try pg_gql.graphql_parser.parseToMutationIr(a, "mutation {update_counters_by_pk(pk_columns:{id:1},_inc:{total:1}){total}}");
    try std.testing.expectError(error.ColumnDenied, write_policy.apply(a, denied_key.operations[0], &model, grants, ten));

    var keyed_grant = grant;
    keyed_grant.columns = &.{ "id", "total", "score", "label" };
    keyed_grant.allow_delete = true;
    const keyed_grants = try fixture.grants(a, &model, &.{keyed_grant});
    for ([_][]const u8{
        "CREATE FUNCTION pg_temp.reassign_counter() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN IF NEW.label = 'reassign' THEN NEW.owner := 20; END IF; RETURN NEW; END $$",
        "CREATE TRIGGER reassign_counter BEFORE UPDATE ON counters FOR EACH ROW EXECUTE FUNCTION pg_temp.reassign_counter()",
    }) |sql| {
        var trigger = try conn.query(sql, &.{});
        trigger.deinit();
    }
    const check_failure = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  first: update_counters_by_pk(pk_columns:{id:1},_inc:{total:1}){total}
        \\  reassign: update_counters_by_pk(pk_columns:{id:1},_set:{label:"reassign"}){total}
        \\}
    );
    for (check_failure.operations) |*operation| {
        operation.* = try write_policy.apply(a, operation.*, &model, keyed_grants, ten);
    }
    try std.testing.expectError(error.WriteCheckFailed, pg_gql.executor.runMutation(allocator, conn, &check_failure, &model));

    const keyed = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  denied_update: update_counters_by_pk(pk_columns:{id:2},_inc:{total:1}){total}
        \\  denied_delete: delete_counters_by_pk(id:2){id}
        \\  allowed_update: update_counters_by_pk(pk_columns:{id:1},_inc:{total:1}){total}
        \\  allowed_delete: delete_counters_by_pk(id:1){id}
        \\}
    );
    for (keyed.operations) |*operation| {
        operation.* = try write_policy.apply(a, operation.*, &model, keyed_grants, ten);
    }
    var scoped = try pg_gql.executor.runMutation(allocator, conn, &keyed, &model);
    defer scoped.deinit();
    const outcomes = scoped.value.object.get("operation_results").?.array.items;
    for (outcomes, [_]i64{ 0, 0, 1, 1 }) |result, affected| {
        try std.testing.expectEqual(affected, result.object.get("affected_rows").?.integer);
    }
    try std.testing.expectEqual(@as(i64, 8), outcomes[2].object.get("returning").?.array.items[0].object.get("total").?.integer);
    var untouched = try conn.query("SELECT id, total FROM counters", &.{});
    defer untouched.deinit();
    try std.testing.expectEqual(@as(usize, 1), untouched.rows.len);
    try std.testing.expectEqualStrings("2", untouched.rows[0].columns[0].?);
    try std.testing.expectEqualStrings("39", untouched.rows[0].columns[1].?);
}

test "delete by primary key accepts direct and grouped compound keys without mixing them" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var setup = try conn.query(
        "CREATE TEMP TABLE keyed_note (\"where\" text, sequence int, label text, PRIMARY KEY (\"where\", sequence))",
        &.{},
    );
    setup.deinit();
    var seeds = try conn.query("INSERT INTO keyed_note VALUES ('mine',1,'first'), ('mine',2,'second'), ('other',1,'third')", &.{});
    seeds.deinit();
    const model = try pg_gql.schema.buildSchemaModel(a, .{
        .tables = &.{.{ .schema_name = "pg_temp", .table_name = "keyed_note" }},
        .primary_keys = &.{
            .{ .schema_name = "pg_temp", .table_name = "keyed_note", .column_name = "where" },
            .{ .schema_name = "pg_temp", .table_name = "keyed_note", .column_name = "sequence" },
        },
        .columns = &.{
            .{ .schema_name = "pg_temp", .table_name = "keyed_note", .column_name = "where", .pg_type = "text", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "keyed_note", .column_name = "sequence", .pg_type = "integer", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "keyed_note", .column_name = "label", .pg_type = "text", .nullable = true },
        },
    });
    const invalid = [_]struct {
        source: []const u8,
        expected: anyerror,
    }{
        .{ .source = "mutation {delete_keyed_note_by_pk(where:\"mine\"){label}}", .expected = error.MissingPrimaryKeyColumn },
        .{ .source = "mutation {delete_keyed_note_by_pk(where:\"mine\",sequence:null){label}}", .expected = error.UnsupportedArgumentValue },
        .{ .source = "mutation {delete_keyed_note_by_pk(where:\"mine\",other:1){label}}", .expected = error.MissingPrimaryKeyColumn },
        .{ .source = "mutation {delete_keyed_note_by_pk(pk_columns:{where:\"mine\",sequence:1},sequence:2){label}}", .expected = error.UnexpectedArgumentShape },
    };
    for (invalid) |case| {
        const request = try pg_gql.graphql_parser.parseToMutationIr(a, case.source);
        try std.testing.expectError(case.expected, pg_gql.executor.runMutation(allocator, conn, &request, &model));
    }
    const document = try pg_gql.graphql_parser.parse(a,
        \\mutation Delete($seq: Int!) {
        \\  a: delete_keyed_note_by_pk(where:"mine", sequence:$seq) { name:label }
        \\  b: delete_keyed_note_by_pk(pk_columns:{where:"mine",sequence:2}) { name:label }
        \\  c: delete_keyed_note_by_pk(where:"mine", sequence:$seq) { name:label }
        \\}
    );
    const variables = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"seq\":1}", .{});
    const fields = (try pg_gql.graphql_parser.resolveOperation(a, &document, null, variables)).root_fields;
    const request = try pg_gql.graphql_parser.lowerMutation(a, document, variables, null);
    var deleted = try pg_gql.executor.runMutation(allocator, conn, &request, &model);
    defer deleted.deinit();
    const operations = deleted.value.object.get("operation_results").?.array.items;
    for (fields[0..2], operations[0..2], [_][]const u8{ "first", "second" }) |field, result, label| {
        const row = try pg_gql.graphql_schema.projectMutationRow(a, field, result, "keyed_note");
        try std.testing.expectEqualStrings(label, row.object.get("name").?.string);
    }
    try std.testing.expect((try pg_gql.graphql_schema.projectMutationRow(a, fields[2], operations[2], "keyed_note")) == .null);
    var remaining = try conn.query("SELECT label FROM keyed_note", &.{});
    defer remaining.deinit();
    try std.testing.expectEqual(@as(usize, 1), remaining.rows.len);
    try std.testing.expectEqualStrings("third", remaining.rows[0].columns[0].?);
}

test "relationship filters on updates and deletes enforce the related collection grant" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{
        "CREATE TEMP TABLE parent (id int PRIMARY KEY, owner int, label text)",
        "CREATE TEMP TABLE child (parent_id int, owner int, marker text)",
        "INSERT INTO parent VALUES (1,10,'first'), (2,10,'second'), (3,20,'third')",
        "INSERT INTO child VALUES (1,10,'match'), (2,20,'match'), (3,10,'match')",
    }) |sql| {
        var result = try conn.query(sql, &.{});
        result.deinit();
    }
    var model = try pg_gql.schema.buildSchemaModel(a, .{
        .tables = &.{
            .{ .schema_name = "pg_temp", .table_name = "parent" },
            .{ .schema_name = "pg_temp", .table_name = "child" },
        },
        .conflict_constraints = &.{.{ .schema_name = "pg_temp", .table_name = "parent", .name = "parent_pkey" }},
        .columns = &.{
            .{ .schema_name = "pg_temp", .table_name = "parent", .column_name = "id", .pg_type = "integer", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "parent", .column_name = "owner", .pg_type = "integer", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "parent", .column_name = "label", .pg_type = "text", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "child", .column_name = "parent_id", .pg_type = "integer", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "child", .column_name = "owner", .pg_type = "integer", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "child", .column_name = "marker", .pg_type = "text", .nullable = false },
        },
    });
    const metadata = try pg_gql.schema.metadata.parse(a,
        \\{"version":1,"tables":["parent","child"],"relationships":[
        \\ {"source":"parent","target":"child","name":"children","kind":"array",
        \\  "columns":[{"source":"id","target":"parent_id"}]}
        \\]}
    );
    try pg_gql.schema.metadata.compileRelationships(a, &model, metadata, .none);
    const parent: pg_gql.schema.metadata.SelectGrant = .{
        .collection = "parent",
        .columns = &.{ "id", "label" },
        .relationships = &.{"children"},
        .insert_columns = &.{ "id", "label" },
        .update_columns = &.{"label"},
        .allow_delete = true,
        .owner = .{ .column = "owner", .claim = "x-hasura-owner" },
    };
    var child: pg_gql.schema.metadata.SelectGrant = .{
        .collection = "child",
        .columns = &.{"parent_id"},
        .owner = .{ .column = "owner", .claim = "x-hasura-child-owner" },
    };
    const hidden = try fixture.grants(a, &model, &.{ parent, child });
    child.columns = &.{"marker"};
    const grants = try fixture.grants(a, &model, &.{ parent, child });
    var claims: std.json.ObjectMap = .empty;
    try claims.put(a, "x-hasura-owner", .{ .integer = 10 });

    const document = try pg_gql.graphql_parser.parse(a,
        \\mutation Match($marker:String!) {
        \\  update_parent(where:{children:{marker:{_eq:$marker}}},_set:{label:"updated"}){returning{id label}}
        \\  delete_parent(where:{_not:{children:{marker:{_eq:$marker}}}}){returning{id}}
        \\}
    );
    const variables = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"marker\":\"match\"}", .{});
    const fields = (try pg_gql.graphql_parser.resolveOperation(a, &document, null, variables)).root_fields;
    const operations = try a.alloc(pg_gql.ndc_ir.MutationOperation, fields.len);
    const write_policy = pg_gql.executor.write_policy;
    const first = try pg_gql.graphql_parser.lowerMutationField(a, fields[0], &model);
    try std.testing.expectError(error.MissingSessionClaim, write_policy.apply(a, first, &model, grants, .{ .signed = claims }));
    try claims.put(a, "x-hasura-child-owner", .{ .integer = 10 });
    const session: pg_gql.executor.Claims = .{ .signed = claims };
    try std.testing.expectError(error.ColumnDenied, write_policy.apply(a, first, &model, hidden, session));
    const upsert_document = try pg_gql.graphql_parser.parse(a,
        \\mutation {
        \\  insert_parent(objects:[{id:1,label:"upserted"},{id:2,label:"upserted"}],
        \\    on_conflict:{constraint:parent_pkey,update_columns:[label],where:{children:{marker:{_eq:"match"}}}}) {
        \\    affected_rows returning{id label}
        \\  }
        \\}
    );
    const upsert = try pg_gql.graphql_parser.lowerMutation(a, upsert_document, null, &model);
    upsert.operations[0] = try write_policy.apply(a, upsert.operations[0], &model, grants, session);
    var upserted = try pg_gql.executor.runMutation(allocator, conn, &upsert, &model);
    defer upserted.deinit();
    const upsert_outcome = upserted.value.object.get("operation_results").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 1), upsert_outcome.get("affected_rows").?.integer);
    try std.testing.expectEqual(@as(i64, 1), upsert_outcome.get("returning").?.array.items[0].object.get("id").?.integer);

    for (fields, operations) |field, *operation| {
        const lowered = try pg_gql.graphql_parser.lowerMutationField(a, field, &model);
        operation.* = try write_policy.apply(a, lowered, &model, grants, session);
    }

    var result = try pg_gql.executor.runMutation(allocator, conn, &.{ .operations = operations }, &model);
    defer result.deinit();
    const outcomes = result.value.object.get("operation_results").?.array.items;
    for (outcomes, [_]i64{ 1, 2 }) |outcome, id| {
        try std.testing.expectEqual(@as(i64, 1), outcome.object.get("affected_rows").?.integer);
        const row = outcome.object.get("returning").?.array.items[0].object;
        try std.testing.expectEqual(id, row.get("id").?.integer);
    }
    var stored = try conn.query("SELECT id, label FROM parent ORDER BY id", &.{});
    defer stored.deinit();
    try std.testing.expectEqual(@as(usize, 2), stored.rows.len);
    try std.testing.expectEqualStrings("updated", stored.rows[0].columns[1].?);
    try std.testing.expectEqualStrings("third", stored.rows[1].columns[1].?);
}

test "UUID primary keys and ownership claims bind through real PostgreSQL" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var created = try conn.query("CREATE TEMP TABLE uuid_note (id uuid PRIMARY KEY, owner uuid NOT NULL, title text)", &.{});
    created.deinit();
    const model = try pg_gql.schema.buildSchemaModel(a, .{
        .tables = &.{.{ .schema_name = "pg_temp", .table_name = "uuid_note" }},
        .primary_keys = &.{.{ .schema_name = "pg_temp", .table_name = "uuid_note", .column_name = "id" }},
        .columns = &.{
            .{ .schema_name = "pg_temp", .table_name = "uuid_note", .column_name = "id", .pg_type = "uuid", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "uuid_note", .column_name = "owner", .pg_type = "uuid", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "uuid_note", .column_name = "title", .pg_type = "text", .nullable = true },
        },
    });
    const types = try pg_gql.graphql_schema.buildTypeSystem(a, &model, .none);
    const document = try pg_gql.graphql_parser.parse(a,
        \\mutation Create($id:uuid!) {
        \\  insert_uuid_note(objects:{id:$id,owner:"AAAAAAAA-0000-4000-8000-000000000001",title:"kept"}){returning{id}}
        \\}
    );
    const vars = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"id\":\"bbbbbbbb-0000-4000-8000-000000000001\"}", .{});
    const resolved = try pg_gql.graphql_schema.prepare(a, &document, null, vars, &types, null);
    const operation = try pg_gql.graphql_parser.lowerMutationField(a, resolved.root_fields[0], &model);
    const grants = try fixture.grants(a, &model, &.{.{
        .collection = "uuid_note",
        .columns = &.{ "id", "title" },
        .insert_columns = &.{ "id", "title" },
        .update_columns = &.{"title"},
        .owner = .{ .column = "owner", .claim = "x-hasura-user-id" },
        .allow_explicit_owner = true,
    }});
    var claims: std.json.ObjectMap = .empty;
    try claims.put(a, "x-hasura-user-id", .{ .string = "aaaaaaaa-0000-4000-8000-000000000001" });
    const insert = try pg_gql.executor.write_policy.apply(a, operation, &model, grants, .{ .signed = claims });
    var operations = [_]pg_gql.ndc_ir.MutationOperation{insert};
    var inserted = try pg_gql.executor.runMutation(allocator, conn, &.{ .operations = &operations }, &model);
    defer inserted.deinit();

    const query = try pg_gql.graphql_parser.parseToIr(a, "{uuid_note_by_pk(id:\"bbbbbbbb-0000-4000-8000-000000000001\"){title}}", &model);
    const own = try pg_gql.executor.select_policy.apply(a, &query, &model, grants, .{ .signed = claims });
    var owned = try pg_gql.executor.run(allocator, conn, &own, &model);
    defer owned.deinit();
    const rows = owned.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqualStrings("kept", rows[0].object.get("title").?.string);

    try claims.put(a, "x-hasura-user-id", .{ .string = "aaaaaaaa-0000-4000-8000-000000000002" });
    const anothers = try pg_gql.executor.select_policy.apply(a, &query, &model, grants, .{ .signed = claims });
    var denied = try pg_gql.executor.run(allocator, conn, &anothers, &model);
    defer denied.deinit();
    try std.testing.expectEqual(@as(usize, 0), denied.value.array.items[0].object.get("rows").?.array.items.len);
}

test "JSONB writes preserve structured and string values and filters work on stored documents" {
    const allocator = std.testing.allocator;
    const conn = try fixture.connect(allocator);
    defer conn.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var created = try conn.query("CREATE TEMP TABLE json_note (id int PRIMARY KEY, payload jsonb)", &.{});
    created.deinit();
    const model = try pg_gql.schema.buildSchemaModel(a, .{
        .tables = &.{.{ .schema_name = "pg_temp", .table_name = "json_note" }},
        .columns = &.{
            .{ .schema_name = "pg_temp", .table_name = "json_note", .column_name = "id", .pg_type = "integer", .nullable = false },
            .{ .schema_name = "pg_temp", .table_name = "json_note", .column_name = "payload", .pg_type = "jsonb", .nullable = true },
        },
    });
    const insert = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  insert_json_note(objects:[{id:1,payload:{tags:["red","blue"]}},{id:2,payload:"ordinary text"}]) {
        \\    affected_rows returning { payload }
        \\  }
        \\}
    );
    var inserted = try pg_gql.executor.runMutation(allocator, conn, &insert, &model);
    defer inserted.deinit();
    const rows = inserted.value.object.get("operation_results").?.array.items[0].object.get("returning").?.array.items;
    try std.testing.expectEqualStrings("ordinary text", rows[1].object.get("payload").?.string);

    const query = try pg_gql.graphql_parser.parseToIr(a, "{json_note(where:{payload:{_contains:{tags:[\"blue\"]}}}){id payload}}", &model);
    var filtered = try pg_gql.executor.run(allocator, conn, &query, &model);
    defer filtered.deinit();
    const matches = filtered.value.array.items[0].object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqual(@as(i64, 1), matches[0].object.get("id").?.integer);

    for ([_][]const u8{
        "_has_key:\"tags\"",
        "_has_keys_any:[\"absent\",\"tags\"]",
        "_has_keys_all:[\"tags\"]",
        "_has_keys_all:[\"tags\",\"absent\"]",
        "_has_keys_any:[]",
        "_has_keys_all:[]",
    }, [_]usize{ 1, 1, 1, 0, 0, 2 }) |condition, expected| {
        const source = try std.fmt.allocPrint(a, "{{json_note(where:{{payload:{{{s}}}}}){{id}}}}", .{condition});
        const key_query = try pg_gql.graphql_parser.parseToIr(a, source, &model);
        var response = try pg_gql.executor.run(allocator, conn, &key_query, &model);
        defer response.deinit();
        try std.testing.expectEqual(expected, response.value.array.items[0].object.get("rows").?.array.items.len);
    }

    const changes = try pg_gql.graphql_parser.parseToMutationIr(a,
        \\mutation {
        \\  add:update_json_note(where:{},_append:{payload:{nested:{remove:1,keep:2}}}) {affected_rows}
        \\  remove:update_json_note(where:{},_delete_at_path:{payload:["nested","remove"]}) {returning{payload}}
        \\}
    );
    const grants = try fixture.grants(a, &model, &.{.{
        .collection = "json_note",
        .columns = &.{"payload"},
        .update_columns = &.{"payload"},
        .owner = .{ .column = "id", .claim = "x-hasura-owner" },
    }});
    var claims: std.json.ObjectMap = .empty;
    try claims.put(a, "x-hasura-owner", .{ .integer = 1 });
    for (changes.operations) |*op| {
        op.* = try pg_gql.executor.write_policy.apply(a, op.*, &model, grants, .{ .signed = claims });
    }
    var changed = try pg_gql.executor.runMutation(allocator, conn, &changes, &model);
    defer changed.deinit();
    const outcomes = changed.value.object.get("operation_results").?.array.items;
    try std.testing.expectEqual(@as(i64, 1), outcomes[0].object.get("affected_rows").?.integer);
    const after = outcomes[1].object.get("returning").?.array.items[0].object.get("payload").?.object;
    const nested = after.get("nested").?.object;
    try std.testing.expectEqual(@as(i64, 2), nested.get("keep").?.integer);
    try std.testing.expect(nested.get("remove") == null);

    const duplicate = try pg_gql.graphql_parser.parseToMutationIr(a, "mutation {update_json_note(where:{},_append:{payload:{}},_delete_key:{payload:\"a\"}){affected_rows}}");
    try std.testing.expectError(error.DuplicateUpdateColumn, pg_gql.executor.runMutation(allocator, conn, &duplicate, &model));
}
