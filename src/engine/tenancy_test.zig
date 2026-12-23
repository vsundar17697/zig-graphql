const std = @import("std");
const schema = @import("schema");
const commands = @import("commands.zig");

test "a role's write scopes stay in the tenant's schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = @import("root.zig");
    const executor = @import("executor");
    const sql_gen = @import("sql_gen");
    const ndc_ir = @import("ndc_ir");
    const metadata = try schema.metadata.parse(a,
        \\{"version": 1, "tables": ["note", "member"], "roles": [{"name": "writer", "select": [
        \\  {"collection": "note", "columns": ["id", "body"], "predicate": {},
        \\   "insert_columns": ["id", "body"], "insert_scope": {"_exists": {"_table": "member", "_where": {}}},
        \\   "update_columns": ["body"], "update_filter": {"_exists": {"_table": "member", "_where": {}}},
        \\   "allow_delete": true, "delete_filter": {"_exists": {"_table": "member", "_where": {}}}}]}]}
    );
    for ([_][]const u8{ "north", "south" }) |tenant| {
        const rows: schema.IntrospectionRows = .{
            .tables = &.{ .{ .schema_name = tenant, .table_name = "note" }, .{ .schema_name = tenant, .table_name = "member" } },
            .columns = &.{
                .{ .schema_name = tenant, .table_name = "note", .column_name = "id", .pg_type = "integer", .nullable = false },
                .{ .schema_name = tenant, .table_name = "note", .column_name = "body", .pg_type = "text", .nullable = false },
                .{ .schema_name = tenant, .table_name = "member", .column_name = "id", .pg_type = "integer", .nullable = false },
            },
            .primary_keys = &.{.{ .schema_name = tenant, .table_name = "note", .column_name = "id" }},
        };
        const project = try root.compileProject(a, rows, null, try @import("tenancy").place(a, metadata, tenant));
        const role = project.roles.get("writer").?;
        var claims: std.json.ObjectMap = .empty;
        var body: std.json.ObjectMap = .empty;
        try body.put(a, "body", .{ .string = "x" });
        var row: std.json.ObjectMap = .empty;
        try row.put(a, "id", .{ .integer = 1 });
        try row.put(a, "body", .{ .string = "x" });
        var inserted: std.json.ObjectMap = .empty;
        try inserted.put(a, "objects", .{ .object = row });
        var assigned: std.json.ObjectMap = .empty;
        try assigned.put(a, "_set", .{ .object = body });
        const none: ndc_ir.Expression = .{ .and_ = &.{} };
        try assigned.put(a, "where", .{ .object = .empty });
        var deleted: std.json.ObjectMap = .empty;
        try deleted.put(a, "where", .{ .object = .empty });
        for ([_]ndc_ir.MutationOperation{
            .{ .name = "insert_note", .arguments = inserted },
            .{ .name = "update_note", .arguments = assigned, .predicate = none },
            .{ .name = "delete_note", .arguments = deleted, .predicate = none },
        }) |operation| {
            const authorized = try executor.write_policy.applyForRole(a, operation, &project.model, role.grants, .{ .values = &claims });
            const sql = (try sql_gen.generateMutation(a, &authorized, &project.model)).sql;
            const own = try std.fmt.allocPrint(a, "\"{s}\".\"member\"", .{tenant});
            try std.testing.expect(std.mem.indexOf(u8, sql, own) != null);
            const other = if (tenant[0] == 'n') "\"south\"" else "\"north\"";
            try std.testing.expect(std.mem.indexOf(u8, sql, other) == null and std.mem.indexOf(u8, sql, "\"public\"") == null);
        }
    }
}

test "headers are not an identity to pin" {
    const role: @import("roles.zig").Role = .{ .name = "member", .schema_model = .{}, .type_system = .{ .types = .empty, .query_type_name = "query_root", .mutation_type_name = null } };
    const serving: @import("tenancy").Tenancy = .{ .project = "shop", .tenant = "north", .target = "db", .epoch = 1, .directory = undefined };
    try std.testing.expectError(error.InvalidIdentity, commands.pin(std.testing.allocator, &serving, .{ .issuer = "idp", .subject = "ann" }, .{ .role = &role, .claims = .{ .headers = .{} } }));
}
