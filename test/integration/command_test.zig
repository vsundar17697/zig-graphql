//! G1.10: native commands in an embedded host. The same transaction and grants
//! as generated CRUD, with no HTTP.
const std = @import("std");
const pg_gql = @import("pg_gql");
const fixture = @import("fixture.zig");

const engine = pg_gql.engine;
const Connection = pg_gql.pg_wire.Connection;

const metadata_json =
    \\{"version":1,"tables":["command_probe"],"roles":[{"name":"writer","select":[{
    \\"collection":"command_probe","columns":["command_probe_id","owner_id","note"],
    \\"owner":{"column":"owner_id","claim":"x-hasura-user-id"},"insert_columns":["note"]}]}]}
;

fn insertRaw(ctx: *engine.Context, note: []const u8) !void {
    var result = try ctx.query("INSERT INTO command_probe (owner_id, note) VALUES (9, $1)", &.{.{ .text = note }});
    result.deinit();
}

fn scoped(ctx: *engine.Context) !void {
    // Generated CRUD under the caller's grants: the owner is preset and only
    // the caller's rows are visible.
    _ = try ctx.write("mutation{insert_command_probe(objects:[{note:\"scoped\"}]){affected_rows}}");
    const rows = try ctx.read("{command_probe{note}}");
    try ctx.set("seen", .{ .integer = @intCast(rows.object.get("rows").?.array.items.len) });
}

fn forge(ctx: *engine.Context) !void {
    _ = try ctx.write("mutation{insert_command_probe(objects:[{note:\"forged\",owner_id:9}]){affected_rows}}");
    try ctx.set("seen", .{ .integer = 0 });
}

fn swallow(ctx: *engine.Context) !void {
    try insertRaw(ctx, "swallowed");
    if (ctx.query("SELECT 1/0", &.{})) |result| {
        var owned = result;
        owned.deinit();
    } else |_| {}
    try ctx.set("seen", .{ .integer = 0 });
}

fn escape(ctx: *engine.Context) !void {
    try insertRaw(ctx, "before-escape");
    var result = try ctx.query("COMMIT", &.{});
    result.deinit();
    try ctx.set("seen", .{ .integer = 0 });
}

fn slow(ctx: *engine.Context) !void {
    try insertRaw(ctx, "slow");
    var result = try ctx.query("SELECT pg_sleep(2)", &.{});
    result.deinit();
    try ctx.set("seen", .{ .integer = 0 });
}

fn peek(ctx: *engine.Context) !void {
    var result = try ctx.query("SELECT count(*) FROM command_probe", &.{});
    defer result.deinit();
    try ctx.set("seen", .{ .integer = try std.fmt.parseInt(i64, result.rows[0].columns[0].?, 10) });
}

/// Declared a query, but writes.
fn sneaky(ctx: *engine.Context) !void {
    try insertRaw(ctx, "from-a-query");
    try ctx.set("seen", .{ .integer = 0 });
}

fn query(name: []const u8, run: *const fn (*engine.Context) anyerror!void) engine.Command {
    return .{ .name = name, .result = &.{.{ .name = "seen", .type = .Int }}, .roles = &.{"writer"}, .kind = .query, .run = run };
}

fn command(name: []const u8, run: *const fn (*engine.Context) anyerror!void) engine.Command {
    return .{ .name = name, .result = &.{.{ .name = "seen", .type = .Int }}, .roles = &.{"writer"}, .run = run };
}

const module: engine.Module = .{ .id = "probe", .commands = &.{
    command("scoped", scoped),
    command("forge", forge),
    command("swallow", swallow),
    command("escape", escape),
    command("slow", slow),
    query("peek", peek),
    query("sneaky", sneaky),
} };

fn call(a: std.mem.Allocator, conn: *Connection, project: *const engine.Project, document: []const u8) !std.json.Value {
    var claims: std.json.ObjectMap = .empty;
    try claims.put(a, "x-hasura-user-id", .{ .string = "7" });
    const session: engine.Session = .{ .role = project.roles.getPtr("writer").?, .claims = .{ .signed = claims } };
    const request = try engine.planProjectMutation(a, project, document, session, null);
    var invocation: engine.Invocation = .{};
    const procedures = try invocation.bind(a, &project.commands, request.operations, session, engine.surface(&project.model, &project.types));
    const result = try pg_gql.executor.runMutationWith(a, conn, &request, &project.model, procedures);
    return result.value;
}

fn exec(conn: *Connection, sql: []const u8) !void {
    var result = try conn.query(sql, &.{});
    result.deinit();
}

fn count(conn: *Connection) !usize {
    var result = try conn.query("SELECT count(*) FROM command_probe", &.{});
    defer result.deinit();
    return std.fmt.parseInt(usize, result.rows[0].columns[0].?, 10);
}

test "commands: grants apply to their CRUD, and no failure leaves a write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const observer = try fixture.connect(std.testing.allocator);
    defer observer.close();
    try exec(observer, "DROP TABLE IF EXISTS command_probe");
    try exec(observer, "CREATE TABLE command_probe (command_probe_id serial PRIMARY KEY, owner_id int NOT NULL, note text NOT NULL)");
    defer exec(observer, "DROP TABLE command_probe") catch {};
    try exec(observer, "INSERT INTO command_probe (owner_id, note) VALUES (8, 'someone else')");

    const conn = try fixture.connect(std.testing.allocator);
    defer conn.close();
    const metadata = try pg_gql.schema.metadata.parse(a, metadata_json);
    const rows = try pg_gql.executor.introspectRowsWithScope(a, conn, true);
    var project = try engine.compileProject(a, .{ .rows = rows, .metadata = metadata }, null);
    try project.publishCommands(a, &.{module});

    const ok = try call(a, conn, &project, "mutation{mine: scoped{count: seen}}");
    try std.testing.expectEqual(@as(i64, 1), ok.object.get("operation_results").?.array.items[0].object.get("count").?.integer);
    try std.testing.expectEqual(@as(usize, 2), try count(observer));

    try std.testing.expectError(error.CommandFailed, call(a, conn, &project, "mutation{forge{seen}}"));
    // A later root failing also undoes an earlier command.
    try std.testing.expectError(error.CommandFailed, call(a, conn, &project, "mutation{a: scoped{seen} b: forge{seen}}"));
    try std.testing.expectError(error.ServerError, call(a, conn, &project, "mutation{swallow{seen}}"));
    try std.testing.expect(conn.isIdle());
    try std.testing.expectError(error.TransactionEscaped, call(a, conn, &project, "mutation{escape{seen}}"));
    try std.testing.expectEqual(@as(usize, 2), try count(observer));

    // The typed binding: a query cannot write, whatever its handler does.
    var claims: std.json.ObjectMap = .empty;
    try claims.put(a, "x-hasura-user-id", .{ .string = "7" });
    const session: engine.Session = .{ .role = project.roles.getPtr("writer").?, .claims = .{ .signed = claims } };
    var invocation: engine.Invocation = .{};
    var seen = try engine.call(std.testing.allocator, conn, &project, &invocation, "peek", .empty, session);
    defer seen.deinit();
    try std.testing.expectEqual(@as(i64, 2), seen.value.object.get("operation_results").?.array.items[0].object.get("seen").?.integer);
    try std.testing.expectError(error.ServerError, engine.call(std.testing.allocator, conn, &project, &invocation, "sneaky", .empty, session));
    try std.testing.expectError(error.UnknownOperation, engine.call(std.testing.allocator, conn, &project, &invocation, "missing", .empty, session));
    try std.testing.expect(conn.isIdle());
    try std.testing.expectEqual(@as(usize, 2), try count(observer));

    // With tenants, the typed binding needs a pinned session.
    project.model.requires_tenant = true;
    try std.testing.expectError(error.TenantRequired, engine.call(std.testing.allocator, conn, &project, &invocation, "peek", .empty, session));
    try std.testing.expectError(error.TenantRequired, engine.call(std.testing.allocator, conn, &project, &invocation, "peek", .empty, null));
    var pinned = session;
    pinned.tenant = .{ .id = "north", .epoch = 1, .valid_ms = 10_000 };
    var tenanted = try engine.call(std.testing.allocator, conn, &project, &invocation, "peek", .empty, pinned);
    tenanted.deinit();
    project.model.requires_tenant = false;

    conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 200;
    try std.testing.expectError(error.DeadlineExceeded, call(a, conn, &project, "mutation{slow{seen}}"));
    try std.testing.expectEqual(@as(usize, 2), try count(observer));
}
