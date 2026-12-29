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
        const project = try root.compileProject(a, .{ .rows = rows, .metadata = try @import("tenancy").place(a, metadata, tenant) }, null);
        const role = project.roles.get("writer").?;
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
            const authorized = try executor.write_policy.apply(a, operation, &project.model, role.grants, .{ .signed = .empty });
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

test "a project with shared tables is held to a tenant or refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = @import("root.zig");
    const tenancy = @import("tenancy");
    const catalog: schema.IntrospectionRows = .{
        .tables = &.{ .{ .schema_name = "public", .table_name = "note" }, .{ .schema_name = "public", .table_name = "country" } },
        .columns = &.{
            .{ .schema_name = "public", .table_name = "note", .column_name = "id", .pg_type = "integer", .nullable = false },
            .{ .schema_name = "public", .table_name = "note", .column_name = "tenant_id", .pg_type = "uuid", .nullable = false },
            .{ .schema_name = "public", .table_name = "country", .column_name = "code", .pg_type = "text", .nullable = false },
        },
    };
    const declared =
        \\{"version": 1, "tables": ["note", "country"], "column_names": {"note": {"tenant_id": "account"}},
        \\ "event_triggers": [{"name": "noted", "table": "note", "insert": {"payload": ["id"]}, "delete": {}},
        \\  {"name": "named", "table": "country", "insert": {}}],
        \\ "roles": [{"name": "member", "select": [
        \\  {"collection": "note", "columns": ["id"], "predicate": {}, "insert_columns": ["id", "account"], "update_columns": ["account"],
        \\   "insert_session_presets": {"account": "X-Hasura-Tenant-Id"}, "update_presets": {"id": 7}},
        \\  {"collection": "country", "columns": ["code"], "predicate": {}}]}]}
    ;
    const metadata = try schema.metadata.parse(a, declared);
    const rows: tenancy.Rows = .{ .column = "tenant_id", .global = &.{"country"} };
    const shared = try tenancy.share(a, metadata, rows, .none);
    const grant = shared.roles[0].select[0];
    try std.testing.expectEqual(1, grant.insert_columns.?.len);
    try std.testing.expect(grant.update_columns == null and grant.insert_session_presets.map.count() == 0);
    // Nor is anything preset by an update that there is no longer.
    try std.testing.expectEqual(0, grant.update_presets.map.count());
    // What was given is left as it was.
    try std.testing.expectEqual(2, metadata.roles[0].select[0].insert_columns.?.len);

    const project = try root.compileProject(a, .{ .rows = catalog, .metadata = metadata, .shared = rows }, null);
    try std.testing.expectEqualStrings("account", project.model.collections.get("note").?.tenant.?);
    try std.testing.expect(project.model.collections.get("country").?.tenant == null and project.model.requires_tenant);

    // An event says whose its row is, under the database's name for the column.
    try std.testing.expectEqual(3, project.events.len);
    for (project.events, [_]?[]const u8{ "NEW.\"tenant_id\"::pg_catalog.text", "OLD.\"tenant_id\"::pg_catalog.text", null }) |trigger, expected| {
        const named = std.mem.indexOf(u8, trigger.body, "session, tenant)") != null;
        try std.testing.expectEqual(expected != null, named);
        if (expected) |column| try std.testing.expect(std.mem.indexOf(u8, trigger.body, column) != null);
    }

    // Without the claim there is no condition to do without.
    var bound: commands.Session = .{ .role = project.roles.getPtr("member").?, .claims = .{ .signed = .empty } };
    const text = "{ note { id } }";
    try std.testing.expectError(error.TenantRequired, root.planDocument(a, &project.model, &project.types, text, bound, null));
    bound.tenant = .{ .id = "north", .epoch = 1, .valid_ms = 1000 };
    try std.testing.expectError(error.MissingSessionClaim, root.planDocument(a, &project.model, &project.types, text, bound, null));

    const wide: tenancy.Rows = .{ .column = "tenant_id", .global = &.{ "country", "note" } };
    try std.testing.expectError(error.GlobalTableWritten, tenancy.share(a, metadata, wide, .none));
}

test "a manifest of shared tables says where they are and who is in a tenant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tenancy = @import("tenancy");
    const held = try tenancy.Manifest.parse(a,
        \\{"project":"shop","isolation":"shared","shared":{"target":"db","epoch":3,"column":"tenant_id"},
        \\ "signed":{"issuer":"i","roles":["member"]},
        \\ "members":[{"issuer":"i","subject":"out","tenant":"north","roles":["member"],"suspended":true}]}
    );
    var claims: std.json.ObjectMap = .empty;
    const ann: tenancy.Identity = .{ .issuer = "i", .subject = "ann" };
    try std.testing.expectError(error.Denied, tenancy.pin(a, &held, ann, "member", claims));
    try claims.put(a, "X-Hasura-Tenant-Id", .{ .string = "south" });
    const bound = try tenancy.pin(a, &held, ann, "member", claims);
    try std.testing.expectEqualStrings("south", bound.pinned.id);
    try std.testing.expectEqualStrings("south", bound.claims.get("x-hasura-tenant-id").?.string);
    try std.testing.expectError(error.Denied, tenancy.pin(a, &held, ann, "admin", claims));
    try std.testing.expectError(error.Denied, tenancy.pin(a, &held, .{ .issuer = "j", .subject = "ann" }, "member", claims));
    try claims.put(a, "X-Hasura-Tenant-Id", .{ .string = "north" });
    if (tenancy.pin(a, &held, .{ .issuer = "i", .subject = "out" }, "member", claims)) |_| return error.TestUnexpectedResult else |_| {}

    for ([_][]const u8{
        \\{"project":"shop","isolation":"shared"}
        ,
        \\{"project":"shop","isolation":"shared","shared":{"target":"db","epoch":1,"column":"t"},"tenants":[{"id":"a","target":"db","epoch":1}]}
        ,
        \\{"project":"shop","isolation":"shared","shared":{"target":"db","epoch":1,"column":"t"},"registered":{"issuer":"i","table":"m","column":"u","roles":["r"]}}
        ,
        \\{"project":"shop","isolation":"shared","shared":{"target":"db","epoch":1,"column":"t","columns":{"x":"id"},"global":["x"]}}
        ,
        \\{"project":"shop","isolation":"database","serves":"a","tenants":[{"id":"a","target":"db","epoch":1}],"signed":{"issuer":"i","roles":["r"]}}
        ,
    }) |text| try std.testing.expectError(error.InvalidTenancyManifest, tenancy.Manifest.parse(a, text));
}
