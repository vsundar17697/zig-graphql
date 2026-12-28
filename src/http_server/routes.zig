const std = @import("std");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;
const ndc_request = @import("ndc_request.zig");
const schema_json = @import("schema_json.zig");
const graphql_route = @import("graphql_route.zig");
const rest_route = @import("rest_route.zig");
const telemetry = @import("telemetry.zig");
const admin_auth = @import("admin_auth.zig");
const auth_hook = @import("auth_hook.zig");
const jwt = @import("jwt_session.zig");
const startup_policy = @import("startup_policy.zig");

pub const ServerContext = graphql_route.ServerContext;
pub const Route = graphql_route.Route;
pub const RouteContext = graphql_route.RouteContext;

/// Paths the engine answers, or keeps for the APIs it will.
const Legacy = struct { path: []const u8, answer: []const u8 };

fn legacyCall(comptime path: []const u8, comptime use: []const u8) Legacy {
    return .{ .path = path, .answer = "{\"error\":\"not supported\",\"use\":\"" ++ use ++ "\"}" };
}

const legacy_calls = [_]Legacy{
    legacyCall("/v1/metadata", "GET /revision/<id> exports the metadata and POST /revision changes parts of it or replaces it, on the management listener"),
    legacyCall("/v1/query", "schema changes are migrations (pg-gql migrate); data goes through /v1/graphql"),
    legacyCall("/v2/query", "schema changes are migrations (pg-gql migrate); data goes through /v1/graphql"),
    legacyCall("/v1/graphql/explain", "POST /explain on the management listener"),
    legacyCall("/v1/version", "GET /capabilities on the management listener"),
    legacyCall("/v1alpha1/config", "GET /capabilities on the management listener"),
};

const reserved = [_][]const u8{ "/graphql", "/healthz", "/readyz", "/metrics", "/capabilities", "/schema", "/query", "/mutation", "/explain", "/revision", "/operations", "/openapi" };
const reserved_prefixes = [_][]const u8{ "/v1", "/v2", "/api/v1", "/api/rest" };

pub fn checkRoutes(declared: []const Route) error{ ReservedRoute, DuplicateRoute, InvalidRoute }!void {
    for (declared, 0..) |route, index| {
        if (route.path.len < 2 or route.path[0] != '/' or std.mem.indexOfAny(u8, route.path, "?# ") != null) return error.InvalidRoute;
        for (reserved) |path| if (std.ascii.eqlIgnoreCase(route.path, path)) return error.ReservedRoute;
        for (reserved_prefixes) |prefix| {
            if (std.ascii.startsWithIgnoreCase(route.path, prefix) and
                (route.path.len == prefix.len or route.path[prefix.len] == '/')) return error.ReservedRoute;
        }
        for (declared[0..index]) |previous| {
            if (previous.method == route.method and std.mem.eql(u8, previous.path, route.path)) return error.DuplicateRoute;
        }
    }
}

test "engine paths cannot be shadowed by an application route" {
    const noop = struct {
        fn run(_: *RouteContext) anyerror!void {}
    }.run;
    for ([_][]const u8{ "/graphql", "/GraphQL", "/v1/graphql", "/v1", "/healthz", "/api/v1/anything", "/mutation" }) |path|
        try std.testing.expectError(error.ReservedRoute, checkRoutes(&.{.{ .method = .POST, .path = path, .handler = noop }}));
    const hook: Route = .{ .method = .POST, .path = "/hooks/payment", .handler = noop };
    try checkRoutes(&.{ hook, .{ .method = .GET, .path = "/v1x", .handler = noop } });
    try std.testing.expectError(error.DuplicateRoute, checkRoutes(&.{ hook, hook }));
    try std.testing.expectError(error.InvalidRoute, checkRoutes(&.{.{ .method = .GET, .path = "hooks", .handler = noop }}));
}

/// Application routes run without engine authentication: the handler owns it.
fn handleRoute(allocator: std.mem.Allocator, request: *std.http.Server.Request, route: Route) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var body: []const u8 = "";
    var body_buffer: [64 * 1024]u8 = undefined;
    var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    var iterator = request.iterateHeaders();
    // Copied: header memory is invalid once the body has been read.
    while (iterator.next()) |header|
        try headers.append(a, .{ .name = try a.dupe(u8, header.name), .value = try a.dupe(u8, header.value) });
    const target = try a.dupe(u8, request.head.target);
    if (request.head.method.requestHasBody()) {
        const length = request.head.content_length orelse
            return respondJson(request, "{\"error\":\"Content-Length required\"}", .length_required);
        if (length > body_buffer.len) return respondJson(request, "{\"error\":\"request body too large\"}", .payload_too_large);
        // `readerExpectNone` aborts the process for a client that sends
        // `Expect`, as curl does by itself for a larger body.
        const reader = request.readerExpectContinue(&body_buffer) catch
            return respondJson(request, "{\"error\":\"expectation failed\"}", .expectation_failed);
        body = reader.take(@intCast(length)) catch
            return respondJson(request, "{\"error\":\"failed to read request body\"}", .bad_request);
    }

    var context = RouteContext{
        .arena = a,
        .context = route.context,
        .target = target,
        .headers = headers.items,
        .body = body,
        .request = request,
        .respondFn = respond,
    };
    route.handler(&context) catch |err| {
        std.log.warn("route {s} failed trace={s}: {t}", .{ route.path, pg_gql.pg_wire.trace.id(), err });
        if (!context.responded) return respondJson(request, "{\"error\":\"request failed\"}", .internal_server_error);
        return;
    };
    if (!context.responded) return respond(request, "", .{ .status = .no_content });
}

/// Capabilities document reflecting the connector's current feature set --
/// array relationships, exists, aggregates, and variables landed in
/// milestone 2 (see docs/archive/roadmap.md); `mutation.transactional` is non-null as
/// of milestone 3 (see docs/decisions/0011-mutation-transactions.md: every
/// multi-operation MutationRequest runs as one all-or-nothing transaction).
const capabilities_json =
    \\{"query":{"variables":{},"aggregates":{},"explain":null,"exists":{"nested_collections":null,"named_scopes":null,"unrelated":{},"nested_scalar_collections":null},"nested_fields":{"filter_by":null,"order_by":null,"aggregates":null,"nested_collections":null}},"mutation":{"transactional":{},"explain":null},"relationships":{"relation_comparisons":{},"order_by_aggregate":null,"nested":null},"relational_query":null,"relational_mutation":null}
;

/// Applies the origin and dev-host rules and answers a preflight. True when the
/// request has been answered.
pub fn screenOrigin(request: *std.http.Server.Request, ctx: *const ServerContext) !bool {
    const method = request.head.method;
    var origin: ?[]const u8 = null;
    var host: ?[]const u8 = null;
    var request_headers = request.iterateHeaders();
    while (request_headers.next()) |header| {
        const slot = if (std.ascii.eqlIgnoreCase(header.name, "origin"))
            &origin
        else if (std.ascii.eqlIgnoreCase(header.name, "host"))
            &host
        else
            continue;
        if (slot.* != null) return refuse(request, "{\"error\":\"duplicate header\"}", .bad_request);
        slot.* = header.value;
    }
    // Without credentials, a rebound DNS name must not reach the dev server.
    if (ctx.dev_mode) {
        const name = startup_policy.authorityHost(host orelse "") orelse "";
        if (name.len == 0 or !startup_policy.isLoopbackHost(name))
            return refuse(request, "{\"error\":\"host not allowed\"}", .forbidden);
    }
    if (origin) |value| {
        if (!startup_policy.originAllowed(value, ctx.cors_origins, ctx.dev_mode))
            return refuse(request, "{\"error\":\"origin not allowed\"}", .forbidden);
        // Copied: header memory is invalid once the body has been read.
        @memcpy(cors_buffer[0..value.len], value);
        cors_origin = cors_buffer[0..value.len];
        // A browser sends a cookie across origins only where this says so.
        for (ctx.jwt) |config| {
            if (config.source == .cookie) cors_credentials = true;
        }
    }

    if (method == .OPTIONS) {
        const target = request.head.target;
        const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
        var buffer: [64]u8 = undefined;
        // A bound REST path says exactly what it takes.
        const own: ?[]const u8 = if (ctx.commands.bound(.OPTIONS, path) != null)
            ctx.commands.allow(path, &buffer)
        else if (pageTable(ctx, path) != null or objectId(path) != null) "GET, HEAD, OPTIONS" else nativeMethods(ctx, path, &buffer);
        var headers_buffer: [1024]u8 = undefined;
        var allowed_headers: std.Io.Writer = .fixed(&headers_buffer);
        try allowed_headers.writeAll("content-type, authorization, idempotency-key, x-pg-gql-consistency, if-match, if-none-match, x-hasura-admin-secret, x-hasura-role, x-hasura-use-backend-only-permissions");
        for (ctx.jwt) |config| {
            if (config.source == .header) try allowed_headers.print(", {s}", .{config.source.header});
        }
        if (ctx.anonymous_role != null) if (ctx.tenancy) |tenancy| if (tenancy.rows != null)
            try allowed_headers.writeAll(", " ++ engine.tenancy.claim_name);
        try respond(request, "", .{
            .status = .no_content,
            .extra_headers = &.{
                .{ .name = "allow", .value = own orelse "GET, POST, OPTIONS" },
                .{ .name = "access-control-allow-methods", .value = own orelse if (ctx.endpoints.len == 0) "GET, POST, OPTIONS" else "GET, POST, PUT, PATCH, DELETE, OPTIONS" },
                .{ .name = "access-control-allow-headers", .value = allowed_headers.buffered() },
            },
        });
        return true;
    }
    return false;
}

/// Whether the request names this machine, so a rebound DNS name does not.
pub fn loopbackHost(request: *const std.http.Server.Request) bool {
    var headers = request.iterateHeaders();
    var found = false;
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "host")) continue;
        if (found) return false;
        const name = startup_policy.authorityHost(header.value) orelse return false;
        if (!startup_policy.isLoopbackHost(name)) return false;
        found = true;
    }
    return found;
}

fn refuse(request: *std.http.Server.Request, body: []const u8, status: std.http.Status) !bool {
    try respondJson(request, body, status);
    return true;
}

pub fn handle(allocator: std.mem.Allocator, io: std.Io, request: *std.http.Server.Request, ctx: *const ServerContext) !void {
    const target = request.head.target;
    const method = request.head.method;

    if (try screenOrigin(request, ctx)) return;

    if (method == .GET and (std.mem.eql(u8, target, "/healthz") or std.mem.eql(u8, target, "/readyz"))) observed.route = .health;
    if (method == .GET and std.mem.eql(u8, target, "/healthz")) {
        return respondJson(request, "{\"status\":\"ok\"}", .ok);
    }
    if (method == .GET and std.mem.eql(u8, target, "/readyz")) {
        return handleReadiness(io, request, ctx);
    }

    const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
    if (ctx.surface == .public) for (ctx.routes) |route| {
        if (route.method == method and std.mem.eql(u8, route.path, path)) {
            observed.route = .application;
            return handleRoute(allocator, request, route);
        }
    };
    const graphql = std.mem.eql(u8, path, "/v1/graphql");
    const bound = ctx.commands.bound(method, path);
    const endpoint = engine.endpoints.find(ctx.endpoints, method, path) orelse
        // A stored read answers HEAD as it answers GET.
        if (method == .HEAD) storedRead(ctx, path) else null;
    // A browser asks first, and a wrong method is answered as one.
    const other_method: ?std.http.Method = if (endpoint == null) for (ctx.endpoints) |*candidate| {
        if (engine.endpoints.matches(candidate, path)) break candidate.method;
    } else null else null;
    const page = if (bound == null) pageTable(ctx, path) else null;
    const object = if (bound == null) objectId(path) else null;
    // REST callers get problem documents, not GraphQL errors.
    const rest = bound != null or endpoint != null or other_method != null or page != null or object != null;
    const api = rest or (graphql and ctx.graphql);
    if (ctx.surface == .management) observed.route = .management;
    if (ctx.surface == .public and api) observed.route = if (rest) .rest else .graphql;
    if (bound) |published| observed.operation = published.command.name;
    // A script written for v2 is told what does that here.
    for (legacy_calls) |call| {
        if (std.mem.eql(u8, path, call.path)) return respondJson(request, call.answer, .not_found);
    }
    // Connector and telemetry routes exist only on the management listener,
    // and application traffic only on the public one.
    if ((ctx.surface == .public) != api) {
        if (ctx.surface == .public and std.mem.startsWith(u8, path, "/api/v1/")) return rest_route.problem(request, .not_found, "not_found");
        return respondJson(request, "{\"error\":\"not found\"}", .not_found);
    }
    if (ctx.open_metrics and method == .GET and std.mem.eql(u8, target, "/metrics"))
        return handleMetrics(allocator, io, request, ctx);

    const named_target: Target = .{ .command = bound, .endpoint = endpoint, .page = page, .object = object };
    if ((page != null or object != null) and method != .GET and method != .HEAD) return rest_route.notAllowed(request, "GET, HEAD, OPTIONS");
    var credentials: admin_auth.Credentials = .{};
    var carried: jwt.Carried = .{};
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        credentials.add(header);
        carried.add(ctx.jwt, header);
    }
    if (bound) |published| {
        const takes = published.command.rest.?.method;
        if (method != takes and !(method == .HEAD and takes == .GET)) {
            var buffer: [64]u8 = undefined;
            return rest_route.notAllowed(request, ctx.commands.allow(path, &buffer));
        }
    }
    var allowed_buffer: [64]u8 = undefined;
    if (bound == null) if (other_method) |allowed| return methodNotAllowed(request, "{\"error\":\"method not allowed\"}", nativeMethods(ctx, path, &allowed_buffer) orelse @tagName(allowed));
    if (!rest and graphql and method != .GET and method != .POST)
        return methodNotAllowed(request, "{\"errors\":[{\"message\":\"unsupported GraphQL HTTP method\"}]}", "GET, POST, OPTIONS");
    // With a hook, whoever shows no admin secret is whoever the hook says.
    if (ctx.auth_hook) |hook| if (api and credentials.secret == null and !credentials.duplicate)
        return handleHook(allocator, io, request, ctx, hook, named_target);
    if (credentials.authorization) |authorization| if (ctx.surface == .management) if (ctx.operators) |operators| {
        if (credentials.secret != null or credentials.role != null or credentials.duplicate)
            return respondJson(request, "{\"error\":\"admin authentication required\"}", .unauthorized);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const actor = try @import("operators.zig").identify(io, arena.allocator(), operators.*, authorization, std.Io.Clock.real.now(io).toSeconds()) orelse
            return respondJson(request, "{\"error\":\"unknown operator\"}", .unauthorized);
        const needed: @import("operators.zig").Scope = if (std.mem.eql(u8, target, "/metrics")) .metrics else .read;
        const known = method == .GET and (needed == .metrics or std.mem.eql(u8, target, "/capabilities") or std.mem.eql(u8, target, "/schema"));
        // What reaches data is the administrator's alone.
        if (!known or !actor.scopes.contains(needed)) return respondJson(request, "{\"error\":\"not permitted\"}", .forbidden);
        if (needed == .metrics) return handleMetrics(allocator, io, request, ctx);
        if (std.mem.eql(u8, target, "/capabilities")) return respondJson(request, capabilities_json, .ok);
        return respondSchema(allocator, request, ctx);
    };
    // A cookie travels by itself, so beside the admin secret it is not a credential.
    const by_token = credentials.authorization != null or
        (api and carried.token != null and (carried.source != .cookie or credentials.secret == null));
    if (by_token) {
        if (!api) return respondJson(request, "{\"errors\":[{\"message\":\"token access is limited to application APIs\"}]}", .forbidden);
        return handleBearer(allocator, io, request, ctx, credentials, carried, named_target);
    }
    // With tenants, an admin secret names no member, and a caller with no identity is served only
    // as the unauthenticated role the operator configured: in the one tenant this process holds,
    // or where tenants share tables in the public one that they name.
    if (api and ctx.tenancy != null) {
        if (credentials.secret == null and credentials.role == null and !credentials.duplicate) {
            if (ctx.anonymous_role) |role| {
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const open = pg_gql.engine.tenancy.publicAccess(arena.allocator(), ctx.tenancy.?, role.name, namedTenant(request)) catch |err|
                    return refuseTenant(request, rest, err);
                var held: pg_gql.engine.Tenancy = undefined;
                const own = @import("server.zig").forTenant(ctx, &held, open.pinned);
                return serve(allocator, io, request, &own, named_target, .{ .role = role, .signed_claims = open.claims, .tenant = open.pinned });
            }
        }
        if (rest) return rest_route.problem(request, .unauthorized, "identity_required");
        return respondJson(request, "{\"errors\":[{\"message\":\"a signed identity is required\"}]}", .unauthorized);
    }
    if (!credentials.authenticate(ctx.admin_secret)) {
        if (api and credentials.secret == null and credentials.role == null and !credentials.duplicate) {
            if (ctx.anonymous_role) |role| {
                return serve(allocator, io, request, ctx, named_target, .{ .role = role, .signed_claims = .{} });
            }
        }
        if (rest) return rest_route.problem(request, .unauthorized, "unauthenticated");
        return respondJson(request, "{\"errors\":[{\"message\":\"admin authentication required\"}]}", .unauthorized);
    }
    if (credentials.role) |name| {
        if (!std.mem.eql(u8, name, "admin")) {
            if (api and ctx.admin_secret != null) {
                if (ctx.roles.getPtr(name)) |found| {
                    const role = if (asksForBackend(request)) found.backend orelse found else found;
                    return serve(allocator, io, request, ctx, named_target, .{ .role = role });
                }
            }
            if (rest) return rest_route.problem(request, .forbidden, "forbidden");
            return respondJson(request, "{\"errors\":[{\"message\":\"requested role is unavailable\"}]}", .forbidden);
        }
    }

    if (method == .GET and std.mem.eql(u8, target, "/metrics") and ctx.admin_secret != null)
        return handleMetrics(allocator, io, request, ctx);

    if (method == .GET and std.mem.eql(u8, target, "/capabilities")) {
        return respondJson(request, capabilities_json, .ok);
    }

    if (method == .GET and std.mem.eql(u8, target, "/schema")) return respondSchema(allocator, request, ctx);

    // Raw connector access has no tenant to pin.
    if (ctx.tenancy != null and method == .POST and (std.mem.eql(u8, target, "/query") or std.mem.eql(u8, target, "/mutation")))
        return respondJson(request, "{\"error\":\"not available with tenants\"}", .forbidden);

    if (method == .POST and std.mem.eql(u8, target, "/query")) {
        return handleQuery(allocator, io, request, ctx);
    }

    if (method == .POST and std.mem.eql(u8, target, "/mutation")) {
        return handleMutation(allocator, io, request, ctx);
    }

    if (api) return serve(allocator, io, request, ctx, named_target, null);

    return respondJson(request, "{\"error\":\"not found\"}", .not_found);
}

/// v2's request for a role's backend-only writes. Honoured only beside the
/// admin secret.
fn asksForBackend(request: *const std.http.Server.Request) bool {
    var headers = request.iterateHeaders();
    var asked = false;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "x-hasura-use-backend-only-permissions"))
            asked = std.ascii.eqlIgnoreCase(header.value, "true");
    }
    return asked;
}

fn respondSchema(allocator: std.mem.Allocator, request: *std.http.Server.Request, ctx: *const ServerContext) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const json_value = schema_json.toJson(arena.allocator(), ctx.schema_model) catch {
        return respondJson(request, "{\"error\":\"failed to render schema\"}", .internal_server_error);
    };
    const text = std.json.Stringify.valueAlloc(arena.allocator(), json_value, .{}) catch {
        return respondJson(request, "{\"error\":\"failed to serialize schema\"}", .internal_server_error);
    };
    return respondJson(request, text, .ok);
}

fn handleMetrics(allocator: std.mem.Allocator, io: std.Io, request: *std.http.Server.Request, ctx: *const ServerContext) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return respond(request, try metricsText(arena.allocator(), io, ctx), .{ .extra_headers = &.{
        .{ .name = "content-type", .value = "text/plain; version=0.0.4; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
    } });
}

/// Every metric, as `/metrics` answers and a collector is sent.
pub fn metricsText(a: std.mem.Allocator, io: std.Io, ctx: *const ServerContext) ![]const u8 {
    var rendered: std.Io.Writer.Allocating = .init(a);
    try rendered.writer.writeAll(try ctx.metrics.render(a, try ctx.pool.stats(io)));
    if (ctx.shared_cache) |shared| try shared.render(&rendered.writer);
    try backlogMetrics(a, io, ctx, &rendered.writer);
    try rendered.writer.print("# TYPE pg_gql_build_info gauge\npg_gql_build_info{{version=\"{s}\"}} 1\n", .{pg_gql.version});
    for (ctx.standbys) |replica| {
        if (std.mem.eql(u8, replica.name, "replica")) continue;
        try rendered.writer.print("pg_gql_connection_usable{{connection=\"{s}\"}} {d}\n", .{ replica.name, @intFromBool(replica.usable.load(.monotonic)) });
    }
    for (ctx.standbys) |replica| {
        if (!std.mem.eql(u8, replica.name, "replica")) continue;
        const stats = try replica.pool.stats(io);
        try rendered.writer.print(
            \\# TYPE pg_gql_replica_usable gauge
            \\pg_gql_replica_usable {d}
            \\# TYPE pg_gql_db_replica_pool_capacity gauge
            \\pg_gql_db_replica_pool_capacity {d}
            \\pg_gql_db_replica_pool_idle {d}
            \\pg_gql_db_replica_pool_reserved {d}
            \\pg_gql_db_replica_pool_waiting {d}
            \\
        , .{ @intFromBool(replica.usable.load(.monotonic)), stats.capacity, stats.idle, stats.reserved, stats.waiting });
    }
    return rendered.written();
}

/// What is waiting to be sent. A scrape never waits for a connection: what it
/// cannot read it says it cannot.
fn backlogMetrics(a: std.mem.Allocator, io: std.Io, ctx: *const ServerContext, writer: *std.Io.Writer) !void {
    var declared: std.ArrayListUnmanaged([]const u8) = .empty;
    for (ctx.subscriptions) |subscription| {
        if (subscription.schema.len != 0) try declared.append(a, subscription.schema);
    }
    if (ctx.subscriptions.len == 0) return;
    const rows = read: {
        var lease = (ctx.pool.acquireIfAvailable(io) catch break :read null) orelse break :read null;
        defer lease.release(io);
        lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 1000;
        break :read engine.event_store.backlog(a, lease.conn, .{
            .schemas = try std.json.Stringify.valueAlloc(a, declared.items, .{}),
            .tenant = if (ctx.tenancy) |pinned| pinned.tenant else null,
            .epoch = if (ctx.tenancy) |pinned| pinned.epoch else 0,
        }) catch |err| {
            lease.markBrokenUnless(err);
            break :read null;
        };
    };
    try writer.print("# TYPE pg_gql_event_backlog_readable gauge\npg_gql_event_backlog_readable {d}\n", .{@intFromBool(rows != null)});
    const found = rows orelse return;
    try writer.writeAll("# TYPE pg_gql_events gauge\n# TYPE pg_gql_event_lag_seconds gauge\n");
    // A series for each declared trigger, empty or not.
    for (ctx.subscriptions) |subscription| {
        const name = subscription.declared.name;
        const one: engine.event_store.Backlog = for (found) |row| {
            if (std.mem.eql(u8, row.trigger, name)) break row;
        } else .{ .trigger = name, .pending = "0", .sending = "0", .failed = "0", .lag_seconds = "0" };
        try writer.print(
            \\pg_gql_events{{trigger="{s}",status="pending"}} {s}
            \\pg_gql_events{{trigger="{s}",status="sending"}} {s}
            \\pg_gql_events{{trigger="{s}",status="error"}} {s}
            \\pg_gql_event_lag_seconds{{trigger="{s}"}} {s}
            \\
        , .{ name, one.pending, name, one.sending, name, one.failed, name, one.lag_seconds });
    }
}

fn handleReadiness(io: std.Io, request: *std.http.Server.Request, ctx: *const ServerContext) !void {
    const unavailable = "{\"status\":\"unavailable\"}";
    // A replica that cannot serve what was published is taken out of service.
    if (ctx.behind) |behind| if (behind.load(.acquire))
        return respondJson(request, "{\"status\":\"revision behind\"}", .service_unavailable);
    const available = ctx.pool.acquireIfAvailable(io) catch
        return respondJson(request, unavailable, .service_unavailable);
    var lease = available orelse {
        // Every connection is busy, which is load and not an outage: taking this
        // server away would leave its load to the others. One that nothing has
        // come back from for as long as a caller waits is not serving.
        const serving = ctx.pool.provenWithin(io, ctx.pool.acquire_timeout_ms) catch false;
        return if (serving) respondJson(request, "{\"status\":\"ok\"}", .ok) else respondJson(request, unavailable, .service_unavailable);
    };
    const alive = lease.conn.ping();
    lease.broken = !alive;
    lease.release(io);
    if (!alive) return respondJson(request, unavailable, .service_unavailable);
    return respondJson(request, "{\"status\":\"ok\"}", .ok);
}

/// What the request's path names, besides `/v1/graphql`.
const Target = struct {
    command: ?*const pg_gql.engine.commands.Published,
    endpoint: ?*const engine.endpoints.Endpoint,
    page: ?[]const u8 = null,
    object: ?[]const u8 = null,
};

fn storedRead(ctx: *const ServerContext, path: []const u8) ?*const engine.endpoints.Endpoint {
    return engine.endpoints.find(ctx.endpoints, .GET, path);
}

/// What `Allow` says of an `/api/v1/` path that stored operations answer.
fn nativeMethods(ctx: *const ServerContext, path: []const u8, buffer: []u8) ?[]const u8 {
    var found: std.EnumSet(std.http.Method) = .empty;
    for (ctx.endpoints) |*candidate| {
        if (engine.endpoints.matches(candidate, path)) found.insert(candidate.method);
    }
    if (found.count() == 0) return null;
    if (found.contains(.GET)) found.insert(.HEAD);
    found.insert(.OPTIONS);
    var out: std.Io.Writer = .fixed(buffer);
    for ([_]std.http.Method{ .GET, .HEAD, .POST, .PUT, .PATCH, .DELETE, .OPTIONS }) |method| {
        if (!found.contains(method)) continue;
        if (out.buffered().len != 0) out.writeAll(", ") catch return null;
        out.writeAll(@tagName(method)) catch return null;
    }
    return out.buffered();
}

/// The ID in `/api/v1/objects/<globalId>`.
fn objectId(path: []const u8) ?[]const u8 {
    const prefix = "/api/v1/objects/";
    if (!std.mem.startsWith(u8, path, prefix) or path.len == prefix.len) return null;
    return path[prefix.len..];
}

/// The table `/api/v1/pages/<table>` pages through.
fn pageTable(ctx: *const ServerContext, path: []const u8) ?[]const u8 {
    const prefix = "/api/v1/pages/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    for (ctx.pages) |name| if (std.mem.eql(u8, name, path[prefix.len..])) return name;
    return null;
}

fn serve(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: *std.http.Server.Request,
    ctx: *const ServerContext,
    named: Target,
    access: ?graphql_route.Access,
) !void {
    pg_gql.pg_wire.trace.since(.authenticate);
    var user: ?[]const u8 = null;
    if (access) |scoped| {
        if (scoped.signed_claims) |claims| {
            if (claims.get("x-hasura-user-id")) |claim| {
                if (claim == .string) user = claim.string;
            }
        } else {
            var headers = request.iterateHeaders();
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "x-hasura-user-id")) user = header.value;
            }
        }
    }
    const tenant = if (access) |scoped| if (scoped.tenant) |pinned| pinned.id else null else null;
    observed.actor(if (access) |scoped| scoped.role.name else "admin", user, tenant);
    if (ctx.identify) |caller| return caller.take(ctx, request, access);
    if (named.command) |published| return rest_route.handle(allocator, io, request, ctx, published, access);
    if (named.endpoint) |endpoint| return graphql_route.handleEndpoint(allocator, io, request, ctx, endpoint, access);
    if (named.page) |table| return graphql_route.handlePage(allocator, io, request, ctx, table, access);
    if (named.object) |id| return graphql_route.handleObject(allocator, io, request, ctx, id, access);
    return graphql_route.handle(allocator, io, request, ctx, access);
}

fn handleHook(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: *std.http.Server.Request,
    ctx: *const ServerContext,
    hook: auth_hook.Config,
    named: Target,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sent: std.ArrayListUnmanaged(std.http.Header) = .empty;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| try sent.append(a, .{ .name = try a.dupe(u8, header.name), .value = try a.dupe(u8, header.value) });
    const session = auth_hook.authenticate(io, a, hook, sent.items, ctx.hook_cache, pg_gql.pg_wire.monotonicMs()) catch |err| switch (err) {
        error.Unauthorized => return respondJson(request, "{\"errors\":[{\"message\":\"authentication refused\"}]}", .unauthorized),
        error.Unavailable => return respondJson(request, "{\"errors\":[{\"message\":\"authentication unavailable\"}]}", .service_unavailable),
        error.OutOfMemory => return err,
    };
    if (session.kept) _ = ctx.metrics.auth_cache_hits.fetchAdd(1, .monotonic);
    const role = ctx.roles.getPtr(session.role) orelse
        return respondJson(request, "{\"errors\":[{\"message\":\"requested role is unavailable\"}]}", .forbidden);
    return serve(allocator, io, request, ctx, named, .{ .role = role, .signed_claims = session.claims });
}

fn handleBearer(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: *std.http.Server.Request,
    ctx: *const ServerContext,
    credentials: admin_auth.Credentials,
    carried: jwt.Carried,
    named: Target,
) !void {
    const rest = named.command != null or named.endpoint != null;
    const unauthorized = "{\"errors\":[{\"message\":\"invalid bearer credentials\"}]}";
    const forbidden = "{\"errors\":[{\"message\":\"requested role is unavailable\"}]}";
    const token = carried.token orelse return respondJson(request, unauthorized, .unauthorized);
    // One credential: an `Authorization` header no provider read is a second.
    if (credentials.duplicate or credentials.secret != null or carried.conflict or
        (credentials.authorization != null and carried.source != .authorization))
        return respondJson(request, unauthorized, .unauthorized);
    // Another site can make a browser send a cookie, but not with an origin allowed here.
    if (carried.source == .cookie and request.head.method != .GET and request.head.method != .HEAD and cors_origin == null) {
        if (rest) return rest_route.problem(request, .forbidden, "origin_required");
        return respondJson(request, "{\"errors\":[{\"message\":\"a cookie token writes and posts only with an allowed Origin\"}]}", .forbidden);
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const now = std.Io.Clock.real.now(io).toSeconds();
    const config = jwt.provider(arena.allocator(), ctx.jwt, carried.source, token) catch |err| switch (err) {
        error.InvalidToken, error.InvalidRole => return respondJson(request, unauthorized, .unauthorized),
        error.OutOfMemory => return err,
    };
    const session = jwt.verify(arena.allocator(), config.*, token, credentials.role, now) catch |err| switch (err) {
        error.InvalidToken => return respondJson(request, unauthorized, .unauthorized),
        error.InvalidRole => return respondJson(request, forbidden, .forbidden),
        error.OutOfMemory => return err,
    };
    const role = ctx.roles.getPtr(session.role) orelse return respondJson(request, forbidden, .forbidden);
    var access: graphql_route.Access = .{ .role = role, .signed_claims = session.claims, .expires = session.expires };
    if (ctx.tenancy) |tenancy| {
        // Pinned before the request is read or a connection is taken.
        const pinned = pg_gql.engine.pin(arena.allocator(), tenancy, .{
            .issuer = config.token.issuer,
            .subject = session.subject orelse "",
        }, .{ .role = role, .claims = .{ .signed = session.claims } }) catch |err| {
            std.log.warn("tenant resolution failed trace={s}: {t}", .{ pg_gql.pg_wire.trace.id(), err });
            return refuseTenant(request, rest, err);
        };
        access.signed_claims = pinned.claims.signed;
        access.tenant = pinned.tenant;
        var held: pg_gql.engine.Tenancy = undefined;
        const own = @import("server.zig").forTenant(ctx, &held, access.tenant);
        return serve(allocator, io, request, &own, named, access);
    }
    return serve(allocator, io, request, ctx, named, access);
}

fn refuseTenant(request: *std.http.Server.Request, rest: bool, err: pg_gql.engine.tenancy.PinError) !void {
    const status: std.http.Status, const code: []const u8 = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidIdentity => .{ .unauthorized, "identity_required" },
        error.Unavailable, error.StalePlacement => .{ .service_unavailable, "tenant_unavailable" },
        error.Denied, error.Ambiguous, error.AmbiguousTenant, error.WrongPlacement => .{ .forbidden, "tenant_denied" },
    };
    if (rest) return rest_route.problem(request, status, code);
    var buffer: [128]u8 = undefined;
    const body = try std.fmt.bufPrint(&buffer, "{{\"errors\":[{{\"message\":\"{s}\"}}]}}", .{code});
    return respondJson(request, body, status);
}

/// The tenant a caller with no identity asks for, if they name just one.
fn namedTenant(request: *const std.http.Server.Request) ?[]const u8 {
    var found: ?[]const u8 = null;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, engine.tenancy.claim_name)) continue;
        if (found != null) return null;
        found = header.value;
    }
    return found;
}

/// Reads the request body into `arena`, requiring Content-Length -- the
/// simplest correct choice for a JSON-body-only API; every real HTTP client
/// (curl, fetch, NDC's own gateway) sends one for a POST body this small, so
/// this isn't a practical limitation. Returns `null` (having already sent an
/// error response) on any failure, matching this file's existing
/// early-return-on-error style. `pub` since `graphql_route.zig` reuses it.
pub fn readJsonBody(arena: std.mem.Allocator, request: *std.http.Server.Request, limit: usize) !?std.json.Parsed(std.json.Value) {
    return parseJsonBody(arena, request, limit) catch |err| {
        const status: std.http.Status, const message: []const u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LengthRequired => .{ .length_required, "{\"error\":\"Content-Length required\"}" },
            error.TooLarge => .{ .payload_too_large, "{\"error\":\"request body too large\"}" },
            error.TooManyValues => .{ .payload_too_large, "{\"error\":\"request body holds over 65535 values, or nests over 500 deep\"}" },
            error.ReadTimedOut => .{ .request_timeout, "{\"error\":\"request body read deadline exceeded\"}" },
            error.ReadFailed => .{ .bad_request, "{\"error\":\"failed to read request body\"}" },
            error.InvalidJson => .{ .bad_request, "{\"error\":\"invalid JSON\"}" },
        };
        try respondJson(request, message, status);
        return null;
    };
}

/// `readJsonBody` for a caller that words its own errors.
pub fn parseJsonBody(arena: std.mem.Allocator, request: *std.http.Server.Request, limit: usize) error{ OutOfMemory, LengthRequired, TooLarge, TooManyValues, ReadTimedOut, ReadFailed, InvalidJson }!std.json.Parsed(std.json.Value) {
    const content_length = request.head.content_length orelse return error.LengthRequired;
    if (content_length > limit) return error.TooLarge;
    const body_text = try arena.alloc(u8, @intCast(content_length));
    const body_reader = request.readerExpectContinue(&.{}) catch return error.ReadFailed;
    body_reader.readSliceAll(body_text) catch {
        if (@import("http_transport").DeadlineReader.timedOut(request.server.reader.in)) return error.ReadTimedOut;
        return error.ReadFailed;
    };

    if (!withinBounds(body_text)) return error.TooManyValues;

    var parsed = std.json.parseFromSlice(std.json.Value, arena, body_text, .{ .allocate = .alloc_always, .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    pg_gql.ndc_ir.numbers.restore(&parsed.value);
    return parsed;
}

/// The most values one request may hold: what PostgreSQL takes in a statement.
pub const max_values = pg_gql.pg_wire.max_values;
/// The most lists and objects one inside the other. What reads them calls itself for each.
const max_nesting = 500;

/// Whether JSON holds no more than a request may. Looked at before it is read, for
/// each value takes far more memory than its text. Counts at least as many as there
/// are: each follows a comma or opens a list or an object.
pub fn withinBounds(text: []const u8) bool {
    var count: usize = 0;
    var depth: usize = 0;
    var quoted = false;
    var at: usize = 0;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '"' => quoted = !quoted,
        '\\' => at += 1,
        ',' => count += @intFromBool(!quoted),
        '[', '{' => if (!quoted) {
            count += 1;
            depth += 1;
            if (depth > max_nesting) return false;
        },
        ']', '}' => if (!quoted) {
            depth -|= 1;
        },
        else => {},
    };
    return count <= max_values;
}

test "values and nesting are bounded, outside strings" {
    try std.testing.expect(withinBounds("{\"a\": [1, 2, 3]}"));
    var text: [max_values + 1]u8 = undefined;
    // The list itself, then one for each comma.
    @memset(&text, ',');
    text[0] = '[';
    try std.testing.expect(withinBounds(text[0..max_values]));
    try std.testing.expect(!withinBounds(&text));
    text[0] = '"';
    try std.testing.expect(withinBounds(&text));
    try std.testing.expect(withinBounds("\"\\\"[[\\\\\""));
    @memset(&text, '[');
    try std.testing.expect(withinBounds(text[0..max_nesting]));
    try std.testing.expect(!withinBounds(text[0 .. max_nesting + 1]));
    // Side by side is not inside.
    for (&text, 0..) |*byte, at| byte.* = if (at % 2 == 0) '[' else ']';
    try std.testing.expect(withinBounds(&text));
}

fn handleQuery(allocator: std.mem.Allocator, io: std.Io, request: *std.http.Server.Request, ctx: *const ServerContext) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try readJsonBody(a, request, ctx.max_request_bytes) orelse return;

    const query = ndc_request.parseQueryRequest(a, parsed.value, ctx.schema_model) catch |err| {
        const message = std.fmt.allocPrint(a, "{{\"error\":\"{t}\"}}", .{err}) catch "{\"error\":\"bad request\"}";
        return respondJson(request, message, .bad_request);
    };

    const variable_sets = ndc_request.parseVariableSets(a, parsed.value) catch |err| {
        const message = std.fmt.allocPrint(a, "{{\"error\":\"{t}\"}}", .{err}) catch "{\"error\":\"bad request\"}";
        return respondJson(request, message, .bad_request);
    };

    var lease = ctx.pool.acquire(io) catch |err| {
        const message = std.fmt.allocPrint(a, "{{\"error\":\"{t}\"}}", .{err}) catch "{\"error\":\"no database connection available\"}";
        return respondJson(request, message, .internal_server_error);
    };
    defer lease.release(io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + ctx.request_timeout_ms;

    // A request carrying an explicit `"variables"` array executes the same
    // rendered SQL once per set (docs/decisions/0009-query-variables.md);
    // otherwise `run` behaves exactly as before milestone 2.
    var result = if (variable_sets.len > 0)
        pg_gql.executor.runWithVariables(a, lease.conn, &query, ctx.schema_model, variable_sets) catch |err| {
            lease.markBrokenUnless(err);
            const message = std.fmt.allocPrint(a, "{{\"error\":\"{t}\"}}", .{err}) catch "{\"error\":\"query failed\"}";
            return respondJson(request, message, .internal_server_error);
        }
    else
        pg_gql.executor.run(a, lease.conn, &query, ctx.schema_model) catch |err| {
            lease.markBrokenUnless(err);
            const message = std.fmt.allocPrint(a, "{{\"error\":\"{t}\"}}", .{err}) catch "{\"error\":\"query failed\"}";
            return respondJson(request, message, .internal_server_error);
        };
    defer result.deinit();
    // Not held while a slow client reads.
    lease.release(io);

    const text = std.json.Stringify.valueAlloc(a, result.value, .{}) catch {
        return respondJson(request, "{\"error\":\"failed to serialize result\"}", .internal_server_error);
    };
    return respondJson(request, text, .ok);
}

fn handleMutation(allocator: std.mem.Allocator, io: std.Io, request: *std.http.Server.Request, ctx: *const ServerContext) !void {
    observed.actor("admin", null, null);
    observed.write = true;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try readJsonBody(a, request, ctx.max_request_bytes) orelse return;

    const mutation_request = ndc_request.parseMutationRequest(a, parsed.value) catch |err| {
        const message = std.fmt.allocPrint(a, "{{\"error\":\"{t}\"}}", .{err}) catch "{\"error\":\"bad request\"}";
        return respondJson(request, message, .bad_request);
    };

    var lease = ctx.pool.acquire(io) catch |err| {
        const message = std.fmt.allocPrint(a, "{{\"error\":\"{t}\"}}", .{err}) catch "{\"error\":\"no database connection available\"}";
        return respondJson(request, message, .internal_server_error);
    };
    defer lease.release(io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + ctx.request_timeout_ms;

    var result = pg_gql.executor.runMutation(a, lease.conn, &mutation_request, ctx.schema_model) catch |err| {
        lease.markBrokenUnless(err);
        const message = std.fmt.allocPrint(a, "{{\"error\":\"{t}\"}}", .{err}) catch "{\"error\":\"mutation failed\"}";
        return respondJson(request, message, .internal_server_error);
    };
    defer result.deinit();
    // Not held while a slow client reads.
    lease.release(io);

    const text = std.json.Stringify.valueAlloc(a, result.value, .{}) catch {
        return respondJson(request, "{\"error\":\"failed to serialize result\"}", .internal_server_error);
    };
    return respondJson(request, text, .ok);
}

/// The allowed origin of the request this thread is serving.
threadlocal var cors_origin: ?[]const u8 = null;
threadlocal var cors_credentials = false;
threadlocal var cors_buffer: [startup_policy.max_origin]u8 = undefined;

threadlocal var request_id: [32]u8 = undefined;

/// Resets per-request response state. A valid incoming `traceparent` keeps the
/// caller's trace id; otherwise one is generated.
/// What telemetry may say about the request this thread is serving.
pub const Observed = struct {
    route: telemetry.Route = .other,
    operation: []const u8 = "",
    status: u16 = 0,
    errors: u32 = 0,
    write: bool = false,
    /// Answered without reading all of the request's body.
    unread: bool = false,
    parent_span: ?[16]u8 = null,
    /// For the audit record only: never an event or a metric label.
    role: []const u8 = "",
    user: [128]u8 = undefined,
    user_len: u8 = 0,
    tenant: [64]u8 = undefined,
    tenant_len: u8 = 0,

    pub fn actor(self: *Observed, role: []const u8, user: ?[]const u8, tenant: ?[]const u8) void {
        self.role = role;
        if (user) |value| {
            self.user_len = @intCast(@min(value.len, self.user.len));
            @memcpy(self.user[0..self.user_len], value[0..self.user_len]);
        }
        if (tenant) |value| {
            self.tenant_len = @intCast(@min(value.len, self.tenant.len));
            @memcpy(self.tenant[0..self.tenant_len], value[0..self.tenant_len]);
        }
    }
};
pub threadlocal var observed: Observed = .{};

/// The request's `Idempotency-Key`, copied while its headers are readable.
/// Too long, repeated or unprintable is `invalid_key`.
pub threadlocal var idempotency_key: ?[]const u8 = null;
pub threadlocal var invalid_key = false;
/// `x-pg-gql-consistency: primary`: this request reads nothing from a replica.
pub threadlocal var primary_reads = false;
/// The name of the operation being run, empty if it has none.
pub threadlocal var operation_name: []const u8 = "";
/// Where the connection being served is from.
pub threadlocal var client_peer: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };
/// The request's head, copied while it is readable: a body overwrites it.
pub threadlocal var client_head: []const u8 = "";
threadlocal var head_buffer: [16 * 1024]u8 = undefined;
threadlocal var key_buffer: [255]u8 = undefined;

pub fn beginRequest(io: std.Io, head: []const u8) void {
    cors_origin = null;
    cors_credentials = false;
    observed = .{};
    idempotency_key = null;
    invalid_key = false;
    primary_reads = false;
    operation_name = "";
    var asked = std.http.HeaderIterator.init(head);
    while (asked.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "x-pg-gql-consistency") and std.ascii.eqlIgnoreCase(header.value, "primary"))
            primary_reads = true;
    }
    const length = @min(head.len, head_buffer.len);
    @memcpy(head_buffer[0..length], head[0..length]);
    client_head = head_buffer[0..length];
    var keys = std.http.HeaderIterator.init(head);
    while (keys.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "idempotency-key")) continue;
        if (idempotency_key != null or !engine.Idempotency.valid(header.value)) {
            invalid_key = true;
            continue;
        }
        @memcpy(key_buffer[0..header.value.len], header.value);
        idempotency_key = key_buffer[0..header.value.len];
    }
    var headers = std.http.HeaderIterator.init(head);
    const inherited = while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "traceparent")) {
            const found = traceId(header.value);
            if (found != null) observed.parent_span = header.value[36..52].*;
            break found;
        }
    } else null;
    if (inherited) |value| {
        request_id = value.*;
    } else {
        var bytes: [16]u8 = undefined;
        io.random(&bytes);
        request_id = std.fmt.bytesToHex(bytes, .lower);
    }
    pg_gql.pg_wire.trace.set(&request_id);
}

/// `00-<32 hex>-<16 hex>-<2 hex>`; anything else is ignored, never logged.
fn traceId(value: []const u8) ?*const [32]u8 {
    if (value.len != 55 or !std.mem.startsWith(u8, value, "00-") or value[35] != '-' or value[52] != '-') return null;
    for (value[3..35]) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return null;
    return value[3..35];
}

test "only well-formed trace ids are adopted" {
    const id = "4bf92f3577b34da6a3ce929d0e0e4736";
    try std.testing.expectEqualStrings(id, traceId("00-" ++ id ++ "-00f067aa0ba902b7-01").?);
    for ([_][]const u8{ "", id, "00-" ++ id, "01-" ++ id ++ "-00f067aa0ba902b7-01", "00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01", "00-secret-value-that-is-exactly-55-bytes-long-000000000000" }) |bad|
        try std.testing.expect(traceId(bad) == null);
}

/// An early response must not drain an unread request body or interpret its
/// remaining bytes as the next HTTP request.
pub fn respond(request: *std.http.Server.Request, body: []const u8, options: std.http.Server.Request.RespondOptions) !void {
    const reusable = switch (request.server.reader.state) {
        .ready => true,
        .received_head => !request.head.method.requestHasBody() and
            request.head.transfer_encoding == .none and (request.head.content_length orelse 0) == 0,
        else => false,
    };
    if (!reusable) {
        observed.unread = true;
        request.head.keep_alive = false;
        request.head.expect = null;
    }
    var annotated = options;
    var headers: [13]std.http.Header = undefined;
    var count = options.extra_headers.len;
    std.debug.assert(count + 5 <= headers.len);
    @memcpy(headers[0..count], options.extra_headers);
    headers[count] = .{ .name = "x-request-id", .value = pg_gql.pg_wire.trace.id() };
    count += 1;
    if (cors_origin) |origin| {
        headers[count] = .{ .name = "access-control-allow-origin", .value = origin };
        headers[count + 1] = .{ .name = "vary", .value = "Origin" };
        headers[count + 2] = .{ .name = "access-control-expose-headers", .value = "etag, location, x-request-id" };
        count += 3;
        if (cors_credentials) {
            headers[count] = .{ .name = "access-control-allow-credentials", .value = "true" };
            count += 1;
        }
    }
    annotated.extra_headers = headers[0..count];
    observed.status = @intCast(@backingInt(options.status));
    return request.respond(body, annotated);
}

pub fn methodNotAllowed(request: *std.http.Server.Request, body: []const u8, allow: []const u8) !void {
    return respond(request, body, .{
        .status = .method_not_allowed,
        .extra_headers = &.{
            .{ .name = "allow", .value = allow },
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

/// `pub` since `graphql_route.zig` reuses it for the `/v1/graphql` responses.
pub fn respondJson(request: *std.http.Server.Request, body: []const u8, status: std.http.Status) !void {
    try respond(request, body, .{
        .status = status,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

test {
    _ = admin_auth;
    _ = jwt;
    _ = auth_hook;
    _ = jwt.layout;
}
