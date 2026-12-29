//! `GET` and `POST /revision` on the management listener: what is active, how
//! far the database has moved from it, and activation of new metadata.
//! `GET /revision/<id>` returns the metadata of an activated revision, and
//! `GET /operations` lists the application's operations.
//! `POST /revision/check` says what an activation would do, and does nothing.
//! Activation names the revision it replaces, so two publishers cannot both win.

const std = @import("std");
const pg_gql = @import("pg_gql");
const routes = @import("routes.zig");
const admin_auth = @import("admin_auth.zig");
const operators = @import("operators.zig");
const Server = @import("server.zig").Server;
const edit = pg_gql.schema.edit;

const Generation = pg_gql.engine.revision.Generation;
const Digest = pg_gql.engine.bundle.Digest;

pub const max_body = pg_gql.schema.metadata.max_bytes + 4096;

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
    const candidate = server.compiled(io, active.metadata, false, .none) catch return .breaking;
    defer candidate.destroy();
    if (std.mem.eql(u8, &candidate.manifest.catalog, &active.manifest.catalog)) return .none;
    return if (sameContracts(candidate.manifest, active.manifest)) .additive else .breaking;
}

const Missing = struct { type: enum { table, column }, name: []const u8 };

/// What the active metadata names that the database no longer has, and why it
/// would not compile now.
fn inconsistencies(server: *Server, io: std.Io, request: *std.http.Server.Request) !void {
    if (request.head.method != .GET) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "GET");
    const active = server.revisions.pin(io);
    defer server.revisions.unpin(io, active);
    var arena = std.heap.ArenaAllocator.init(server.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: pg_gql.engine.Refusal = .{};
    const found: ?anyerror = if (server.compiled(io, active.metadata, false, .{ .arena = a, .into = &why })) |candidate| none: {
        candidate.destroy();
        break :none null;
    } else |err| err;
    const rows = try server.catalog(io, a, true, try server.configured(a, active.metadata, .none));
    var missing: std.ArrayListUnmanaged(Missing) = .empty;
    const model = &active.project.model;
    var collections = model.collections.iterator();
    while (collections.next()) |entry| {
        const collection = entry.value_ptr.*;
        if (collection.logical) continue;
        const table = try std.fmt.allocPrint(a, "{s}.{s}", .{ collection.db_schema, collection.db_table });
        for (rows.tables) |row| {
            if (std.mem.eql(u8, row.schema_name, collection.db_schema) and std.mem.eql(u8, row.table_name, collection.db_table)) break;
        } else {
            try missing.append(a, .{ .type = .table, .name = table });
            continue;
        }
        const object = model.object_types.get(collection.object_type) orelse continue;
        for (object.fields.keys(), object.fields.values()) |field, held| {
            // A function's, not the table's.
            if (held.computed) continue;
            const column = collection.dbColumn(field);
            for (rows.columns) |row| {
                if (std.mem.eql(u8, row.schema_name, collection.db_schema) and
                    std.mem.eql(u8, row.table_name, collection.db_table) and std.mem.eql(u8, row.column_name, column)) break;
            } else try missing.append(a, .{ .type = .column, .name = try std.fmt.allocPrint(a, "{s}.{s}", .{ table, column }) });
        }
    }
    return routes.respondJson(request, try std.json.Stringify.valueAlloc(a, .{
        .consistent = found == null and missing.items.len == 0,
        .@"error" = if (found) |err| @as(?[]const u8, @errorName(err)) else null,
        .message = if (why.message.len != 0) why.message else null,
        .path = if (why.message.len != 0) why.path else null,
        .missing = missing.items,
    }, .{}), .ok);
}

fn reply(request: *std.http.Server.Request, status: std.http.Status, value: anytype) !void {
    var buffer: [2048]u8 = undefined;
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
    const refused = "{\"error\":\"admin authentication required\"}";
    // No browser reaches this but a console whose origin was checked.
    const checked = server.console_origin.len != 0 or (server.console != null and routes.loopbackHost(request));
    if (browser and !checked) return routes.respondJson(request, refused, .unauthorized);
    var who = std.heap.ArenaAllocator.init(server.allocator);
    defer who.deinit();
    const a = who.allocator();
    const events = std.mem.startsWith(u8, request.head.target, "/events");
    var actor: []const u8 = "admin";
    if (credentials.authorization) |authorization| {
        const configured = server.context.operators orelse return routes.respondJson(request, refused, .unauthorized);
        if (credentials.secret != null or credentials.role != null or credentials.duplicate)
            return routes.respondJson(request, refused, .unauthorized);
        const found = try operators.identify(io, a, configured.*, authorization, std.Io.Clock.real.now(io).toSeconds()) orelse
            return routes.respondJson(request, "{\"error\":\"unknown operator\"}", .unauthorized);
        const needed: operators.Scope = if (method == .GET) .read else if (events) .operate else .deploy;
        if (!found.scopes.contains(needed)) {
            std.log.warn("operator refused actor={s} needs={t}", .{ found.name, needed });
            return routes.respondJson(request, "{\"error\":\"not permitted\"}", .forbidden);
        }
        actor = found.name;
    } else if (!credentials.authenticate(secret) or (credentials.role != null and !std.mem.eql(u8, credentials.role.?, "admin")))
        return routes.respondJson(request, refused, .unauthorized);

    const scope = if (server.has_tenancy) server.tenancy.schema else "";
    if (std.mem.eql(u8, request.head.target, "/audit")) {
        if (method != .GET) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "GET");
        var lease = try server.pool.acquire(io);
        defer lease.release(io);
        return routes.respondJson(request, try operators.latest(a, lease.conn, scope, 200), .ok);
    }
    if (std.mem.eql(u8, request.head.target, "/explain")) {
        // Reading what a role is held to is the administrator's alone.
        if (!std.mem.eql(u8, actor, "admin")) return routes.respondJson(request, "{\"error\":\"not permitted\"}", .forbidden);
        return @import("explain_route.zig").handle(server, io, request);
    }
    if (method == .GET) return dispatch(server, io, request);
    // Recorded before it is done, and not done where it cannot be recorded.
    const entry = record(server, io, a, scope, actor, @tagName(method), request.head.target) catch |err| {
        std.log.err("management change refused: it cannot be recorded ({t}). Run `pg-gql setup`; the database role needs: " ++
            "GRANT SELECT, INSERT, UPDATE ON pggql_control.admin_audit", .{err});
        return routes.respondJson(request, "{\"error\":\"the change cannot be recorded\"}", .service_unavailable);
    };
    // The status is what was answered, whatever the handler returns.
    defer {
        conclude(server, io, entry, routes.observed.status);
    }
    return dispatch(server, io, request);
}

fn record(server: *Server, io: std.Io, a: std.mem.Allocator, scope: []const u8, actor: []const u8, method: []const u8, path: []const u8) ![]const u8 {
    var lease = try server.pool.acquire(io);
    defer lease.release(io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 2000;
    return operators.begin(a, lease.conn, scope, if (server.has_tenancy) server.tenancy.tenant else "", actor, method, path) catch |err| {
        lease.markBrokenUnless(err);
        return err;
    };
}

/// A change made and not marked so stays in the record as unfinished.
fn conclude(server: *Server, io: std.Io, entry: []const u8, status: u16) void {
    var lease = server.pool.acquire(io) catch return;
    defer lease.release(io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 2000;
    operators.finish(lease.conn, entry, status) catch |err| {
        lease.markBrokenUnless(err);
        std.log.warn("management change {s} ended {d}, not recorded: {t}", .{ entry, status, err });
    };
}

/// The metadata of an activated revision, if there is one so named.
fn kept(server: *Server, io: std.Io, arena: std.mem.Allocator, id: []const u8) !?[]const u8 {
    // Exactly a digest, so it cannot name another file.
    if (id.len != @sizeOf(Digest) or server.metadata_path.len == 0) return null;
    for (id) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return null;
    return std.Io.Dir.cwd().readFileAlloc(io, try server.revisionPath(arena, id), arena, .limited(max_body)) catch null;
}

/// What activating `metadata` in place of `expected` would come to.
fn check(server: *Server, io: std.Io, arena: std.mem.Allocator, request: *std.http.Server.Request, expected: []const u8, metadata: []const u8) !void {
    const active = server.revisions.pin(io);
    defer server.revisions.unpin(io, active);
    if (!std.mem.eql(u8, &active.manifest.bundle, expected))
        return reply(request, .conflict, .{ .@"error" = "RevisionConflict", .revision = active.manifest.bundle });
    var why: pg_gql.engine.Refusal = .{};
    const candidate = server.compile(io, metadata, .{ .arena = arena, .into = &why }) catch |err|
        return routes.respondJson(request, try rejected(arena, err, why), .unprocessable_entity);
    defer candidate.destroy();
    const openapi_of = pg_gql.engine.openapi;
    return routes.respondJson(request, try std.json.Stringify.valueAlloc(arena, .{
        .revision = candidate.manifest.bundle,
        .previous = active.manifest.bundle,
        .roles = try pg_gql.engine.bundle.changedRoles(arena, &active.manifest, &candidate.manifest),
        .breaking = try openapi_of.breaking(
            arena,
            try openapi_of.document(arena, &active.project, null),
            try openapi_of.document(arena, &candidate.project, null),
            try openapi_of.date(arena, std.Io.Clock.real.now(io).toSeconds()),
        ),
    }, .{}), .ok);
}

fn rejected(arena: std.mem.Allocator, err: anyerror, why: pg_gql.engine.Refusal) std.mem.Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, pg_gql.engine.Rejected{ .err = err, .why = why }, .{});
}

fn dispatch(server: *Server, io: std.Io, request: *std.http.Server.Request) !void {
    const method = request.head.method;
    if (std.mem.startsWith(u8, request.head.target, "/events")) return @import("event_route.zig").handle(server, io, request);
    if (std.mem.eql(u8, request.head.target, "/operations")) return operations(server, io, request);
    if (std.mem.eql(u8, request.head.target, "/inconsistencies")) return inconsistencies(server, io, request);
    if (std.mem.startsWith(u8, request.head.target, "/openapi")) return openapi(server, io, request);
    const checks = std.mem.eql(u8, request.head.target, "/revision/check");
    if (request.head.target.len > "/revision".len and !checks) {
        if (method != .GET) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "GET");
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        const metadata = try kept(server, io, arena.allocator(), request.head.target["/revision/".len..]) orelse
            return routes.respondJson(request, "{\"error\":\"not found\"}", .not_found);
        return routes.respondJson(request, metadata, .ok);
    }

    if (method == .GET and !checks) {
        const active = server.revisions.pin(io);
        defer server.revisions.unpin(io, active);
        const status = server.revisions.status(io);
        var arena = std.heap.ArenaAllocator.init(server.allocator);
        defer arena.deinit();
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(try pg_gql.engine.openapi.text(arena.allocator(), &active.project, null), &sha, .{});
        return reply(request, .ok, .{ .release = pg_gql.version, .revision = status.revision, .contract = active.manifest.contract, .openapi = std.fmt.bytesToHex(sha, .lower), .draining = status.draining, .drift = drift(server, io, active) });
    }
    if (method != .POST) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", if (checks) "POST" else "GET, POST");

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
    const Body = struct { expected: []const u8, metadata: ?std.json.Value = null, changes: ?[]const edit.Change = null, allow_breaking: bool = false };
    const parsed = std.json.parseFromSliceLeaky(Body, arena.allocator(), body, .{}) catch |err| {
        // A declaration that says one thing twice is refused as it is elsewhere.
        if (err == error.DuplicateField) return reply(request, .bad_request, .{ .@"error" = @errorName(err) });
        return routes.respondJson(request, "{\"error\":\"expected {\\\"expected\\\":revision} with \\\"metadata\\\":{} or \\\"changes\\\":[]\"}", .bad_request);
    };
    if (parsed.metadata != null and parsed.changes != null)
        return routes.respondJson(request, "{\"error\":\"metadata or changes, not both\"}", .bad_request);
    // Naming none reloads what is active against the database as it is now.
    const metadata = if (parsed.metadata) |given|
        try std.json.Stringify.valueAlloc(arena.allocator(), given, .{ .whitespace = .indent_1 })
    else if (parsed.changes) |changes| changed: {
        // Made to the revision named, so that repeating them finds them made.
        const text = try kept(server, io, arena.allocator(), parsed.expected) orelse
            return reply(request, .conflict, .{ .@"error" = "RevisionConflict", .revision = server.revisions.status(io).revision });
        const document = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{ .parse_numbers = false });
        var failed: usize = 0;
        const edited = edit.apply(arena.allocator(), document, changes, &failed) catch |err| {
            if (err == error.OutOfMemory) return err;
            return reply(request, .unprocessable_entity, .{ .@"error" = @errorName(err), .change = failed });
        };
        break :changed try std.json.Stringify.valueAlloc(arena.allocator(), edited, .{ .whitespace = .indent_1 });
    } else reload: {
        const active = server.revisions.pin(io);
        defer server.revisions.unpin(io, active);
        break :reload try arena.allocator().dupe(u8, active.metadata orelse
            return reply(request, .conflict, .{ .@"error" = "NotFileBacked" }));
    };

    if (checks) return check(server, io, arena.allocator(), request, parsed.expected, metadata);
    var broken: []const []const u8 = &.{};
    var why: pg_gql.engine.Refusal = .{};
    const revision = server.activateReviewed(io, parsed.expected, metadata, parsed.allow_breaking, .{ .arena = arena.allocator(), .into = &why }, &broken) catch |err| switch (err) {
        error.BreakingChange => return routes.respondJson(request, try std.json.Stringify.valueAlloc(arena.allocator(), .{
            .@"error" = @errorName(err),
            .breaking = broken,
        }, .{}), .unprocessable_entity),
        error.RevisionConflict, error.RevisionDraining, error.NotFileBacked => return reply(request, .conflict, .{
            .@"error" = @errorName(err),
            .revision = server.revisions.status(io).revision,
        }),
        // The candidate is at fault; what was active still is.
        else => {
            std.log.warn("rejected a candidate revision: {f}", .{pg_gql.engine.Rejected{ .err = err, .why = why }});
            return routes.respondJson(request, try rejected(arena.allocator(), err, why), .unprocessable_entity);
        },
    };
    return reply(request, .ok, .{
        .revision = revision,
        .previous = parsed.expected[0..@min(parsed.expected.len, @sizeOf(Digest))],
        .draining = server.revisions.status(io).draining,
    });
}
