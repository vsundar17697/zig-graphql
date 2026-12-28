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
    var writer: std.Io.Writer = .fixed(&buffer);
    try write(&writer, status, code, null, null);
    return send(request, status, writer.buffered(), hintOf(status));
}

/// With why, in words a caller may read, beside the stable code.
pub fn explained(a: std.mem.Allocator, request: *std.http.Server.Request, status: std.http.Status, code: []const u8, detail: []const u8, extensions: ?std.json.Value) !void {
    var out: std.Io.Writer.Allocating = .init(a);
    try write(&out.writer, status, code, detail, extensions);
    return send(request, status, out.written(), hintOf(status));
}

/// A GraphQL code as a problem document has it.
pub fn codeOf(a: std.mem.Allocator, code: []const u8) std.mem.Allocator.Error![]const u8 {
    const out = try a.dupe(u8, code);
    std.mem.replaceScalar(u8, out, '-', '_');
    return out;
}

/// A body that could not be read.
pub fn unread(a: std.mem.Allocator, request: *std.http.Server.Request, fault: routes.Unread) !void {
    const why = routes.unread(fault);
    return explained(a, request, why.status, try codeOf(a, why.code), why.message, null);
}

pub fn notAllowed(request: *std.http.Server.Request, allow: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write(&writer, .method_not_allowed, "method_not_allowed", null, null);
    return send(request, .method_not_allowed, writer.buffered(), .{ .name = "allow", .value = allow });
}

/// What a client needs to act on the status, where it is known.
fn hintOf(status: std.http.Status) ?std.http.Header {
    return switch (status) {
        .unauthorized => .{ .name = "www-authenticate", .value = "Bearer" },
        .service_unavailable => .{ .name = "retry-after", .value = "1" },
        else => null,
    };
}

fn write(writer: *std.Io.Writer, status: std.http.Status, code: []const u8, detail: ?[]const u8, extensions: ?std.json.Value) !void {
    try std.json.Stringify.value(.{
        .type = "about:blank",
        .title = status.phrase() orelse "Error",
        .status = @backingInt(status),
        .code = code,
        .detail = detail,
        .extensions = extensions,
        .requestId = pg_gql.pg_wire.trace.id(),
    }, .{ .emit_null_optional_fields = false }, writer);
}

fn send(request: *std.http.Server.Request, status: std.http.Status, body: []const u8, hint: ?std.http.Header) !void {
    var headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "application/problem+json" },
        .{ .name = "cache-control", .value = "no-store" },
        undefined,
    };
    if (hint) |header| headers[2] = header;
    return routes.respond(request, body, .{
        .status = status,
        .extra_headers = headers[0..if (hint == null) 2 else 3],
    });
}

/// Whether a JSON answer is acceptable. No `Accept` accepts anything; an entry
/// with `q=0` refuses its type.
fn acceptsJson(request: *const std.http.Server.Request) bool {
    var headers = request.iterateHeaders();
    var named = false;
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "accept")) continue;
        named = true;
        var entries = std.mem.splitScalar(u8, header.value, ',');
        while (entries.next()) |entry| {
            var parts = std.mem.splitScalar(u8, entry, ';');
            const media = std.mem.trim(u8, parts.first(), " \t");
            const refused = while (parts.next()) |part| {
                const value = std.mem.trim(u8, part, " \t");
                if (std.mem.startsWith(u8, value, "q=0") and std.mem.indexOfAny(u8, value[3..], "123456789") == null) break true;
            } else false;
            if (refused) continue;
            for ([_][]const u8{ "application/json", "application/*", "*/*" }) |json| {
                if (std.ascii.eqlIgnoreCase(media, json)) return true;
            }
        }
    }
    return !named;
}

/// A header's values as one list, copied while the headers are readable.
fn joined(a: std.mem.Allocator, request: *const std.http.Server.Request, name: []const u8) !?[]const u8 {
    var found: ?[]const u8 = null;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, name)) continue;
        found = if (found) |earlier| try std.fmt.allocPrint(a, "{s},{s}", .{ earlier, header.value }) else try a.dupe(u8, header.value);
    }
    return found;
}

/// The text one path segment or query value stands for.
fn decoded(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    const text = std.Uri.percentDecodeInPlace(try a.dupe(u8, raw));
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidParameter;
    return text;
}

/// Adds `name`, converted to the type the command declares for it. A name may
/// come from one place only.
fn put(a: std.mem.Allocator, command: *const engine.Command, arguments: *std.json.ObjectMap, name: []const u8, text: []const u8) !void {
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

/// The arguments the target itself carries: path segments, then `name=value`
/// pairs on a GET.
fn targetArguments(a: std.mem.Allocator, command: *const engine.Command, target: []const u8, with_query: bool) !std.json.ObjectMap {
    var arguments: std.json.ObjectMap = .empty;
    const start = std.mem.indexOfScalar(u8, target, '?');
    var expected = std.mem.splitScalar(u8, command.rest.?.path, '/');
    var given = std.mem.splitScalar(u8, target[0 .. start orelse target.len], '/');
    while (expected.next()) |segment| {
        const actual = given.next().?;
        const name = engine.commands.parameter(segment) orelse continue;
        const text = try decoded(a, actual);
        // An encoded separator would name a different resource to a proxy.
        if (std.mem.indexOfScalar(u8, text, '/') != null) return error.InvalidParameter;
        try put(a, command, &arguments, name, text);
    }
    const query = start orelse return arguments;
    if (!with_query) return error.InvalidParameter;
    var pairs = std.mem.splitScalar(u8, target[query + 1 ..], '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidParameter;
        const raw = try a.dupe(u8, pair[equals + 1 ..]);
        std.mem.replaceScalar(u8, raw, '+', ' ');
        try put(a, command, &arguments, pair[0..equals], try decoded(a, raw));
    }
    return arguments;
}

/// `rest.location` filled from the result, percent-encoded.
fn location(a: std.mem.Allocator, template: []const u8, result: std.json.Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var segments = std.mem.splitScalar(u8, template, '/');
    var first = true;
    while (segments.next()) |segment| {
        if (!first) try out.writer.writeByte('/');
        first = false;
        const name = engine.commands.parameter(segment) orelse {
            try out.writer.writeAll(segment);
            continue;
        };
        const value = result.object.get(name) orelse return error.MissingLocationField;
        const text = switch (value) {
            .string => |string| string,
            .integer => |integer| try std.fmt.allocPrint(a, "{d}", .{integer}),
            .bool => |boolean| if (boolean) "true" else "false",
            else => return error.MissingLocationField,
        };
        for (text) |byte| {
            if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "-._~", byte) != null) {
                try out.writer.writeByte(byte);
            } else try out.writer.print("%{X:0>2}", .{byte});
        }
    }
    return out.written();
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
    if (session) |scoped| switch (@import("rate.zig").take(io, ctx, scoped)) {
        .admitted => {},
        .limited => return problem(request, .too_many_requests, "rate_limit_exceeded"),
        .unavailable => return problem(request, .service_unavailable, "rate_limit_unavailable"),
    };

    if (command.kind == .command) {
        routes.observed.write = true;
        // A lost response must be safe to ask about again.
        if (routes.invalid_key) return problem(request, .bad_request, "invalid_idempotency_key");
        // PUT and DELETE are repeatable by their meaning; a POST needs telling.
        if (request.head.method == .POST and routes.idempotency_key == null)
            return problem(request, .bad_request, "idempotency_key_required");
    }
    // Checked before anything runs: an answer nobody can read must not commit.
    if (!acceptsJson(request)) return problem(request, .not_acceptable, "not_acceptable");
    const rest = command.rest.?;
    const method = request.head.method;
    const reads = method == .GET or method == .HEAD;
    var arguments = targetArguments(a, command, request.head.target, reads) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return problem(request, .bad_request, "invalid_parameters"),
    };
    // Replacing or removing needs the version the caller read.
    const if_match = if (method == .PUT or method == .DELETE)
        try joined(a, request, "if-match") orelse return problem(request, .precondition_required, "precondition_required")
    else
        null;
    const if_none_match = if (rest.validator and reads) try joined(a, request, "if-none-match") else null;
    // A DELETE usually has nothing to say beyond its path.
    const bare = method == .DELETE and request.head.transfer_encoding == .none and (request.head.content_length orelse 0) == 0;
    if (!reads and !bare) {
        if (!graphql_route.hasJsonContentType(request)) return problem(request, .unsupported_media_type, "unsupported_media_type");
        const parsed = routes.parseJsonBody(a, request, ctx.max_request_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |fault| return unread(a, request, fault),
        };
        if (parsed.value != .object) return problem(request, .bad_request, "invalid_body");
        var fields = parsed.value.object.iterator();
        while (fields.next()) |field| {
            const entry = try arguments.getOrPut(a, field.key_ptr.*);
            // The path already said it.
            if (entry.found_existing) return problem(request, .unprocessable_entity, "invalid_arguments");
            entry.value_ptr.* = field.value_ptr.*;
        }
    }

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

    var invocation: engine.Invocation = .{ .if_match = if_match };
    if (command.kind == .command) if (routes.idempotency_key) |key| {
        invocation.idempotency = .{ .key = key, .seconds = ctx.receipt_seconds };
    };
    var result = engine.run(a, lease.conn, &ctx.commands, &invocation, published, operation, session, engine.surface(ctx.schema_model, ctx.type_system)) catch |err| {
        lease.markBrokenUnless(err);
        // Missing and hidden rows answer alike: the handler says neither.
        if (invocation.rejection) |code| return problem(request, if (std.mem.eql(u8, code, "not_found"))
            .not_found
        else if (std.mem.eql(u8, code, "precondition_failed"))
            .precondition_failed
        else
            .conflict, code);
        std.log.warn("rest operation failed trace={s}: {t}", .{ pg_gql.pg_wire.trace.id(), err });
        return switch (err) {
            error.CommitUnknown => problem(request, .internal_server_error, "commit_unknown"),
            error.DeadlineExceeded => problem(request, .service_unavailable, "deadline_exceeded"),
            error.StalePlacement => problem(request, .service_unavailable, "tenant_unavailable"),
            else => problem(request, .internal_server_error, "operation_failed"),
        };
    };
    defer result.deinit();
    // Not held while a slow client reads.
    lease.release(io);

    const value = result.value.object.get("operation_results").?.array.items[0];
    var headers = [_]std.http.Header{
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "location", .value = "" },
    };
    const empty = rest.status == .no_content;
    var count: usize = if (empty) 1 else 2;
    if (rest.location.len != 0) {
        headers[2].value = try location(a, rest.location, value);
        count = 3;
    }
    const text = if (empty) "" else try std.json.Stringify.valueAlloc(a, value, .{});
    if (rest.validator and reads) {
        // Authorized and read again just now, so a match reveals nothing new.
        const tag = try engine.commands.etag(a, text);
        const cached = [_]std.http.Header{
            // Never a shared cache's to keep, and to be asked about each time.
            .{ .name = "cache-control", .value = "private, no-cache" },
            .{ .name = "etag", .value = tag },
            .{ .name = "vary", .value = "Accept, Authorization, X-Hasura-Admin-Secret, X-Hasura-Role, X-Hasura-User-Id, X-Hasura-Tenant-Id" },
            .{ .name = "content-type", .value = "application/json" },
        };
        if (if_none_match) |list| if (engine.commands.tagListed(list, tag, true)) {
            // A 304 describes the copy the caller holds: its length, no body.
            request.head.method = .HEAD;
            return routes.respond(request, text, .{ .status = .not_modified, .extra_headers = cached[0..3] });
        };
        return routes.respond(request, text, .{ .status = rest.status, .extra_headers = &cached });
    }
    return routes.respond(request, text, .{ .status = rest.status, .extra_headers = headers[0..count] });
}
