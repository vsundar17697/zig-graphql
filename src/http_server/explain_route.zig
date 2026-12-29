//! `POST /explain` on the management listener: the statement each root of a
//! GraphQL query becomes for a caller, and how Postgres would run it. Nothing
//! is run. It shows the rules a role is held to, so it is the administrator's.

const std = @import("std");
const pg_gql = @import("pg_gql");
const routes = @import("routes.zig");
const Server = @import("server.zig").Server;
const engine = pg_gql.engine;

const Body = struct {
    query: []const u8,
    variables: ?std.json.Value = null,
    operationName: ?[]const u8 = null,
    /// Session variables as a token carries them. Without a role, the
    /// administrator's view.
    session: ?std.json.Value = null,
    /// Who the caller is, where tenants are resolved from that.
    subject: ?[]const u8 = null,
    /// Needed beside `subject` where tokens come from several issuers.
    issuer: ?[]const u8 = null,
};

pub fn handle(server: *Server, io: std.Io, request: *std.http.Server.Request) !void {
    if (request.head.method != .POST) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "POST");
    var arena = std.heap.ArenaAllocator.init(server.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try routes.readJsonBody(a, request, server.context.max_request_bytes) orelse return;
    const body = std.json.parseFromValueLeaky(Body, a, parsed.value, .{}) catch
        return routes.respondJson(request, "{\"error\":\"expected {\\\"query\\\":...,\\\"session\\\":{}}\"}", .bad_request);
    const active = server.revisions.pin(io);
    defer server.revisions.unpin(io, active);
    var session: ?engine.Session = null;
    var why: engine.Refusal = .{};
    const answer = explain(server, io, a, &active.project, body, &session, &why) catch |err| {
        if (why.message.len == 0) why = try engine.refusalOf(a, err, session);
        return routes.respondJson(request, try std.json.Stringify.valueAlloc(a, .{ .@"error" = try std.fmt.allocPrint(a, "{f}", .{why}) }, .{}), .unprocessable_entity);
    };
    return routes.respondJson(request, answer, .ok);
}

fn explain(server: *Server, io: std.Io, a: std.mem.Allocator, project: *const engine.Project, body: Body, caller: *?engine.Session, why: *engine.Refusal) ![]const u8 {
    caller.* = if (body.session) |given| session: {
        if (given != .object) return error.InvalidSession;
        const named = given.object.get("x-hasura-role") orelse return error.RoleRequired;
        if (named != .string) return error.InvalidSession;
        const role = project.roles.getPtr(named.string) orelse return error.UnknownRole;
        const claimed: engine.Session = .{ .role = role, .claims = .{ .signed = given.object } };
        if (!server.has_tenancy) break :session claimed;
        const providers = server.context.jwt;
        if (providers.len == 0) return error.TenantRequired;
        const issuer = body.issuer orelse if (providers.len == 1) providers[0].token.issuer else return error.IssuerRequired;
        break :session try engine.pin(a, &server.tenancy, .{ .issuer = issuer, .subject = body.subject orelse "" }, claimed);
    } else null;
    const session = caller.*;
    const types = if (session) |bound| &bound.role.type_system else &project.types;
    const document = try pg_gql.graphql_parser.read(.{ .arena = a, .into = why }, body.query);
    const resolved = try pg_gql.graphql_schema.prepare(a, &document, body.operationName, body.variables, types, why);
    if (resolved.operation_type != .query) return error.ExpectedOneQueryRoot;

    const Statement = struct { field: []const u8, sql: []const u8, plan: std.json.Value };
    const statements = try a.alloc(Statement, resolved.root_fields.len);
    var lease = try server.pool.acquire(io);
    defer lease.release(io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + server.context.request_timeout_ms;
    for (resolved.root_fields, statements) |field, *statement| {
        const query = try engine.planRead(a, &project.model, .query, field, session);
        const found = pg_gql.executor.explain(a, lease.conn, &query, &project.model) catch |err| {
            lease.markBrokenUnless(err);
            return err;
        };
        statement.* = .{
            .field = field.responseKey(),
            .sql = found.sql,
            .plan = try std.json.parseFromSliceLeaky(std.json.Value, a, found.plan, .{}),
        };
    }
    return std.json.Stringify.valueAlloc(a, .{ .statements = statements }, .{});
}
