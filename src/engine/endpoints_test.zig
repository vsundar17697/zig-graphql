//! Which REST bindings compile, who may call them, and how a request becomes
//! variables.

const std = @import("std");
const schema = @import("schema");
const engine = @import("root.zig");
const endpoints = engine.endpoints;

const rows: schema.IntrospectionRows = .{
    .tables = &.{.{ .schema_name = "public", .table_name = "todo" }},
    .columns = &.{
        .{ .table_name = "todo", .column_name = "id", .pg_type = "integer", .nullable = false },
        .{ .table_name = "todo", .column_name = "title", .pg_type = "text", .nullable = false },
    },
    .primary_keys = &.{.{ .table_name = "todo", .column_name = "id" }},
    .foreign_keys = &.{},
};

const by_id = "query($id: Int!) { todo_by_pk(id: $id) { id title } }";
const remove = "mutation($id: Int!) { delete_todo_by_pk(id: $id) { id } }";

fn compile(arena: std.mem.Allocator, declarations: []const endpoints.Declaration) !engine.Project {
    var metadata = try schema.metadata.parse(arena,
        \\{"version":1,"tables":["todo"],"roles":[
        \\ {"name":"reader","select":[{"collection":"todo","columns":["id","title"]}]},
        \\ {"name":"counter","select":[{"collection":"todo","columns":["id"]}]}]}
    );
    metadata.endpoints = declarations;
    return engine.compileProject(arena, rows, null, metadata);
}

fn one(method: []const u8, path: []const u8, query: []const u8) endpoints.Declaration {
    return .{ .name = "one", .method = method, .path = path, .query = query };
}

test "a binding records who may call it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project = try compile(arena, &.{
        one("GET", "/api/rest/todo/:id", by_id),
        .{ .name = "ids", .method = "GET", .path = "/api/rest/ids", .query = "query($limit: Int) { todo(limit: $limit) { id } }" },
        .{ .name = "remove", .method = "DELETE", .path = "/api/rest/todo/:id", .query = remove },
    });
    try std.testing.expectEqual(@as(usize, 1), project.endpoints[0].roles.len);
    try std.testing.expectEqualStrings("reader", project.endpoints[0].roles[0]);
    try std.testing.expectEqual(@as(usize, 2), project.endpoints[1].roles.len);
    try std.testing.expectEqualStrings("counter", project.endpoints[1].roles[0]);
    // Only the operator may delete.
    try std.testing.expectEqual(@as(usize, 0), project.endpoints[2].roles.len);
}

test "a binding that cannot work is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { expected: anyerror, declarations: []const endpoints.Declaration };
    for ([_]Case{
        // Two templates that can answer one request.
        .{ .expected = error.AmbiguousEndpoint, .declarations = &.{
            one("GET", "/api/rest/todo/:id", by_id),
            .{ .name = "open", .method = "GET", .path = "/api/rest/todo/open", .query = "{ todo { id } }" },
        } },
        .{ .expected = error.DuplicateEndpoint, .declarations = &.{
            one("GET", "/api/rest/a", "{ todo { id } }"), one("GET", "/api/rest/b", "{ todo { id } }"),
        } },
        // Reserved and malformed paths.
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/graphql", "{ todo { id } }")} },
        // `/api/v1/` takes reads with one value, declared its own way.
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/api/v1/todo/:id", "query($id: Int!) { todo(where: {id: {_eq: $id}}) { id } }")} },
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/api/v1/pages/todo", "{ todo { id } }")} },
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/api/v1/objects/x", "{ todo { id } }")} },
        .{ .expected = error.UnsafeEndpoint, .declarations = &.{one("POST", "/api/v1/todo", "{ todo { id } }")} },
        .{ .expected = error.InvalidEndpointDocument, .declarations = &.{one("GET", "/api/v1/todo", "{ todo { id } again: todo { id } }")} },
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/api/rest/../healthz", "{ todo { id } }")} },
        .{ .expected = error.InvalidEndpointMethod, .declarations = &.{one("HEAD", "/api/rest/a", "{ todo { id } }")} },
        .{ .expected = error.UnsafeEndpoint, .declarations = &.{one("GET", "/api/rest/todo/:id", remove)} },
        // A missing collection or column.
        .{ .expected = error.InvalidEndpoint, .declarations = &.{one("GET", "/api/rest/a", "{ note { id } }")} },
        .{ .expected = error.InvalidEndpoint, .declarations = &.{one("GET", "/api/rest/a", "{ todo { owner } }")} },
        // A variable that cannot be used where it is.
        .{ .expected = error.InvalidEndpoint, .declarations = &.{one("GET", "/api/rest/:id", "query($id: String!) { todo_by_pk(id: $id) { id } }")} },
        .{ .expected = error.EndpointParameter, .declarations = &.{one("GET", "/api/rest/:id", "{ todo { id } }")} },
        .{ .expected = error.EndpointParameter, .declarations = &.{one("GET", "/api/rest/:ids", "query($ids: [Int!]) { todo(where: {id: {_in: $ids}}) { id } }")} },
        .{ .expected = error.InvalidEndpointDocument, .declarations = &.{one("GET", "/api/rest/a", "query A { todo { id } } query B { todo { id } }")} },
        .{ .expected = error.InvalidEndpointDocument, .declarations = &.{one("GET", "/api/rest/a", "{ __schema { types { name } } }")} },
    }) |case| {
        try std.testing.expectError(case.expected, compile(arena, case.declarations));
    }
}

test "request values become typed variables once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project = try compile(arena, &.{one("POST", "/api/rest/t/:title", "query($title: String!, $limit: Int, $flag: Boolean!) { todo(where: {title: {_eq: $title}}, limit: $limit) @include(if: $flag) { id } }")});
    const endpoint = &project.endpoints[0];
    try std.testing.expect(endpoints.find(project.endpoints, .POST, "/api/rest/t/a%2Fb") == endpoint);
    try std.testing.expect(endpoints.find(project.endpoints, .POST, "/api/rest/t/a/b") == null);
    try std.testing.expect(endpoints.find(project.endpoints, .POST, "/api/rest/t/") == null);
    try std.testing.expect(endpoints.find(project.endpoints, .GET, "/api/rest/t/a") == null);

    const values = try endpoints.variables(arena, endpoint, "/api/rest/t/a%2Fb+c?limit=2&flag=true", null);
    try std.testing.expectEqualStrings("a/b+c", values.get("title").?.string);
    try std.testing.expectEqual(@as(i64, 2), values.get("limit").?.integer);
    try std.testing.expect(values.get("flag").?.bool);

    var body: std.json.ObjectMap = .empty;
    try body.put(arena, "limit", .{ .integer = 1 });
    try std.testing.expectError(error.DuplicateParameter, endpoints.variables(arena, endpoint, "/api/rest/t/x?limit=2", body));
    try std.testing.expectError(error.DuplicateParameter, endpoints.variables(arena, endpoint, "/api/rest/t/x?title=y", null));
    try std.testing.expectError(error.UnknownParameter, endpoints.variables(arena, endpoint, "/api/rest/t/x?owner=1", null));
    try std.testing.expectError(error.InvalidParameter, endpoints.variables(arena, endpoint, "/api/rest/t/x?limit=two", null));
    try std.testing.expectError(error.InvalidParameter, endpoints.variables(arena, endpoint, "/api/rest/t/x?limit", null));
    try std.testing.expectError(error.InvalidParameter, endpoints.variables(arena, endpoint, "/api/rest/t/%ff", null));
}
