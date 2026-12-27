//! The operator's view of database events, on the management listener once
//! `revision_route` has authenticated the caller:
//! `GET /events`, `GET /events/<id>`, `POST /events/<id>/redeliver`,
//! `POST /events/invoke` and `POST /events/prune`.

const std = @import("std");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;
const store = engine.event_store;
const routes = @import("routes.zig");
const Server = @import("server.zig").Server;

const Allocator = std.mem.Allocator;

const max_body = 1024 * 1024;
const statement_ms = 30_000;

fn reply(a: Allocator, request: *std.http.Server.Request, status: std.http.Status, value: anytype) !void {
    return routes.respondJson(request, try std.json.Stringify.valueAlloc(a, value, .{}), status);
}

fn failed(a: Allocator, request: *std.http.Server.Request, status: std.http.Status, why: []const u8) !void {
    return reply(a, request, status, .{ .@"error" = why });
}

fn isId(value: []const u8) bool {
    if (value.len != 36) return false;
    for (value, 0..) |byte, at| {
        const dash = at == 8 or at == 13 or at == 18 or at == 23;
        if (if (dash) byte != '-' else !std.ascii.isHex(byte)) return false;
    }
    return true;
}

/// The body as `T`, or null once the refusal has been sent.
fn body(comptime T: type, a: Allocator, request: *std.http.Server.Request) !?T {
    const length = request.head.content_length orelse {
        try failed(a, request, .length_required, "Content-Length required");
        return null;
    };
    if (length > max_body) {
        try failed(a, request, .payload_too_large, "request body too large");
        return null;
    }
    var buffer: [4096]u8 = undefined;
    const reader = request.readerExpectContinue(&buffer) catch {
        try failed(a, request, .expectation_failed, "ExpectationFailed");
        return null;
    };
    const text = try reader.readAlloc(a, @intCast(length));
    return std.json.parseFromSliceLeaky(T, a, text, .{}) catch {
        try failed(a, request, .bad_request, "invalid request body");
        return null;
    };
}

pub fn handle(server: *Server, io: std.Io, request: *std.http.Server.Request) !void {
    var arena = std.heap.ArenaAllocator.init(server.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const generation = server.revisions.pin(io);
    defer server.revisions.unpin(io, generation);
    const subscriptions = generation.project.subscriptions;

    var declared_schemas: std.ArrayListUnmanaged([]const u8) = .empty;
    for (subscriptions) |subscription| {
        if (subscription.schema.len != 0) try declared_schemas.append(a, subscription.schema);
    }
    const holder: store.Served = .{
        .schemas = try std.json.Stringify.valueAlloc(a, declared_schemas.items, .{}),
        .tenant = if (server.has_tenancy) server.tenancy.tenant else null,
        .epoch = if (server.has_tenancy) server.tenancy.epoch else 0,
    };

    const target = request.head.target;
    const query = std.mem.indexOfScalar(u8, target, '?');
    const rest = target["/events".len .. query orelse target.len];
    const method = request.head.method;

    const Invocation = struct { trigger: []const u8, payload: std.json.Value, tenant: ?[]const u8 = null };
    const Pruning = struct {
        older_than_seconds: u64,
        status: []const []const u8 = &.{ "delivered", "error" },
        trigger: ?[]const u8 = null,
        tenant: ?[]const u8 = null,
        limit: u32 = 10_000,
    };
    const Action = union(enum) { list, find: []const u8, redeliver: []const u8, invoke: Invocation, prune: Pruning };

    // What the request asks for, settled before a connection is taken for it.
    const action: Action = if (rest.len == 0) blk: {
        if (method != .GET) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "GET");
        break :blk .list;
    } else if (std.mem.eql(u8, rest, "/invoke")) blk: {
        if (method != .POST) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "POST");
        break :blk .{ .invoke = try body(Invocation, a, request) orelse return };
    } else if (std.mem.eql(u8, rest, "/prune")) blk: {
        if (method != .POST) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "POST");
        const pruning = try body(Pruning, a, request) orelse return;
        for (pruning.status) |status| {
            for ([_][]const u8{ "pending", "delivered", "error" }) |known| {
                if (std.mem.eql(u8, status, known)) break;
            } else return failed(a, request, .bad_request, "status must be pending, delivered or error");
        }
        if (pruning.limit == 0 or pruning.limit > 100_000) return failed(a, request, .bad_request, "limit must be 1 to 100000");
        break :blk .{ .prune = pruning };
    } else blk: {
        const redeliver = std.mem.endsWith(u8, rest, "/redeliver");
        const id = rest[1 .. rest.len - if (redeliver) "/redeliver".len else 0];
        if (rest[0] != '/' or !isId(id)) return failed(a, request, .not_found, "not found");
        const wanted: std.http.Method = if (redeliver) .POST else .GET;
        if (method != wanted) return routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", @tagName(wanted));
        break :blk if (redeliver) .{ .redeliver = id } else .{ .find = id };
    };

    var filter: store.Filter = .{};
    if (action == .list) if (query) |at| {
        var pairs = std.mem.tokenizeScalar(u8, target[at + 1 ..], '&');
        while (pairs.next()) |pair| {
            const equals = std.mem.indexOfScalar(u8, pair, '=') orelse return failed(a, request, .bad_request, "invalid query");
            const name = pair[0..equals];
            const value = pair[equals + 1 ..];
            if (std.mem.eql(u8, name, "trigger")) filter.trigger = value else if (std.mem.eql(u8, name, "status")) filter.status = value else if (std.mem.eql(u8, name, "tenant")) filter.tenant = std.Uri.percentDecodeInPlace(try a.dupe(u8, value)) else if (std.mem.eql(u8, name, "limit")) {
                filter.limit = std.fmt.parseInt(u32, value, 10) catch 0;
                if (filter.limit == 0 or filter.limit > 500) return failed(a, request, .bad_request, "limit must be 1 to 500");
            } else return failed(a, request, .bad_request, "invalid query");
        }
    };

    const source: ?store.Source = if (action == .invoke) blk: {
        const found = for (subscriptions) |*subscription| {
            if (std.mem.eql(u8, subscription.declared.name, action.invoke.trigger)) break subscription;
        } else return failed(a, request, .not_found, "no such event trigger");
        if (!found.declared.manual) return failed(a, request, .bad_request, "the trigger is not declared manual");
        const shares = generation.project.model.collections.get(found.declared.table).?.tenant != null;
        if (shares != (action.invoke.tenant != null and action.invoke.tenant.?.len != 0))
            return failed(a, request, .bad_request, if (shares) "tenant must say whose the event is" else "the trigger's table is not shared by tenants");
        break :blk .{ .trigger = found.declared.name, .table = found.table, .relation = found.relation };
    } else null;

    var lease = try server.pool.acquire(io);
    defer lease.release(io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
    switch (action) {
        .list => return routes.respondJson(request, try store.list(a, lease.conn, holder, filter), .ok),
        .find => |id| {
            const found = try store.find(a, lease.conn, holder, id) orelse return failed(a, request, .not_found, "no such event");
            return routes.respondJson(request, found, .ok);
        },
        .redeliver => |id| {
            if (try store.redeliver(a, lease.conn, holder, id)) return reply(a, request, .ok, .{ .redelivering = true });
            if (try store.find(a, lease.conn, holder, id) == null) return failed(a, request, .not_found, "no such event");
            return failed(a, request, .conflict, "the event is being sent");
        },
        .invoke => |invocation| {
            const payload = try std.json.Stringify.valueAlloc(a, invocation.payload, .{});
            const id = try store.invoke(a, lease.conn, source.?, holder, invocation.tenant, payload) orelse
                return failed(a, request, .conflict, "the trigger's table is gone, or the tenant is not placed here");
            return reply(a, request, .ok, .{ .event_id = id });
        },
        .prune => |pruning| {
            const statuses = try std.json.Stringify.valueAlloc(a, pruning.status, .{});
            const removed = try store.prune(a, lease.conn, holder, .{
                .older_than_seconds = pruning.older_than_seconds,
                .statuses = statuses,
                .trigger = pruning.trigger,
                .tenant = pruning.tenant,
                .limit = pruning.limit,
            });
            return reply(a, request, .ok, .{ .removed = removed });
        },
    }
}
