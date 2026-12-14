//! REST bindings of registered operations: the same authorization, planner,
//! transaction and limits as their GraphQL fields, with HTTP status codes and
//! `application/problem+json` errors.

const std = @import("std");
const pg_gql = @import("pg_gql");
const routes = @import("routes.zig");
const graphql_route = @import("graphql_route.zig");
const session_headers = @import("session_headers.zig");

const engine = pg_gql.engine;
const ServerContext = graphql_route.ServerContext;

pub fn problem(request: *std.http.Server.Request, status: std.http.Status, code: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(.{
        .type = "about:blank",
        .title = status.phrase() orelse "Error",
        .status = @backingInt(status),
        .code = code,
        .requestId = pg_gql.pg_wire.trace.id(),
    }, .{}, &writer);
    return routes.respond(request, writer.buffered(), .{
        .status = status,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/problem+json" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

/// `name=value` pairs, converted to the type each parameter declares.
fn queryArguments(a: std.mem.Allocator, command: *const engine.Command, target: []const u8) !std.json.ObjectMap {
    var arguments: std.json.ObjectMap = .empty;
    const start = std.mem.indexOfScalar(u8, target, '?') orelse return arguments;
    var pairs = std.mem.splitScalar(u8, target[start + 1 ..], '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidParameter;
        const name = pair[0..equals];
        const raw = try a.dupe(u8, pair[equals + 1 ..]);
        std.mem.replaceScalar(u8, raw, '+', ' ');
        const text = std.Uri.percentDecodeInPlace(raw);
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidParameter;
        const declared = for (command.arguments) |argument| {
            if (std.mem.eql(u8, argument.name, name)) break argument;
        } else return error.InvalidParameter;
        const value: std.json.Value = switch (declared.type) {
            .String => .{ .string = text },
            .Int => .{ .integer = try std.fmt.parseInt(i32, text, 10) },
            .Boolean => if (std.mem.eql(u8, text, "true"))
                .{ .bool = true }
            else if (std.mem.eql(u8, text, "false"))
                .{ .bool = false }
            else
                return error.InvalidParameter,
        };
        const entry = try arguments.getOrPut(a, declared.name);
        if (entry.found_existing) return error.InvalidParameter;
        entry.value_ptr.* = value;
    }
    return arguments;
}

pub fn handle(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: *std.http.Server.Request,
    ctx: *const ServerContext,
    published: *const engine.commands.Published,
    access: ?graphql_route.Access,
) !void {
    const deadline = pg_gql.pg_wire.monotonicMs() + graphql_route.requestTimeout(ctx, access);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const command = published.command;

    const session: ?engine.Session = if (access) |scoped| .{
        .role = scoped.role,
        .tenant = scoped.tenant,
        .claims = if (scoped.signed_claims) |claims|
            .{ .signed = claims }
        else
            .{ .headers = session_headers.collectHeaders(a, request, scoped.role) catch
                return problem(request, .bad_request, "invalid_session_headers") },
    } else null;
    if (session) |scoped| if (!scoped.role.controls.admit(pg_gql.pg_wire.monotonicMs()))
        return problem(request, .too_many_requests, "rate_limit_exceeded");

    if (command.kind == .command) {
        routes.observed.write = true;
        // A lost response must be safe to ask about again.
        if (routes.invalid_key) return problem(request, .bad_request, "invalid_idempotency_key");
        if (request.head.method == .POST and routes.idempotency_key == null)
            return problem(request, .bad_request, "idempotency_key_required");
    }
    const status = command.rest.?.status;
    const arguments = if (request.head.method == .GET)
        queryArguments(a, command, request.head.target) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return problem(request, .bad_request, "invalid_parameters"),
        }
    else blk: {
        if (!graphql_route.hasJsonContentType(request)) return problem(request, .unsupported_media_type, "unsupported_media_type");
        const parsed = try routes.readJsonBody(a, request) orelse return;
        if (parsed.value != .object) return problem(request, .bad_request, "invalid_body");
        break :blk parsed.value.object;
    };

    const operation = engine.planCall(a, published, arguments, session) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.CommandDenied => return problem(request, .forbidden, "forbidden"),
        else => return problem(request, .unprocessable_entity, "invalid_arguments"),
    };

    var lease = ctx.pool.acquire(io) catch |err| {
        std.log.warn("rest request could not get a connection trace={s}: {t}", .{ pg_gql.pg_wire.trace.id(), err });
        return problem(request, .service_unavailable, "unavailable");
    };
    defer lease.release(io);
    lease.conn.deadline_ms = deadline;

    var invocation: engine.Invocation = .{};
    if (command.kind == .command) if (routes.idempotency_key) |key| {
        invocation.idempotency = .{ .key = key, .seconds = ctx.receipt_seconds };
    };
    var result = engine.run(a, lease.conn, &ctx.commands, &invocation, published, operation, session, engine.surface(ctx.schema_model, ctx.type_system)) catch |err| {
        lease.markBrokenUnless(err);
        if (invocation.rejection) |code| return problem(request, .conflict, code);
        std.log.warn("rest operation failed trace={s}: {t}", .{ pg_gql.pg_wire.trace.id(), err });
        return switch (err) {
            error.CommitUnknown => problem(request, .internal_server_error, "commit_unknown"),
            error.DeadlineExceeded => problem(request, .service_unavailable, "deadline_exceeded"),
            else => problem(request, .internal_server_error, "operation_failed"),
        };
    };
    defer result.deinit();

    const text = try std.json.Stringify.valueAlloc(a, result.value.object.get("operation_results").?.array.items[0], .{});
    return routes.respond(request, text, .{
        .status = status,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}
