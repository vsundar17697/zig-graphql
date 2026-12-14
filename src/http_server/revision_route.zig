//! `GET` and `POST /revision` on the management listener: what is active, how
//! far the database has moved from it, and activation of new metadata.
//! `GET /revision/<id>` returns the metadata of an activated revision, and
//! `GET /operations` lists the application's operations.
//! Activation names the revision it replaces, so two publishers cannot both win.

const std = @import("std");
const pg_gql = @import("pg_gql");
const routes = @import("routes.zig");
const admin_auth = @import("admin_auth.zig");
const Server = @import("server.zig").Server;

const Generation = pg_gql.engine.revision.Generation;
const Digest = pg_gql.engine.bundle.Digest;

pub const max_body = 1024 * 1024 + 4096;

/// How the database compares with what the active revision was compiled from.
/// `additive` changes the catalog but no role's view, rules or operation.
pub const Drift = enum { none, additive, breaking };

fn sameContracts(a: pg_gql.engine.bundle.Manifest, b: pg_gql.engine.bundle.Manifest) bool {
    if (a.roles.len != b.roles.len or a.operations.len != b.operations.len) return false;
    for (a.roles, b.roles) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, &x.sdl, &y.sdl) or
            !std.mem.eql(u8, &x.policy, &y.policy)) return false;
    }
    for (a.operations, b.operations) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, &x.contract, &y.contract)) return false;
    }
    return true;
}

/// Recompiles the active metadata against the database as it is now.
fn drift(server: *Server, io: std.Io, active: *Generation) Drift {
    const candidate = server.compiled(io, active.metadata, false) catch return .breaking;
    defer candidate.destroy();
    if (std.mem.eql(u8, &candidate.manifest.catalog, &active.manifest.catalog)) return .none;
    return if (sameContracts(candidate.manifest, active.manifest)) .additive else .breaking;
}

fn reply(request: *std.http.Server.Request, status: std.http.Status, value: anytype) !void {
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try std.json.Stringify.value(value, .{}, &out);
    return routes.respondJson(request, out.buffered(), status);
}

/// `GET /openapi[?role=r]`: the `/api/v1/` routes as that caller sees them.
fn openapi(server: *Server, io: std.Io, request: *std.http.Server.Request) !void {
    if (request.head.method != .GET) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "GET");
    const target = request.head.target;
    const role: ?[]const u8 = if (std.mem.eql(u8, target, "/openapi"))
        null
    else if (std.mem.startsWith(u8, target, "/openapi?role="))
        target["/openapi?role=".len..]
    else
        return routes.respondJson(request, "{\"error\":\"not found\"}", .not_found);
    const active = server.revisions.pin(io);
    defer server.revisions.unpin(io, active);
    var arena = std.heap.ArenaAllocator.init(server.allocator);
    defer arena.deinit();
    const named: ?[]const u8 = if (role) |name| if (std.mem.eql(u8, name, "admin")) null else name else null;
    const text = pg_gql.engine.openapi.text(arena.allocator(), &active.project, named) catch |err| switch (err) {
        error.UnknownRole => return routes.respondJson(request, "{\"error\":\"UnknownRole\"}", .not_found),
        else => return err,
    };
    return routes.respondJson(request, text, .ok);
}

fn operations(server: *Server, io: std.Io, request: *std.http.Server.Request) !void {
    if (request.head.method != .GET) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "GET");
    const active = server.revisions.pin(io);
    defer server.revisions.unpin(io, active);
    var arena = std.heap.ArenaAllocator.init(server.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Operation = struct {
        id: []const u8,
        module: []const u8,
        kind: []const u8,
        arguments: []const pg_gql.engine.commands.Field,
        result: []const []const u8,
        roles: []const []const u8,
        claims: []const []const u8,
        rest: ?struct { method: []const u8, path: []const u8, status: u10, location: []const u8, validator: bool },
    };
    const items = active.project.commands.items;
    const out = try a.alloc(Operation, items.len);
    for (items, out) |published, *operation| {
        const command = published.command;
        const result = try a.alloc([]const u8, command.result.len);
        for (command.result, result) |field, *name| name.* = field.name;
        operation.* = .{
            .id = command.name,
            .module = published.module,
            .kind = @tagName(command.kind),
            .arguments = command.arguments,
            .result = result,
            .roles = command.roles,
            .claims = command.claims,
            .rest = if (command.rest) |rest| .{ .method = @tagName(rest.method), .path = rest.path, .status = @backingInt(rest.status), .location = rest.location, .validator = rest.validator } else null,
        };
    }
    return routes.respondJson(request, try std.json.Stringify.valueAlloc(a, out, .{}), .ok);
}

pub fn handle(server: *Server, io: std.Io, request: *std.http.Server.Request) !void {
    routes.observed.route = .management;
    const method = request.head.method;
    var credentials: admin_auth.Credentials = .{};
    var browser = false;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        credentials.add(header);
        browser = browser or std.ascii.eqlIgnoreCase(header.name, "origin");
    }
    // Without a secret there is no one to authorize, so there is no route.
    const secret = server.context.admin_secret orelse return routes.respondJson(request, "{\"error\":\"not found\"}", .not_found);
    // No browser reaches this but the named console, whose origin was checked.
    if ((browser and server.console_origin.len == 0) or credentials.authorization != null or !credentials.authenticate(secret) or
        (credentials.role != null and !std.mem.eql(u8, credentials.role.?, "admin")))
        return routes.respondJson(request, "{\"error\":\"admin authentication required\"}", .unauthorized);

    if (std.mem.startsWith(u8, request.head.target, "/events")) return @import("event_route.zig").handle(server, io, request);
    if (std.mem.eql(u8, request.head.target, "/operations")) return operations(server, io, request);
    if (std.mem.startsWith(u8, request.head.target, "/openapi")) return openapi(server, io, request);
    if (request.head.target.len > "/revision".len) {
        if (method != .GET) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "GET");
        const id = request.head.target["/revision/".len..];
        // Exactly a digest, so it cannot name another file.
        const digest = id.len == @sizeOf(Digest) and for (id) |byte| {
            if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) break false;
        } else true;
        if (!digest or server.metadata_path.len == 0) return routes.respondJson(request, "{\"error\":\"not found\"}", .not_found);
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const path = try server.revisionPath(arena.allocator(), id);
        const metadata = std.Io.Dir.cwd().readFileAlloc(io, path, arena.allocator(), .limited(max_body)) catch
            return routes.respondJson(request, "{\"error\":\"not found\"}", .not_found);
        return routes.respondJson(request, metadata, .ok);
    }

    if (method == .GET) {
        const active = server.revisions.pin(io);
        defer server.revisions.unpin(io, active);
        const status = server.revisions.status(io);
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(try pg_gql.engine.openapi.text(arena.allocator(), &active.project, null), &sha, .{});
        return reply(request, .ok, .{ .revision = status.revision, .contract = active.manifest.contract, .openapi = std.fmt.bytesToHex(sha, .lower), .draining = status.draining, .drift = drift(server, io, active) });
    }
    if (method != .POST) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "GET, POST");

    const length = request.head.content_length orelse
        return routes.respondJson(request, "{\"error\":\"Content-Length required\"}", .length_required);
    if (length > max_body) return routes.respondJson(request, "{\"error\":\"request body too large\"}", .payload_too_large);
    var arena = std.heap.ArenaAllocator.init(server.allocator);
    defer arena.deinit();
    var read_buffer: [4096]u8 = undefined;
    const reader = request.readerExpectContinue(&read_buffer) catch
        return reply(request, .expectation_failed, .{ .@"error" = "ExpectationFailed" });
    const body = reader.readAlloc(arena.allocator(), @intCast(length)) catch
        return routes.respondJson(request, "{\"error\":\"failed to read request body\"}", .bad_request);
    const Body = struct { expected: []const u8, metadata: std.json.Value, allow_breaking: bool = false };
    const parsed = std.json.parseFromSliceLeaky(Body, arena.allocator(), body, .{}) catch |err| {
        // A declaration that says one thing twice is refused as it is elsewhere.
        if (err == error.DuplicateField) return reply(request, .bad_request, .{ .@"error" = @errorName(err) });
        return routes.respondJson(request, "{\"error\":\"expected {\\\"expected\\\":revision,\\\"metadata\\\":{}}\"}", .bad_request);
    };
    const metadata = try std.json.Stringify.valueAlloc(arena.allocator(), parsed.metadata, .{ .whitespace = .indent_1 });

    var broken: []const []const u8 = &.{};
    const revision = server.activateReviewed(io, parsed.expected, metadata, parsed.allow_breaking, arena.allocator(), &broken) catch |err| switch (err) {
        error.BreakingChange => return reply(request, .unprocessable_entity, .{ .@"error" = @errorName(err), .breaking = broken }),
        error.RevisionConflict, error.RevisionDraining, error.NotFileBacked => return reply(request, .conflict, .{
            .@"error" = @errorName(err),
            .revision = server.revisions.status(io).revision,
        }),
        // The candidate is at fault; what was active still is.
        else => {
            std.log.warn("rejected a candidate revision: {t}", .{err});
            return reply(request, .unprocessable_entity, .{ .@"error" = @errorName(err) });
        },
    };
    return reply(request, .ok, .{
        .revision = revision,
        .previous = parsed.expected[0..@min(parsed.expected.len, @sizeOf(Digest))],
        .draining = server.revisions.status(io).draining,
    });
}
