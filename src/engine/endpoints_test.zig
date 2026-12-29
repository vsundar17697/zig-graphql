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
    return engine.compileProject(arena, .{ .rows = rows, .metadata = metadata }, null);
}

fn one(method: []const u8, path: []const u8, query: []const u8) endpoints.Declaration {
    return .{ .name = "one", .method = method, .path = path, .query = query };
}

test "a binding records who may call it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project = try compile(arena, &.{
        one("GET", "/api/v1/todo/{id}", by_id),
        .{ .name = "ids", .method = "GET", .path = "/api/v1/ids", .query = "query($limit: Int) { todo(limit: $limit) { id } }" },
        .{ .name = "remove", .method = "DELETE", .path = "/api/v1/todo/{id}", .query = remove },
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
            one("GET", "/api/v1/todo/{id}", by_id),
            .{ .name = "open", .method = "GET", .path = "/api/v1/todo/open", .query = "{ todo { id } }" },
        } },
        .{ .expected = error.DuplicateEndpoint, .declarations = &.{
            one("GET", "/api/v1/a", "{ todo { id } }"), one("GET", "/api/v1/b", "{ todo { id } }"),
        } },
        // Reserved and malformed paths.
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/graphql", "{ todo { id } }")} },
        // Only under `/api/v1/`, one value, declared its own way; only a read is a GET.
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/api/rest/todo", "{ todo { id } }")} },
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/api/v1/todo/:id", "query($id: Int!) { todo(where: {id: {_eq: $id}}) { id } }")} },
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/api/v1/pages/todo", "{ todo { id } }")} },
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/api/v1/objects/x", "{ todo { id } }")} },
        .{ .expected = error.UnsafeEndpoint, .declarations = &.{one("POST", "/api/v1/todo", "{ todo { id } }")} },
        .{ .expected = error.UnsafeEndpoint, .declarations = &.{one("GET", "/api/v1/todo/{id}", remove)} },
        .{ .expected = error.InvalidEndpointDocument, .declarations = &.{one("POST", "/api/v1/todo", "mutation { a: delete_todo_by_pk(id: 1) { id } b: delete_todo_by_pk(id: 2) { id } }")} },
        .{ .expected = error.InvalidEndpointDocument, .declarations = &.{one("GET", "/api/v1/todo", "{ todo { id } again: todo { id } }")} },
        .{ .expected = error.AmbiguousEndpoint, .declarations = &.{
            one("GET", "/api/v1/todo/{id}", by_id),
            .{ .name = "remove", .method = "DELETE", .path = "/api/v1/todo/{key}", .query = "mutation($key: Int!) { delete_todo_by_pk(id: $key) { id } }" },
        } },
        .{ .expected = error.InvalidEndpointPath, .declarations = &.{one("GET", "/api/v1/../healthz", "{ todo { id } }")} },
        .{ .expected = error.InvalidEndpointMethod, .declarations = &.{one("HEAD", "/api/v1/a", "{ todo { id } }")} },
        .{ .expected = error.UnsafeEndpoint, .declarations = &.{one("GET", "/api/v1/todo/{id}", remove)} },
        // A missing collection or column.
        .{ .expected = error.InvalidEndpoint, .declarations = &.{one("GET", "/api/v1/a", "{ note { id } }")} },
        .{ .expected = error.InvalidEndpoint, .declarations = &.{one("GET", "/api/v1/a", "{ todo { owner } }")} },
        // A variable that cannot be used where it is.
        .{ .expected = error.InvalidEndpoint, .declarations = &.{one("GET", "/api/v1/{id}", "query($id: String!) { todo_by_pk(id: $id) { id } }")} },
        .{ .expected = error.EndpointParameter, .declarations = &.{one("GET", "/api/v1/{id}", "{ todo { id } }")} },
        .{ .expected = error.EndpointParameter, .declarations = &.{one("GET", "/api/v1/{ids}", "query($ids: [Int!]) { todo(where: {id: {_in: $ids}}) { id } }")} },
        .{ .expected = error.InvalidEndpointDocument, .declarations = &.{one("GET", "/api/v1/a", "query A { todo { id } } query B { todo { id } }")} },
        .{ .expected = error.InvalidEndpointDocument, .declarations = &.{one("GET", "/api/v1/a", "{ __schema { types { name } } }")} },
    }) |case| {
        try std.testing.expectError(case.expected, compile(arena, case.declarations));
    }
}

test "a stored write is served under /api/v1 by its method and path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project = try compile(arena, &.{
        one("DELETE", "/api/v1/todo/{id}", remove),
        .{ .name = "read", .method = "GET", .path = "/api/v1/todo/{id}", .query = by_id },
    });
    try std.testing.expect(project.endpoints[0].mutation);
    try std.testing.expect(endpoints.find(project.endpoints, .DELETE, "/api/v1/todo/4") == &project.endpoints[0]);

    const described = try engine.openapi.text(arena, &project, null);
    const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, described, .{});
    const path = document.object.get("paths").?.object.get("/api/v1/todo/{id}").?.object;
    try std.testing.expect(path.get("get") != null);
    try std.testing.expect(path.get("delete").?.object.get("responses").?.object.get("409") != null);
}

test "request values become typed variables once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project = try compile(arena, &.{one("GET", "/api/v1/t/{title}", "query($title: String!, $limit: Int, $flag: Boolean!) { todo(where: {title: {_eq: $title}}, limit: $limit) { id title @include(if: $flag) } }")});
    const endpoint = &project.endpoints[0];
    try std.testing.expect(endpoints.find(project.endpoints, .GET, "/api/v1/t/a%2Fb") == endpoint);
    try std.testing.expect(endpoints.find(project.endpoints, .GET, "/api/v1/t/a/b") == null);
    try std.testing.expect(endpoints.find(project.endpoints, .GET, "/api/v1/t/") == null);
    try std.testing.expect(endpoints.find(project.endpoints, .POST, "/api/v1/t/a") == null);

    const values = try endpoints.variables(arena, endpoint, "/api/v1/t/a%2Fb+c?limit=2&flag=true", null);
    try std.testing.expectEqualStrings("a/b+c", values.get("title").?.string);
    try std.testing.expectEqual(@as(i64, 2), values.get("limit").?.integer);
    try std.testing.expect(values.get("flag").?.bool);

    var body: std.json.ObjectMap = .empty;
    try body.put(arena, "limit", .{ .integer = 1 });
    try std.testing.expectError(error.DuplicateParameter, endpoints.variables(arena, endpoint, "/api/v1/t/x?limit=2", body));
    try std.testing.expectError(error.DuplicateParameter, endpoints.variables(arena, endpoint, "/api/v1/t/x?title=y", null));
    try std.testing.expectError(error.UnknownParameter, endpoints.variables(arena, endpoint, "/api/v1/t/x?owner=1", null));
    try std.testing.expectError(error.InvalidParameter, endpoints.variables(arena, endpoint, "/api/v1/t/x?limit=two", null));
    try std.testing.expectError(error.InvalidParameter, endpoints.variables(arena, endpoint, "/api/v1/t/x?limit", null));
    try std.testing.expectError(error.InvalidParameter, endpoints.variables(arena, endpoint, "/api/v1/t/%ff", null));
}
