const std = @import("std");
const schema = @import("schema");
const load = @import("load.zig");
const conversion = @import("convert.zig");
const Value = std.json.Value;

const catalog: schema.IntrospectionRows = .{
    .tables = &.{
        .{ .schema_name = "public", .table_name = "account" },
        .{ .schema_name = "public", .table_name = "todo" },
    },
    .columns = &.{
        .{ .table_name = "account", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "account", .column_name = "name", .pg_type = "text", .nullable = false },
        .{ .table_name = "todo", .column_name = "id", .pg_type = "integer", .nullable = false, .has_default = true },
        .{ .table_name = "todo", .column_name = "user_id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "todo", .column_name = "title", .pg_type = "text", .nullable = false },
        .{ .table_name = "todo", .column_name = "done", .pg_type = "boolean", .nullable = false, .has_default = true },
        .{ .table_name = "todo", .column_name = "score", .pg_type = "numeric", .nullable = true },
        .{ .table_name = "todo", .column_name = "best", .pg_type = "numeric", .nullable = false, .has_default = true },
    },
    .primary_keys = &.{ .{ .table_name = "account", .column_name = "id" }, .{ .table_name = "todo", .column_name = "id" } },
    .foreign_keys = &.{.{ .constraint_name = "todo_user_fk", .table_name = "todo", .column_name = "user_id", .foreign_table_name = "account", .foreign_column_name = "id" }},
};

const todo_template =
    \\{"version":3,"sources":[{"name":"default","kind":"postgres",
    \\ "configuration":{"connection_info":{"database_url":{"from_env":"TODO_DATABASE_URL"},"pool_settings":{"max_connections":5}}},
    \\ "tables":[
    \\  {"table":{"schema":"public","name":"account"},
    \\   "array_relationships":[{"name":"todos","using":{"foreign_key_constraint_on":{"table":{"schema":"public","name":"todo"},"column":"user_id"}}}],
    \\   "select_permissions":[{"role":"user","permission":{"columns":["id","name"],"filter":{"id":{"_eq":"X-Hasura-User-Id"}},"limit":50}}]},
    \\  {"table":{"schema":"public","name":"todo"},
    \\   "object_relationships":[{"name":"user","using":{"foreign_key_constraint_on":"user_id"}}],
    \\   "select_permissions":[{"role":"user","permission":{"columns":["id","user_id","title","done"],"filter":SELECT,"allow_aggregations":true}}],
    \\   "insert_permissions":[{"role":"user","permission":INSERT}],
    \\   "update_permissions":[{"role":"user","permission":UPDATE}],
    \\   "delete_permissions":[{"role":"user","permission":DELETE}]}]}],
    \\ "cron_triggers":[]}
;

const Parts = struct {
    select: []const u8 = "{\"user_id\":{\"_eq\":\"X-Hasura-User-Id\"}}",
    insert: []const u8 = "{\"columns\":[\"title\"],\"check\":{},\"set\":{\"user_id\":\"x-hasura-user-id\"}}",
    update: []const u8 = "{\"columns\":[\"title\",\"done\"],\"filter\":{\"user_id\":{\"_eq\":\"X-Hasura-User-Id\"}},\"check\":null}",
    delete: []const u8 = "{\"filter\":{\"user_id\":{\"_eq\":\"X-Hasura-User-Id\"}}}",

    fn text(self: Parts, arena: std.mem.Allocator) ![]const u8 {
        var out: []const u8 = todo_template;
        for ([_][2][]const u8{ .{ "SELECT", self.select }, .{ "INSERT", self.insert }, .{ "UPDATE", self.update }, .{ "DELETE", self.delete } }) |part|
            out = try std.mem.replaceOwned(u8, arena, out, part[0], part[1]);
        return out;
    }
};

fn convertText(arena: std.mem.Allocator, text: []const u8) !conversion.Report {
    var failure: load.Failure = .{};
    return conversion.convert(arena, try load.parseJson(arena, text, &failure), catalog);
}

/// Every leaf of the input must lie at or beneath a classified path.
fn expectAllClassified(arena: std.mem.Allocator, value: Value, path: []const u8, entries: []const conversion.Entry) !void {
    for (entries) |entry| if (std.mem.eql(u8, entry.path, path)) return;
    switch (value) {
        .object => |object| if (object.count() != 0) {
            for (object.keys(), object.values()) |key, item| {
                const child = if (path.len == 0) key else try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, key });
                try expectAllClassified(arena, item, child, entries);
            }
            return;
        },
        .array => |list| if (list.items.len != 0) {
            for (list.items, 0..) |item, index|
                try expectAllClassified(arena, item, try std.fmt.allocPrint(arena, "{s}[{d}]", .{ path, index }), entries);
            return;
        },
        else => {},
    }
    std.debug.print("unclassified path: {s}\n", .{path});
    return error.Unclassified;
}

fn expectNoted(report: conversion.Report, note: []const u8) !void {
    for (report.entries) |entry| if (entry.class == .blocked and std.mem.indexOf(u8, entry.note, note) != null) return;
    for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    return error.NotBlocked;
}

fn expectReason(report: conversion.Report, path: []const u8, reason: []const u8) !void {
    for (report.entries) |entry| if (entry.class == .blocked and std.mem.eql(u8, entry.path, path))
        return std.testing.expectEqualStrings(reason, entry.note);
    for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    std.debug.print("not blocked: {s}\n", .{path});
    return error.NotBlocked;
}

fn expectBlocked(report: conversion.Report, path_end: []const u8) !void {
    try std.testing.expect(report.metadata == null);
    for (report.entries) |entry| if (entry.class == .blocked and std.mem.endsWith(u8, entry.path, path_end)) return;
    for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    return error.NotBlocked;
}

test "an owner-scoped project converts, with every path accounted for" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try (Parts{}).text(arena);
    const report = try convertText(arena, text);
    for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    try std.testing.expectEqual(@as(usize, 0), report.blocked());
    try expectAllClassified(arena, try std.json.parseFromSliceLeaky(Value, arena, text, .{}), "", report.entries);
    try std.testing.expectEqualStrings("TODO_DATABASE_URL", report.environment[0]);

    const metadata = try schema.metadata.parse(arena, report.metadata.?);
    try std.testing.expectEqual(@as(usize, 2), metadata.tables.len);
    // The engine derives `todo.user` and `account.todo_by_user_id`; only the other name is declared.
    try std.testing.expectEqual(@as(usize, 1), metadata.relationships.len);
    try std.testing.expectEqualStrings("todos", metadata.relationships[0].name);
    const todo = metadata.roles[0].select[1];
    try std.testing.expectEqualStrings("todo", todo.collection);
    try std.testing.expectEqual(@as(usize, 1), todo.insert_columns.?.len);
    try std.testing.expectEqualStrings("x-hasura-user-id", todo.insert_session_presets.map.get("user_id").?);
    try std.testing.expect(todo.allow_delete and todo.allow_aggregates);
    try std.testing.expectEqual(@as(u32, 50), metadata.roles[0].select[0].limit.?);
    try std.testing.expectEqualStrings("x-hasura-user-id", todo.predicate.?.object.get("user_id").?.object.get("_eq").?.object.get("session").?.string);
}

test "every way v2 writes a rule converts to the one here" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        // An operator's other names, and none.
        .{ "{\"title\":{\"$like\":\"a%\",\"_ne\":\"b\"}}", "{\"title\":{\"_like\":\"a%\",\"_neq\":\"b\"}}" },
        .{ "{\"$or\":[{\"title\":\"a\"},{\"$not\":{\"user_id\":\"REQ_USER_ID\"}}]}", "{\"_or\":[{\"title\":{\"_eq\":\"a\"}},{\"_not\":{\"user_id\":{\"_eq\":{\"session\":\"x-hasura-user-id\"}}}}]}" },
        // Text is any type's, and PostgreSQL's to read.
        .{ "{\"done\":{\"_eq\":\"t\"},\"user_id\":{\"_in\":[\"7\",8]}}", "{\"done\":{\"_eq\":\"t\"},\"user_id\":{\"_in\":[\"7\",8]}}" },
        // A session variable is a whole operand, also a list, and not a part of one.
        .{ "{\"user_id\":{\"_nin\":\"X-Hasura-Blocked\"}}", "{\"user_id\":{\"_nin\":{\"session\":\"x-hasura-blocked\"}}}" },
        .{ "{\"title\":{\"_in\":[\"X-Hasura-Name\"]}}", "{\"title\":{\"_in\":[\"X-Hasura-Name\"]}}" },
        // Another column, of the same table or of the filter's own.
        .{ "{\"id\":{\"$ceq\":\"user_id\",\"_cne\":[\"id\"]}}", "{\"id\":{\"_ceq\":\"user_id\",\"_cneq\":[\"id\"]}}" },
        .{ "{\"user\":{\"name\":{\"_clt\":[\"$\",\"title\"]}}}", "{\"user\":{\"name\":{\"_clt\":[\"$\",\"title\"]}}}" },
        // Null is compared with as v2 compares, and nothing asked is no condition.
        .{ "{\"score\":null}", "{\"score\":{\"_is_null\":true}}" },
        .{ "{\"score\":{\"_neq\":null}}", "{\"score\":{\"_is_null\":false}}" },
        .{ "{\"user\":{\"name\":{\"_eq\":\"\"}},\"score\":{}}", "{\"user\":{\"name\":{\"_eq\":\"\"}}}" },
        .{ "{\"_or\":[]}", "{\"_or\":[]}" },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case[0]});
        const report = try convertText(arena, try (Parts{ .select = case[0] }).text(arena));
        for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
        const metadata = try schema.metadata.parse(arena, report.metadata orelse return error.Blocked);
        try std.testing.expectEqualStrings(case[1], try std.json.Stringify.valueAlloc(arena, metadata.roles[0].select[1].predicate.?, .{}));
    }
}

test "each rule that cannot be kept is named where it stands, with the reason, all at once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const report = try convertText(arena, try (Parts{
        .select = "{\"_or\":[{},{\"done\":{\"_like\":\"a%\"}}]}",
        .delete = "{\"filter\":{\"_exists\":{\"_table\":{\"schema\":\"public\",\"name\":\"account\"},\"_where\":{\"todos\":{\"user_id\":\"seven\"}}}}}",
        .insert = "{\"columns\":[\"title\"],\"check\":{\"score\":{\"_gt\":null}},\"set\":{\"user_id\":true}}",
        // Beneath a `_not`, and for a column that is never null, v2 finds nothing by comparing with
        // null. In a check it refuses nothing.
        .update =
        \\{"columns":["title"],"check":{"score":null,"title":{"_regex":[]}},"set":{"done":"maybe"},
        \\ "filter":{"title":{"_ceq":"gone","_neq":null},"_not":{"score":{"_eq":null}},"user_id":"X-Hasura-Role"}}
        ,
    }).text(arena));
    try std.testing.expect(report.metadata == null);
    const nothing = "in v2, comparing with null decides nothing here; use _is_null";
    for ([_][2][]const u8{
        .{ "select_permissions[0].permission.filter._or[1].done._like", "'_like' does not compare Boolean" },
        .{ "delete_permissions[0].permission.filter._exists._where.todos.user_id._eq", "this text is no Int" },
        .{ "insert_permissions[0].permission.check.score._gt", "nothing compares with null, use '_is_null'" },
        .{ "insert_permissions[0].permission.set.user_id", "expected Int, but found a boolean" },
        .{ "update_permissions[0].permission.filter.title._ceq", "it compares with a column that is not in the catalog" },
        .{ "update_permissions[0].permission.filter.title._neq", nothing },
        .{ "update_permissions[0].permission.filter._not.score._eq", nothing },
        .{ "update_permissions[0].permission.filter.user_id", "a rule cannot read this session variable" },
        .{ "update_permissions[0].permission.check.score", nothing },
        .{ "update_permissions[0].permission.set.done", "this text is no Boolean" },
    }) |case| try expectReason(report, try std.mem.concat(arena, u8, &.{ "sources[0].tables[1].", case[0] }), case[1]);

    const judged = try convertText(arena, try (Parts{
        .delete = "{\"filter\":{\"id\":{\"_cgt\":[]}}}",
        .update = "{\"columns\":[\"title\"],\"filter\":{\"title\":{\"_ceq\":\"done\"}},\"check\":{\"title\":{\"_regex\":[]}}}",
    }).text(arena));
    for ([_][2][]const u8{
        .{ "update_permissions[0].permission.filter.title._ceq", "'done' is Boolean, and only String is compared with String" },
        .{ "update_permissions[0].permission.check.title._regex", "expected String, but found a list" },
        .{ "delete_permissions[0].permission.filter.id._cgt", "expected the name of a column, or [\"$\", name] for one of the rule's own table" },
    }) |case| try expectReason(judged, try std.mem.concat(arena, u8, &.{ "sources[0].tables[1].", case[0] }), case[1]);
}

test "a numeric column a role can read is named in the report: clients get strings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const warned = struct {
        fn count(report: conversion.Report) usize {
            var found: usize = 0;
            for (report.entries) |entry| {
                if (std.mem.indexOf(u8, entry.note, "answer as strings") == null) continue;
                std.testing.expect(entry.class == .converted and std.mem.indexOf(u8, entry.note, "score") != null) catch return 100;
                found += 1;
            }
            return found;
        }
    };
    const plain = try (Parts{}).text(arena);
    try std.testing.expectEqual(@as(usize, 0), warned.count(try convertText(arena, plain)));
    const granted = try std.mem.replaceOwned(u8, arena, plain, "\"title\",\"done\"],\"filter\"", "\"title\",\"done\",\"score\"],\"filter\"");
    const report = try convertText(arena, granted);
    try std.testing.expectEqual(@as(usize, 0), report.blocked());
    try std.testing.expectEqual(@as(usize, 1), warned.count(report));
}

test "a relationship that differs from the foreign key's of the same name is the API's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const own = "\"object_relationships\":[{\"name\":\"user\",\"using\":{\"foreign_key_constraint_on\":\"user_id\"}}]";
    const other = "\"object_relationships\":[{\"name\":\"user\",\"using\":{\"manual_configuration\":{\"remote_table\":{\"schema\":\"public\",\"name\":\"account\"},\"column_mapping\":{\"title\":\"name\"}}}}]";
    const text = try (Parts{}).text(arena);
    try std.testing.expect(std.mem.indexOf(u8, text, own) != null);

    // The same relationship is the foreign key's, and is not declared again.
    const same = try convertText(arena, text);
    try std.testing.expectEqual(@as(usize, 0), same.blocked());
    try std.testing.expectEqual(@as(usize, 1), (try schema.metadata.parse(arena, same.metadata.?)).relationships.len);

    const changed = try convertText(arena, try std.mem.replaceOwned(u8, arena, text, own, other));
    for (changed.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    try std.testing.expectEqual(@as(usize, 0), changed.blocked());
    const metadata = try schema.metadata.parse(arena, changed.metadata.?);
    try std.testing.expectEqual(@as(usize, 2), metadata.relationships.len);
    var declared_user = false;
    for (metadata.relationships) |item| declared_user = declared_user or (std.mem.eql(u8, item.source, "todo") and std.mem.eql(u8, item.name, "user"));
    try std.testing.expect(declared_user);
}

test "anything the native grant cannot express exactly blocks the whole import" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { Parts, []const u8 }{
        .{ .{ .insert = "{\"columns\":\"*\",\"check\":{}}" }, "insert_permissions[0].permission.columns" },
        .{ .{ .update = "{\"columns\":[\"title\"],\"check\":null}" }, "update_permissions[0].permission.filter" },
        .{ .{ .delete = "{}" }, "delete_permissions[0].permission.filter" },
        .{ .{ .select = "{\"title\":{\"_and\":[]}}" }, "filter.title._and" },
        .{ .{ .select = "{\"_exists\":{\"_table\":\"untracked\",\"_where\":{}}}" }, "filter._exists" },
        .{ .{ .select = "{\"_or\":{}}" }, "filter._or" },
        .{ .{ .select = "{\"user_id\":{\"_eq\":1,\"$eq\":2}}" }, "filter.user_id.$eq" },
        .{ .{ .select = "{\"user_id\":{\"_eq\":\"X-Hasura-Role\"}}" }, "filter.user_id._eq" },
        .{ .{ .select = "{\"missing\":{\"_eq\":1}}" }, "filter.missing" },
    };
    for (cases) |case| {
        const report = try convertText(arena, try case[0].text(arena));
        expectBlocked(report, case[1]) catch |err| {
            std.debug.print("case {s}\n", .{case[1]});
            return err;
        };
    }
}

test "each write states its own rows, unless they are those that the role reads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const own = "{\"user_id\":{\"_eq\":\"X-Hasura-User-Id\"}}";
    const done = "{\"done\":{\"_eq\":true}}";
    const Stated = struct { insert_scope: bool = false, update_filter: bool = false, update_predicate: bool = false, delete_filter: bool = false };
    const cases = [_]struct { select: []const u8 = own, insert: []const u8 = own, filter: []const u8 = own, check: []const u8 = own, delete: []const u8 = own, stated: Stated }{
        .{ .stated = .{} },
        .{ .select = "{}", .insert = "{}", .filter = "{}", .check = "null", .delete = "{}", .stated = .{} },
        .{ .insert = "{}", .delete = "{}", .stated = .{ .insert_scope = true, .update_predicate = true, .delete_filter = true } },
        // v2 lets this update give a row away, which one that shares the read filter may not.
        .{ .check = "null", .stated = .{ .update_filter = true } },
        .{ .filter = "{}", .stated = .{ .update_filter = true, .update_predicate = true } },
        // An upsert would hold a row it updates to the insert's check.
        .{ .select = "{}", .insert = done, .filter = "{}", .check = "{}", .delete = "{}", .stated = .{ .insert_scope = true, .update_predicate = true } },
        .{ .select = "{}", .insert = done, .filter = "{}", .check = done, .delete = "{}", .stated = .{ .insert_scope = true, .update_predicate = true } },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        const columns = "{\"columns\":[\"title\",\"user_id\"],";
        const report = try convertText(arena, try (Parts{
            .select = case.select,
            .insert = try std.mem.concat(arena, u8, &.{ columns, "\"check\":", case.insert, "}" }),
            .update = try std.mem.concat(arena, u8, &.{ columns, "\"filter\":", case.filter, ",\"check\":", case.check, "}" }),
            .delete = try std.mem.concat(arena, u8, &.{ "{\"filter\":", case.delete, "}" }),
        }).text(arena));
        const metadata = try schema.metadata.parse(arena, report.metadata.?);
        const todo = metadata.roles[0].select[1];
        try std.testing.expect(todo.predicate != null);
        try std.testing.expectEqualDeep(case.stated, Stated{
            .insert_scope = todo.insert_scope != null,
            .update_filter = todo.update_filter != null,
            .update_predicate = todo.update_predicate != null,
            .delete_filter = todo.delete_filter != null,
        });
    }

    // One that only writes has nothing to share, and one that others are composed of
    // says it all, since theirs are compared.
    const text = try (Parts{}).text(arena);
    const reads = try std.mem.replaceOwned(u8, arena, text, "\"select_permissions\":[{\"role\":\"user\",\"permission\":{\"columns\":[\"id\",\"user_id\"", "\"select_permissions\":[{\"role\":\"other\",\"permission\":{\"columns\":[\"id\",\"user_id\"");
    const composed = try std.mem.replaceOwned(u8, arena, text, "\"cron_triggers\":[]", "\"inherited_roles\":[{\"role_name\":\"both\",\"role_set\":[\"user\"]}]");
    for ([_][]const u8{ reads, composed }, [_]bool{ false, true }) |given, predicate| {
        const metadata = try schema.metadata.parse(arena, (try convertText(arena, given)).metadata.?);
        for (metadata.roles[0].select) |todo| if (std.mem.eql(u8, todo.collection, "todo")) {
            try std.testing.expectEqual(predicate, todo.predicate != null);
            try std.testing.expect(todo.insert_scope != null and todo.update_filter != null and todo.delete_filter != null);
        };
    }
}

test "a check that a null column leaves undecided is noted: v2 writes such a row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, bool }{
        .{ "{\"score\":{\"_gt\":0}}", true },
        .{ "{\"_not\":{\"score\":{\"_gt\":0}}}", true },
        .{ "{\"_or\":[{\"score\":{\"_gt\":0}},{\"done\":true}]}", true },
        .{ "{\"_not\":{\"_and\":[{\"score\":{\"_is_null\":false}},{\"title\":\"a\"},{\"score\":1}]}}", false },
        // On either side of a comparison.
        .{ "{\"score\":{\"_cgt\":\"best\"}}", true },
        .{ "{\"_not\":{\"best\":{\"_clte\":[\"$\",\"score\"]}}}", true },
        .{ "{\"best\":{\"_gt\":0,\"_cgte\":[\"score\"]}}", true },
        .{ "{\"_or\":[{\"score\":{\"_is_null\":true}},{\"best\":{\"_cgte\":\"score\"}}]}", false },
        .{ "{\"best\":{\"_ceq\":\"best\"}}", false },
        .{ "{\"user\":{\"todos\":{\"best\":{\"_ceq\":[\"$\",\"score\"]}}}}", false },
        // Whether it is null has an answer, and so has whether a row is there.
        .{ "{\"_or\":[{\"score\":{\"_is_null\":true}},{\"score\":{\"_gt\":0}}]}", false },
        .{ "{\"score\":{\"_is_null\":false,\"_gt\":0}}", false },
        .{ "{\"user\":{\"todos\":{\"score\":1}},\"title\":\"a\"}", false },
        .{ "{}", false },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case[0]});
        const report = try convertText(arena, try (Parts{
            .insert = try std.mem.concat(arena, u8, &.{ "{\"columns\":[\"title\"],\"set\":{\"user_id\":1},\"check\":", case[0], "}" }),
            .update = try std.mem.concat(arena, u8, &.{ "{\"columns\":[\"title\"],\"filter\":{},\"check\":", case[0], "}" }),
        }).text(arena));
        try std.testing.expect(report.metadata != null);
        var noted: usize = 0;
        for (report.entries) |entry| if (std.mem.endsWith(u8, entry.path, "permission.check") and entry.note.len != 0) {
            try std.testing.expectEqualStrings("v2 also writes a row where one of these is null, and here the check refuses it: score", entry.note);
            noted += 1;
        };
        try std.testing.expectEqual(@as(usize, if (case[1]) 2 else 0), noted);
    }
}

test "backend-only writes and query root fields convert" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text = try (Parts{ .delete = "{\"filter\":{\"user_id\":{\"_eq\":\"X-Hasura-User-Id\"}},\"backend_only\":true}" }).text(arena);
    text = try std.mem.replaceOwned(u8, arena, text, "\"allow_aggregations\":true", "\"allow_aggregations\":true,\"query_root_fields\":[\"select_by_pk\"],\"subscription_root_fields\":[\"select\",\"select_stream\"]");
    const report = try convertText(arena, text);
    const metadata = try schema.metadata.parse(arena, report.metadata.?);
    const todo = metadata.roles[0].select[1];
    try std.testing.expect(todo.delete_backend_only and !todo.insert_backend_only);
    try std.testing.expectEqualSlices(schema.metadata.QueryRoot, &.{.select_by_pk}, todo.query_root_fields.?);
    try std.testing.expectEqualSlices(schema.metadata.QueryRoot, &.{ .select, .select_stream }, todo.subscription_root_fields.?);
}

test "v2's api limits are restated in this build's measures, or block" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try (Parts{}).text(arena);
    const limited = struct {
        fn with(a: std.mem.Allocator, text: []const u8, limits: []const u8) !conversion.Report {
            const replacement = try std.fmt.allocPrint(a, "{{\"version\":3,\"api_limits\":{s},", .{limits});
            return convertText(a, try std.mem.replaceOwned(u8, a, text, "{\"version\":3,", replacement));
        }
    };

    const report = try limited.with(arena, plain,
        \\{"disabled":false,
        \\ "depth_limit":{"global":3,"per_role":{"user":2,"ghost":9}},
        \\ "time_limit":{"global":10,"per_role":{}},
        \\ "batch_limit":{"global":4},
        \\ "rate_limit":{"global":{"unique_params":null,"max_reqs_per_min":100},"per_role":{"user":{"max_reqs_per_min":10}}},
        \\ "node_limit":null}
    );
    const json = report.metadata orelse return error.Blocked;
    const metadata = try schema.metadata.parse(arena, json);
    // v2 counts object levels; `depth` counts the fields under them too.
    try std.testing.expectEqual(@as(?u32, 4), metadata.limits.global.depth);
    try std.testing.expectEqual(@as(?u32, 10), metadata.limits.global.timeout_seconds);
    try std.testing.expectEqual(@as(?u32, 4), metadata.limits.global.batch);
    try std.testing.expectEqual(@as(?u32, 100), metadata.limits.global.requests_per_minute);
    const user = metadata.limits.roles.map.get("user").?;
    try std.testing.expectEqual(@as(?u32, 3), user.depth);
    try std.testing.expectEqual(@as(?u32, 10), user.requests_per_minute);
    // A role with no permission here can ask nothing, so its limit is dropped.
    try std.testing.expect(metadata.limits.roles.map.get("ghost") == null);

    const off = try limited.with(arena, plain, "{\"disabled\":true,\"node_limit\":{\"global\":1}}");
    try std.testing.expect((try schema.metadata.parse(arena, off.metadata.?)).limits.global.nodes == null);

    const keyed = try limited.with(arena, plain,
        \\{"node_limit":{"global":50,"per_role":{"user":5}},
        \\ "rate_limit":{"global":{"unique_params":"IP","max_reqs_per_min":100},
        \\   "per_role":{"user":{"unique_params":["X-Hasura-User-Id","x-hasura-org"],"max_reqs_per_min":10}}}}
    );
    const counted = try schema.metadata.parse(arena, keyed.metadata orelse return error.Blocked);
    try std.testing.expectEqual(@as(?u32, 50), counted.limits.global.objects);
    try std.testing.expectEqualStrings("ip", counted.limits.global.rate_key.?[0]);
    const own = counted.limits.roles.map.get("user").?;
    try std.testing.expectEqual(@as(?u32, 5), own.objects);
    try std.testing.expectEqualStrings("x-hasura-user-id", own.rate_key.?[0]);
    try std.testing.expectEqualStrings("x-hasura-org", own.rate_key.?[1]);
    for ([_][2][]const u8{
        .{ "{\"node_limit\":{\"global\":0}}", ".node_limit" },
        .{ "{\"depth_limit\":{\"global\":0}}", ".depth_limit" },
        .{ "{\"time_limit\":{\"per_role\":{\"user\":-1}}}", ".time_limit" },
        .{ "{\"rate_limit\":{\"global\":{\"unique_params\":\"user\",\"max_reqs_per_min\":5}}}", ".rate_limit" },
        .{ "{\"rate_limit\":{\"global\":{\"unique_params\":[\"authorization\"],\"max_reqs_per_min\":5}}}", ".rate_limit" },
        .{ "{\"cost_limit\":{\"global\":1}}", ".cost_limit" },
    }) |case| try expectBlocked(try limited.with(arena, plain, case[0]), case[1]);
}

test "unsupported features, unknown keys and partial projects are blocked by path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try (Parts{}).text(arena);
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "\"cron_triggers\":[]", "\"cron_triggers\":[{\"name\":\"nightly\"}]", "cron_triggers" },
        .{ "\"cron_triggers\":[]", "\"actions\":[{\"name\":\"pay\"}]", "actions[0].definition" },
        .{ "\"cron_triggers\":[]", "\"future_feature\":{\"on\":true}", "future_feature" },
        .{ "\"kind\":\"postgres\"", "\"kind\":\"mssql\"", "sources[0].kind" },
        .{ "{\"from_env\":\"TODO_DATABASE_URL\"}", "\"postgres://app:hunter2@db/app\"", "database_url" },
        .{ "\"kind\":\"postgres\"", "\"kind\":\"postgres\",\"customization\":{\"root_fields\":{\"namespace\":\"x\"}}", "customization" },
        .{ "\"version\":3", "\"version\":2", "version" },
        .{ "\"limit\":50", "\"limit\":50,\"allow_aggregations\":true", "permission.limit" },
        .{ "\"allow_aggregations\":true", "\"allow_aggregations\":true,\"query_root_fields\":[\"select_stream\"]", "query_root_fields" },
        .{ "\"object_relationships\"", "\"event_triggers\":[{\"name\":\"e\"}],\"object_relationships\"", "event_triggers[0].definition" },
        .{ "\"name\":\"account\"},", "\"name\":\"ghost\"},", "tables[0]" },
        .{ "\"foreign_key_constraint_on\":\"user_id\"", "\"foreign_key_constraint_on\":\"title\"", "object_relationships[0]" },
    };
    for (cases) |case| {
        const text = try std.mem.replaceOwned(u8, arena, base, case[0], case[1]);
        try std.testing.expect(!std.mem.eql(u8, text, base));
        const report = try convertText(arena, text);
        expectBlocked(report, case[2]) catch |err| {
            std.debug.print("case {s}\n", .{case[2]});
            return err;
        };
        try expectAllClassified(arena, try std.json.parseFromSliceLeaky(Value, arena, text, .{}), "", report.entries);
        // A secret in the source never reaches the report.
        for (report.entries) |entry| try std.testing.expect(std.mem.indexOf(u8, entry.note, "hunter2") == null);
    }
}

test "an enum table converts only when the catalog holds its values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"version":3,"sources":[{"name":"default","kind":"postgres",
        \\ "configuration":{"connection_info":{"database_url":{"from_env":"DATABASE_URL"}}},
        \\ "tables":[{"table":{"schema":"public","name":"colour"},"is_enum":true}]}]}
    ;
    var colours: schema.IntrospectionRows = .{
        .tables = &.{.{ .schema_name = "public", .table_name = "colour" }},
        .columns = &.{.{ .table_name = "colour", .column_name = "name", .pg_type = "text", .nullable = false }},
        .primary_keys = &.{.{ .table_name = "colour", .column_name = "name" }},
    };
    var failure: load.Failure = .{};
    const bundle = try load.parseJson(arena, text, &failure);
    try expectBlocked(try conversion.convert(arena, bundle, colours), "is_enum");

    colours.enum_values = &.{.{ .table_name = "colour", .value = "red" }};
    const report = try conversion.convert(arena, bundle, colours);
    const metadata = try schema.metadata.parse(arena, report.metadata.?);
    try std.testing.expectEqualStrings("colour", metadata.enum_tables[0]);
}

test "custom column and root field names convert, and grants follow the columns" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text = try (Parts{ .select =
        \\{"user_id":{"_eq":"X-Hasura-User-Id"},"_exists":{"_table":{"schema":"public","name":"todo"},"_where":{"user":{"todos":{"title":"a","user_id":{"_ceq":["$","user_id"]}}}}}}
    }).text(arena);
    text = try std.mem.replaceOwned(u8, arena, text,
        \\"name":"todo"},
        \\   "object_relationships"
    ,
        \\"name":"todo"},
        \\   "configuration":{"column_config":{"user_id":{"custom_name":"userId"},"title":{"custom_name":"text"}},
        \\     "custom_column_names":{"title":"text"},
        \\     "custom_root_fields":{"select":"todos","delete_by_pk":{"name":"removeTodo"},"select_stream":"s"}},
        \\   "object_relationships"
    );
    const report = try convertText(arena, text);
    for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    const metadata = try schema.metadata.parse(arena, report.metadata.?);
    try std.testing.expectEqualStrings("userId", metadata.column_names.map.get("todo").?.map.get("user_id").?);
    try std.testing.expectEqualStrings("s", metadata.root_fields.map.get("todo").?.map.get("select_stream").?);
    try std.testing.expectEqualStrings("removeTodo", metadata.root_fields.map.get("todo").?.map.get("delete_by_pk").?);
    const todo = metadata.roles[0].select[1];
    try std.testing.expectEqualStrings("userId", todo.columns[1]);
    try std.testing.expectEqualStrings("text", todo.insert_columns.?[0]);
    try std.testing.expectEqualStrings(
        \\{"userId":{"_eq":{"session":"x-hasura-user-id"}},"_exists":{"_table":"todo","_where":{"user":{"todos":{"text":{"_eq":"a"},"userId":{"_ceq":["$","userId"]}}}}}}
    , try std.json.Stringify.valueAlloc(arena, todo.predicate.?, .{}));
    try std.testing.expectEqualStrings("x-hasura-user-id", todo.insert_session_presets.map.get("userId").?);
}

test "a table that GraphQL cannot name needs a custom name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rows = catalog;
    rows.tables = &.{ .{ .schema_name = "public", .table_name = "account" }, .{ .schema_name = "public", .table_name = "to-do" } };
    rows.columns = &.{
        .{ .table_name = "account", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "to-do", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "to-do", .column_name = "due-on", .pg_type = "date", .nullable = true },
    };
    rows.primary_keys = &.{};
    rows.foreign_keys = &.{};
    const template =
        \\{"version":3,"sources":[{"name":"default","kind":"postgres","configuration":{"connection_info":{"database_url":{"from_env":"URL"}}},"tables":[
        \\ {"table":{"schema":"public","name":"account"}},
        \\ {"table":{"schema":"public","name":"to-do"},CONFIGURATION
        \\  "select_permissions":[{"role":"user","permission":{"columns":["id","due-on"],"filter":{}}}]}]}]}
    ;
    for ([_][3][]const u8{
        .{ "", "sources[0].tables[1]", "'to-do' is no GraphQL name: give the table a custom_name, or untrack it" },
        .{ "\"configuration\":{\"custom_name\":\"todo\"},", "sources[0]", "the engine rejects the converted project: InvalidGrant: 'due-on' is no GraphQL name: give the column one in `column_names` at $.roles.user.todo.columns.due-on" },
        .{ "\"configuration\":{\"custom_name\":\"todo\",\"column_config\":{\"due-on\":{\"custom_name\":\"due\"}}},", "", "" },
    }) |case| {
        var failure: load.Failure = .{};
        const text = try std.mem.replaceOwned(u8, arena, template, "CONFIGURATION", case[0]);
        const report = try conversion.convert(arena, try load.parseJson(arena, text, &failure), rows);
        if (case[1].len != 0) {
            try std.testing.expect(report.metadata == null);
            try expectReason(report, case[1], case[2]);
            continue;
        }
        const metadata = try schema.metadata.parse(arena, report.metadata.?);
        try std.testing.expectEqualStrings("due", metadata.roles[0].select[0].columns[1]);
    }
}

test "a logical model permission converts, or blocks what a grant cannot say" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try (Parts{}).text(arena);
    const cases = [_]struct { permissions: []const u8, blocked: ?[]const u8 }{
        .{ .permissions =
        \\{"role":"user","permission":{"columns":["id"],"filter":{"_or":[{"owner":{"_eq":"X-Hasura-User-Id"}},{"_not":{"id":{"_gt":3}}}]}}}
        , .blocked = null },
        .{ .permissions = "{\"role\":\"user\",\"permission\":{\"columns\":[\"id\"],\"filter\":{\"_and\":[{\"id\":{\"_like\":\"a\"}}]}}}", .blocked = "filter._and[0].id._like" },
        .{ .permissions = "{\"role\":\"user\",\"permission\":{\"columns\":\"*\",\"filter\":{}}}", .blocked = "permission.columns" },
        .{ .permissions = "{\"role\":\"user\",\"permission\":{\"columns\":[\"nope\"],\"filter\":{}}}", .blocked = "permission.columns" },
        .{ .permissions = "{\"role\":\"user\",\"permission\":{\"columns\":[\"id\"]}}", .blocked = "permission.filter" },
        .{ .permissions = "{\"role\":\"user\",\"permission\":{\"columns\":[\"id\"],\"filter\":{\"_exists\":{}}}}", .blocked = "filter._exists" },
        .{ .permissions = "{\"role\":\"user\",\"permission\":{\"columns\":[\"id\"],\"filter\":{},\"limit\":1}}", .blocked = "permission.limit" },
        .{ .permissions = "{\"role\":\"admin\",\"permission\":{\"columns\":[\"id\"],\"filter\":{}}}", .blocked = "select_permissions[0]" },
        .{ .permissions = "{\"role\":\"user\",\"permission\":{\"columns\":[\"id\"],\"filter\":{}}},{\"role\":\"user\",\"permission\":{\"columns\":[\"id\"],\"filter\":{}}}", .blocked = "select_permissions[1]" },
    };
    for (cases) |case| {
        const model = try std.fmt.allocPrint(arena,
            \\"logical_models":[{{"name":"hit","fields":[{{"name":"id","type":{{"scalar":"integer","nullable":false}}}},{{"name":"owner","type":{{"scalar":"text","nullable":true}}}}],"select_permissions":[{s}]}}],"tables":[
        , .{case.permissions});
        const text = try std.mem.replaceOwned(u8, arena, base, "\"tables\":[", model);
        const report = try convertText(arena, text);
        if (case.blocked) |path| {
            expectBlocked(report, path) catch |err| {
                std.debug.print("case {s}\n", .{case.permissions});
                return err;
            };
            continue;
        }
        for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
        try std.testing.expectEqual(@as(usize, 0), report.blocked());
        try expectAllClassified(arena, try std.json.parseFromSliceLeaky(Value, arena, text, .{}), "", report.entries);
        const metadata = try schema.metadata.parse(arena, report.metadata.?);
        var found = false;
        for (metadata.roles[0].select) |grant| if (std.mem.eql(u8, grant.collection, "hit")) {
            found = true;
            try std.testing.expect(grant.predicate.?.object.get("_or") != null);
        };
        try std.testing.expect(found);
    }
}

test "an input validation webhook converts whole, or stops the import" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good = "{\"type\":\"http\",\"definition\":{\"url\":\"https://check.example/v\",\"timeout\":3,\"forward_client_headers\":true," ++
        "\"headers\":[{\"name\":\"x-key\",\"value_from_env\":\"CHECK_KEY\"}]}}";
    const delete = "{{\"filter\":{{\"user_id\":{{\"_eq\":\"X-Hasura-User-Id\"}}}},\"validate_input\":{s}}}";

    const report = try convertText(arena, try (Parts{ .delete = try std.fmt.allocPrint(arena, delete, .{good}) }).text(arena));
    for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    try std.testing.expectEqual(@as(usize, 0), report.blocked());
    const metadata = try schema.metadata.parse(arena, report.metadata.?);
    const hook = metadata.roles[0].select[1].delete_validation.?;
    try std.testing.expectEqual(@as(u32, 3), hook.timeout_seconds);
    try std.testing.expect(hook.forward_client_headers);
    try std.testing.expectEqualStrings("CHECK_KEY", hook.headers[0].value_from_env.?);
    var listed = false;
    for (report.environment) |name| listed = listed or std.mem.eql(u8, name, "CHECK_KEY");
    try std.testing.expect(listed);

    for ([_][]const u8{
        "{\"type\":\"http\",\"definition\":{\"url\":\"http://check.internal/v\"}}",
        "{\"type\":\"http\",\"definition\":{\"url\":\"{{CHECK_URL}}/v\"}}",
        "{\"type\":\"http\",\"definition\":{\"url\":\"https://a\",\"timeout\":0}}",
        "{\"type\":\"http\",\"definition\":{\"url\":\"https://a\",\"retries\":1}}",
        "{\"type\":\"sql\",\"definition\":{\"url\":\"https://a\"}}",
        "{\"type\":\"http\",\"definition\":{\"url\":\"https://a\",\"headers\":[{\"name\":\"k\",\"value_from_env\":\"PG_GQL_ADMIN_SECRET\"}]}}",
    }) |bad| {
        const refused = try convertText(arena, try (Parts{ .delete = try std.fmt.allocPrint(arena, delete, .{bad}) }).text(arena));
        expectBlocked(refused, "validate_input") catch |err| {
            std.debug.print("case {s}\n", .{bad});
            return err;
        };
    }
}

test "an action converts whole, or stops the import" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try (Parts{}).text(arena);
    const good =
        \\"actions":[{"name":"sign_in","comment":"c","permissions":[{"role":"guest"}],"definition":{
        \\ "kind":"synchronous","handler":"https://auth.example/in","output_type":"Session!",
        \\ "arguments":[{"name":"user","type":"String!"}],"headers":[{"name":"x-key","value_from_env":"AUTH_KEY"}]}}],
        \\"custom_types":{"objects":[{"name":"Session","description":"d","fields":[{"name":"token","type":"String!"}]}],
        \\ "enums":[{"name":"Way","values":[{"value":"sso","is_deprecated":true}]}]},
    ;
    const with = struct {
        fn source(a: std.mem.Allocator, text: []const u8, added: []const u8) ![]const u8 {
            return std.fmt.allocPrint(a, "{{{s}{s}", .{ added, text[1..] });
        }
    };
    const source = try with.source(arena, base, good);
    const report = try convertText(arena, source);
    for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    try std.testing.expectEqual(@as(usize, 0), report.blocked());
    try expectAllClassified(arena, try std.json.parseFromSliceLeaky(Value, arena, source, .{}), "", report.entries);
    const metadata = try schema.metadata.parse(arena, report.metadata.?);
    const action = metadata.actions[0];
    try std.testing.expectEqual(.mutation, action.operation);
    try std.testing.expectEqual(@as(u32, 30), action.timeout_seconds);
    try std.testing.expectEqualStrings("AUTH_KEY", action.headers[0].value_from_env.?);
    // The role that only calls the action comes with it.
    const guest = for (metadata.roles) |role| {
        if (std.mem.eql(u8, role.name, "guest")) break role;
    } else return error.NoGuest;
    try std.testing.expectEqual(@as(usize, 0), guest.select.len);

    const related = try std.mem.replaceOwned(u8, arena, source, "\"description\":\"d\",",
        \\"relationships":[{"name":"mine","type":"array","source":"default","remote_table":{"schema":"public","name":"todo"},"field_mapping":{"token":"title"}}],
    );
    const joined = try convertText(arena, related);
    for (joined.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    const relationship = (try schema.metadata.parse(arena, joined.metadata.?)).action_types[0].relationships[0];
    try std.testing.expectEqualStrings("todo", relationship.target);
    try std.testing.expectEqualStrings("title", relationship.columns[0].target);

    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "\"synchronous\"", "\"later\"", "definition.kind" },
        .{ "https://auth.example/in", "{{AUTH_URL}}/in", "definition.handler" },
        .{ "https://auth.example/in", "http://auth.internal/in", "definition.handler" },
        .{ "\"output_type\":\"Session!\",", "\"output_type\":\"Session!\",\"request_transform\":{\"version\":2,\"body\":{\"action\":\"transform\",\"template\":\"{{if true}} 1 {{end}}\"}},", "request_transform" },
        .{ "\"output_type\":\"Session!\",", "\"output_type\":\"Session!\",\"request_transform\":{\"version\":2,\"method\":\"GET\"},", "request_transform" },
        .{ "\"output_type\":\"Session!\",", "\"output_type\":\"Session!\",\"response_transform\":{\"version\":1,\"body\":{\"action\":\"transform\",\"template\":\"{}\"}},", "response_transform" },
        .{ "\"output_type\":\"Session!\",", "\"output_type\":\"Session!\",\"timeout\":9000,", "definition.timeout" },
        .{ "AUTH_KEY", "PGPASSWORD", "definition.headers" },
        .{ "\"description\":\"d\",", "\"relationships\":[{\"name\":\"r\"}],", "relationships[0]" },
        .{ "\"description\":\"d\",", "\"relationships\":[{\"name\":\"r\",\"type\":\"object\",\"remote_table\":\"ghost\",\"field_mapping\":{\"token\":\"id\"}}],", "relationships[0]" },
        .{ "\"description\":\"d\",", "\"relationships\":[{\"name\":\"r\",\"type\":\"object\",\"remote_table\":\"todo\",\"field_mapping\":{\"token\":\"ghost\"}}],", "relationships[0]" },
        .{ "\"output_type\":\"Session!\"", "\"output_type\":\"Missing!\"", "sources[0]" },
    }) |case| {
        const text = try std.mem.replaceOwned(u8, arena, source, case[0], case[1]);
        try std.testing.expect(!std.mem.eql(u8, text, source));
        expectBlocked(try convertText(arena, text), case[2]) catch |err| {
            std.debug.print("case {s}\n", .{case[1]});
            return err;
        };
    }
}

test "saved REST calls move to /api/v1, or stop the import" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Saved = struct { name: []const u8, url: []const u8, method: []const u8, query: []const u8 };
    const convertRest = struct {
        fn run(a: std.mem.Allocator, saved: []const Saved) !conversion.Report {
            var queries: std.ArrayListUnmanaged(u8) = .empty;
            var endpoints: std.ArrayListUnmanaged(u8) = .empty;
            for (saved, 0..) |entry, index| {
                const comma = if (index == 0) "" else ",";
                try queries.print(a, "{s}{{\"name\":\"{s}\",\"query\":\"{s}\"}}", .{ comma, entry.name, entry.query });
                try endpoints.print(a, "{s}{{\"name\":\"{s}\",\"url\":\"{s}\",\"methods\":[\"{s}\"],\"definition\":{{\"query\":{{\"collection_name\":\"c\",\"query_name\":\"{s}\"}}}}}}", .{ comma, entry.name, entry.url, entry.method, entry.name });
            }
            const text = try (Parts{}).text(a);
            return convertText(a, try std.fmt.allocPrint(a, "{{\"query_collections\":[{{\"name\":\"c\",\"definition\":{{\"queries\":[{s}]}}}}],\"rest_endpoints\":[{s}],{s}", .{ queries.items, endpoints.items, text[1..] }));
        }
    }.run;

    const moved = try convertRest(arena, &.{.{ .name = "drop", .url = "todo/:id", .method = "DELETE", .query = "mutation($id: Int!) { delete_todo_by_pk(id: $id) { id } }" }});
    try std.testing.expect(moved.metadata != null);
    try std.testing.expectEqualStrings("DELETE /api/rest/todo/:id", moved.routes[0].from);
    try std.testing.expectEqualStrings("DELETE /api/v1/todo/{id}", moved.routes[0].to);
    try std.testing.expectEqualStrings("delete_todo_by_pk", moved.routes[0].unwrap);

    for ([_][]const Saved{
        // Two answers cannot be one resource.
        &.{.{ .name = "both", .url = "both", .method = "GET", .query = "{ todo { id } account { id } }" }},
        // A list cannot travel in a URL.
        &.{.{ .name = "some", .url = "some", .method = "POST", .query = "query($ids: [Int!]) { todo(where: {id: {_in: $ids}}) { id } }" }},
        // Two reads by different methods become one GET.
        &.{
            .{ .name = "a", .url = "same", .method = "GET", .query = "{ todo { id } }" },
            .{ .name = "b", .url = "same", .method = "POST", .query = "{ account { id } }" },
        },
        &.{.{ .name = "page", .url = "pages/todo", .method = "GET", .query = "{ todo { id } }" }},
    }) |saved| {
        const report = try convertRest(arena, saved);
        try std.testing.expect(report.metadata == null);
        try std.testing.expectEqual(@as(usize, 0), report.routes.len);
    }
}

test "every excluded dependency is named by path and blocks the cutover" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try (Parts{}).text(arena);
    const Probe = struct {
        fn report(a: std.mem.Allocator, extra: []const u8, text: []const u8) !conversion.Report {
            return convertText(a, try std.fmt.allocPrint(a, "{{{s},{s}", .{ extra, text[1..] }));
        }
        fn class(found: conversion.Report, path: []const u8) !conversion.Class {
            for (found.entries) |entry| if (std.mem.eql(u8, entry.path, path)) return entry.class;
            std.debug.print("not reported: {s}\n", .{path});
            return error.NotReported;
        }
    };

    // One collection holding a saved call, a stream and a leftover.
    const collections =
        \\"query_collections":[{"name":"c","definition":{"queries":[
        \\ {"name":"open","query":"{ todo { id } }"},
        \\ {"name":"watch","query":"subscription { todo_stream(batch_size: 1, cursor: {initial_value: {id: 0}}) { id } }"},
        \\ {"name":"old","query":"{ account { id } }"}]}}],
        \\"rest_endpoints":[{"name":"open","url":"open","methods":["GET"],
        \\ "definition":{"query":{"collection_name":"c","query_name":"open"}}}]
    ;
    // Without an allow list, v2 serves neither of the other two.
    const open = try Probe.report(arena, collections, base);
    try std.testing.expectEqual(0, open.blocked());
    try std.testing.expectEqual(.converted, try Probe.class(open, "query_collections[0].definition.queries[0]"));
    try std.testing.expectEqual(.ignored, try Probe.class(open, "query_collections[0].definition.queries[1]"));
    try std.testing.expectEqual(.ignored, try Probe.class(open, "query_collections[0].definition.queries[2]"));
    // With one, both are served.
    const listed = try Probe.report(arena, collections ++ ",\"allowlist\":[{\"collection\":\"c\"}]", base);
    try std.testing.expectEqual(0, listed.blocked());
    try std.testing.expect(listed.has_allowlist and !open.has_allowlist);
    try std.testing.expect(std.mem.indexOf(u8, listed.metadata.?, "subscription { todo_stream(") != null);

    // A join between sources which stays in this one is a mapping of its own.
    const local = try std.mem.replaceOwned(u8, arena, base,
        \\"object_relationships":[{"name":"user",
    ,
        \\"remote_relationships":[{"name":"mine","definition":{"to_source":{"source":"default","table":{"schema":"public","name":"todo"},"relationship_type":"array","field_mapping":{"id":"id"}}}}],
        \\ "object_relationships":[{"name":"user",
    );
    const mapped = try convertText(arena, local);
    const relationships = (try schema.metadata.parse(arena, mapped.metadata orelse return error.Blocked)).relationships;
    for (relationships) |relationship| {
        if (std.mem.eql(u8, relationship.name, "mine")) break;
    } else return error.NotConverted;

    // Over a nullable column a list would answer [] where v2 answers null.
    const nullable = try std.mem.replaceOwned(u8, arena, local, "\"field_mapping\":{\"id\":\"id\"}", "\"field_mapping\":{\"score\":\"id\"}");
    try std.testing.expectEqual(.blocked, try Probe.class(try convertText(arena, nullable), "sources[0].tables[1].remote_relationships[0].definition.to_source"));

    // A join into a warehouse, and the warehouse itself.
    const joined = try std.mem.replaceOwned(u8, arena, base,
        \\"object_relationships":[{"name":"user",
    ,
        \\"remote_relationships":[{"name":"sales","definition":{"to_source":{"source":"warehouse","table":{"dataset":"d","name":"sales"},"relationship_type":"array","field_mapping":{"id":"todo_id"}}}}],
        \\ "object_relationships":[{"name":"user",
    );
    const both = try std.mem.replaceOwned(u8, arena, joined, "}]}],\n",
        \\}]},{"name":"warehouse","kind":"bigquery","tables":[]}],
    );
    const report = try convertText(arena, both);
    try std.testing.expect(report.metadata == null);
    try std.testing.expectEqual(.blocked, try Probe.class(report, "sources[1]"));
    try std.testing.expectEqual(.blocked, try Probe.class(report, "sources[0].tables[1].remote_relationships[0].definition.to_source"));
}

test "a remote schema converts whole, or stops the import" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try (Parts{}).text(arena);
    const sdl = "type Query { pet(id: Int): String } type Mutation { adopt: Int }";
    const run = struct {
        fn report(a: std.mem.Allocator, export_text: []const u8, remote: []const u8, inherited: []const u8, service: ?[]const u8) !conversion.Report {
            const source = try std.fmt.allocPrint(a, "{{\"remote_schemas\":[{s}],{s}{s}", .{ remote, inherited, export_text[1..] });
            var failure: load.Failure = .{};
            var bundle = try load.parseJson(a, source, &failure);
            if (service) |text| try bundle.remote_sdls.put(a, "pets", text);
            return conversion.convert(a, bundle, catalog);
        }
    };
    const whole =
        \\{"name":"pets","comment":"c","definition":{"url":"https://pets.internal/graphql","timeout_seconds":5,
        \\ "forward_client_headers":true,"headers":[{"name":"x-key","value_from_env":"PETS_KEY"}],
        \\ "customization":{"root_fields_namespace":"store","type_names":{"prefix":"P_","mapping":{}},
        \\  "field_names":[{"parent_type":"Query","prefix":"find_"}]}},
        \\ "permissions":[{"role":"keeper","definition":{"schema":"type Query { pet(id: Int): String }"}},
        \\  {"role":"vet","definition":{"schema":"type Query { pet: String }"}}]}
    ;
    const inherited =
        \\"inherited_roles":[{"role_name":"senior","role_set":["keeper"]},{"role_name":"mixed","role_set":["keeper","vet","user"]}],
    ;
    const report = try run.report(arena, base, whole, inherited, sdl);
    for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    try std.testing.expectEqual(@as(usize, 0), report.blocked());
    const metadata = try schema.metadata.parse(arena, report.metadata.?);
    const remote = metadata.remote_schemas[0];
    try std.testing.expectEqualStrings("store", remote.namespace);
    try std.testing.expectEqualStrings("find_", remote.root_fields.prefix);
    // Only the queries were named, so the mutations keep theirs.
    try std.testing.expectEqualStrings("", remote.mutation_fields.?.prefix);
    try std.testing.expectEqualStrings("P_", remote.type_names.prefix);
    try std.testing.expectEqual(@as(u32, 5), remote.timeout_seconds);
    try std.testing.expectEqualStrings("PETS_KEY", report.environment[0]);
    // `senior` is given what its one parent with any has; `mixed` nothing.
    try std.testing.expectEqual(@as(usize, 3), remote.roles.len);
    try std.testing.expectEqualStrings("senior", remote.roles[2].role);

    // With no schema for the service there is nothing to publish.
    const unread = try run.report(arena, base, whole, inherited, null);
    try std.testing.expect(unread.metadata == null);
    try expectNoted(unread, "--remote-sdls");

    for ([_]struct { []const u8, []const u8 }{
        .{ "{\"name\":\"pets\",\"definition\":{\"url_from_env\":\"PETS\"}}", "state it as url" },
        .{ "{\"name\":\"pets\",\"definition\":{\"url\":\"{{PETS}}/graphql\"}}", "environment template" },
        .{ "{\"name\":\"pets\",\"definition\":{\"url\":\"http://pets.example/graphql\"}}", "https or loopback" },
        .{ "{\"name\":\"pets\",\"definition\":{\"url\":\"https://p/g\",\"timeout_seconds\":0}}", "seconds" },
        .{ "{\"name\":\"pets\",\"definition\":{\"url\":\"https://p/g\",\"customization\":{\"other\":1}}}", "not a known customization" },
        .{ "{\"name\":\"pets\",\"definition\":{\"url\":\"https://p/g\",\"customization\":{\"field_names\":[{\"parent_type\":\"Pet\",\"prefix\":\"a\"},{\"parent_type\":\"Pet\",\"prefix\":\"b\"}]}}}", "named twice" },
        .{ "{\"name\":\"pets\",\"definition\":{\"url\":\"https://p/g\"},\"remote_relationships\":[{\"type_name\":\"Pet\"}]}", "remote relationships" },
    }) |case| {
        const refused = try run.report(arena, base, case[0], "", sdl);
        try std.testing.expect(refused.metadata == null);
        expectNoted(refused, case[1]) catch |err| {
            std.debug.print("case {s}\n", .{case[0]});
            return err;
        };
    }
}

test "a federated table is an entity, and only version 1 is read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try (Parts{}).text(arena);
    for ([_][]const u8{ "v1", "v2" }, [_]bool{ true, false }) |version, accepted| {
        const added = try std.fmt.allocPrint(arena, "\"apollo_federation_config\":{{\"enable\":\"{s}\"}},\"object_relationships\":[{{\"name\":\"user\",", .{version});
        const source = try std.mem.replaceOwned(u8, arena, base, "\"object_relationships\":[{\"name\":\"user\",", added);
        const report = try convertText(arena, source);
        if (!accepted) {
            try expectBlocked(report, "apollo_federation_config");
            continue;
        }
        const metadata = try schema.metadata.parse(arena, report.metadata.?);
        try std.testing.expectEqual(@as(usize, 1), metadata.entities.len);
    }
}

test "a remote relationship converts to a join, or stops the import" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const remote =
        \\{"name":"pets","definition":{"url":"https://pets.internal/graphql"}}
    ;
    const run = struct {
        fn report(a: std.mem.Allocator, definition: []const u8, service: []const u8) !conversion.Report {
            const account = "{\"table\":{\"schema\":\"public\",\"name\":\"account\"},";
            const tracked = try std.fmt.allocPrint(a, "{s}\"configuration\":{{\"column_config\":{{\"id\":{{\"custom_name\":\"key\"}}}}}}," ++
                "\"remote_relationships\":[{{\"name\":\"pet\",\"definition\":{s}}}],", .{ account, definition });
            const export_text = try std.mem.replaceOwned(u8, a, try (Parts{}).text(a), account, tracked);
            const source = try std.fmt.allocPrint(a, "{{\"remote_schemas\":[{s}],{s}", .{ service, export_text[1..] });
            var failure: load.Failure = .{};
            var bundle = try load.parseJson(a, source, &failure);
            try bundle.remote_sdls.put(a, "pets", "type Query { pet(id: Int, tag: String): String }");
            return conversion.convert(a, bundle, catalog);
        }
    };
    const report = try run.report(arena,
        \\{"to_remote_schema":{"remote_schema":"pets","lhs_fields":["id"],
        \\ "remote_field":{"pet":{"arguments":{"id":"$id","tag":"fixed"}}}}}
    , remote);
    for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    try std.testing.expectEqual(@as(usize, 0), report.blocked());
    const join = (try schema.metadata.parse(arena, report.metadata.?)).remote_relationships[0];
    try std.testing.expectEqualStrings("account", join.source);
    // A renamed column is bound by the name it is published under.
    const arguments = join.field.object.get("pet").?.object.get("arguments").?.object;
    try std.testing.expectEqualStrings("$key", arguments.get("id").?.string);
    try std.testing.expectEqualStrings("fixed", arguments.get("tag").?.string);

    for ([_]struct { []const u8, []const u8 }{
        .{ "{\"to_source\":{\"source\":\"warehouse\",\"table\":{\"schema\":\"public\",\"name\":\"todo\"},\"relationship_type\":\"object\",\"field_mapping\":{}}}", "another database" },
        .{ "{\"to_elsewhere\":{}}", "to_source" },
        .{ "{\"to_remote_schema\":{\"remote_schema\":\"gone\",\"lhs_fields\":[\"id\"],\"remote_field\":{}}}", "not converted" },
        .{ "{\"to_remote_schema\":{\"remote_schema\":\"pets\",\"lhs_fields\":[\"id\"],\"remote_field\":{\"pet\":{\"arguments\":{\"id\":\"$name\"}}}}}", "lhs_fields" },
    }) |case| {
        const refused = try run.report(arena, case[0], remote);
        try std.testing.expect(refused.metadata == null);
        expectNoted(refused, case[1]) catch |err| {
            std.debug.print("case {s}\n", .{case[0]});
            return err;
        };
    }
}

test "an event trigger converts whole, or stops the import" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run = struct {
        fn report(a: std.mem.Allocator, trigger: []const u8) !conversion.Report {
            const account = "{\"table\":{\"schema\":\"public\",\"name\":\"account\"},";
            const tracked = try std.fmt.allocPrint(a, "{s}\"configuration\":{{\"column_config\":{{\"id\":{{\"custom_name\":\"key\"}}}}}}," ++
                "\"event_triggers\":[{s}],", .{ account, trigger });
            return convertText(a, try std.mem.replaceOwned(u8, a, try (Parts{}).text(a), account, tracked));
        }
    };
    const whole =
        \\{"name":"account_changed","definition":{"enable_manual":true,
        \\ "insert":{"columns":"*"},"update":{"columns":["id"],"payload":"*"},"delete":{"columns":"*","payload":["id"]}},
        \\ "retry_conf":{"num_retries":3,"interval_sec":15,"timeout_sec":20},"webhook":"https://hooks.internal/account",
        \\ "headers":[{"name":"x-token","value_from_env":"HOOK_TOKEN"}],"cleanup_config":{"paused":true}}
    ;
    const report = try run.report(arena, whole);
    for (report.entries) |entry| if (entry.class == .blocked) std.debug.print("blocked: {s}: {s}\n", .{ entry.path, entry.note });
    try std.testing.expectEqual(@as(usize, 0), report.blocked());
    const trigger = (try schema.metadata.parse(arena, report.metadata.?)).event_triggers[0];
    try std.testing.expectEqualStrings("account", trigger.table);
    try std.testing.expectEqualStrings("https://hooks.internal/account", trigger.url.?);
    try std.testing.expect(trigger.manual);
    try std.testing.expectEqual(@as(u32, 3), trigger.retries);
    try std.testing.expectEqual(@as(u32, 15), trigger.retry_interval_seconds);
    try std.testing.expectEqual(@as(u32, 20), trigger.timeout_seconds);
    try std.testing.expect(trigger.insert.?.columns == null and trigger.insert.?.payload == null);
    // Paused cleanup keeps everything, as here.
    try std.testing.expect(trigger.retention_hours == null);
    for ([_]struct { []const u8, u32 }{
        .{ "{\"schedule\":\"0 0 * * *\",\"batch_size\":100,\"clear_older_than\":24,\"timeout\":60,\"clean_invocation_logs\":false}", 24 },
        .{ "{\"schedule\":\"0 0 * * *\"}", 168 },
    }) |case| {
        const cleaned = try run.report(arena, try std.mem.replaceOwned(u8, arena, whole, "{\"paused\":true}", case[0]));
        try std.testing.expectEqual(@as(?u32, case[1]), (try schema.metadata.parse(arena, cleaned.metadata.?)).event_triggers[0].retention_hours);
    }
    // A renamed column is named as it is published.
    try std.testing.expectEqualStrings("key", trigger.update.?.columns.?[0]);
    try std.testing.expectEqualStrings("key", trigger.delete.?.payload.?[0]);

    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "https://hooks.internal/account", "{{BASE}}/account", ".webhook" },
        .{ "https://hooks.internal/account", "http://elsewhere/account", ".webhook" },
        .{ "\"webhook\":", "\"webhook_from_env\":", ".webhook_from_env" },
        .{ "\"paused\":true", "\"clear_older_than\":0", ".cleanup_config" },
        .{ "\"account_changed\"", "\"account changed\"", ".name" },
        .{ "\"num_retries\":3", "\"num_retries\":1000", ".num_retries" },
        .{ "\"columns\":[\"id\"]", "\"columns\":7", ".columns" },
        .{ "\"cleanup_config\"", "\"future\"", ".future" },
    }) |case| {
        const changed = try std.mem.replaceOwned(u8, arena, whole, case[0], case[1]);
        try std.testing.expect(!std.mem.eql(u8, changed, whole));
        expectBlocked(try run.report(arena, changed), case[2]) catch |err| {
            std.debug.print("case {s}\n", .{case[2]});
            return err;
        };
    }
}
