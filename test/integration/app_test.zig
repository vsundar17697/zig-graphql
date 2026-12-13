//! G1.11: servers as values. Two applications in one process, startup unwound
//! in reverse, and a stop that finishes the request in progress.
const std = @import("std");
const pg_gql = @import("pg_gql");
const server = @import("pg_gql_server");
const fixture = @import("fixture.zig");

const engine = pg_gql.engine;
const Environment = std.StringArrayHashMapUnmanaged([]const u8);

/// What the services and handlers of one test did, in order.
const Events = struct {
    text: [256]u8 = undefined,
    length: usize = 0,

    fn add(self: *Events, event: []const u8) void {
        @memcpy(self.text[self.length..][0..event.len], event);
        self.length += event.len;
        self.text[self.length] = ' ';
        self.length += 1;
    }

    fn slice(self: *const Events) []const u8 {
        return self.text[0..self.length];
    }
};

const Probe = struct {
    events: *Events,
    name: []const u8,
    fails: bool = false,
    entered: std.atomic.Value(bool) = .init(false),
    calls: i64 = 0,

    fn start(context: *anyopaque) anyerror!void {
        const self: *Probe = @ptrCast(@alignCast(context));
        if (self.fails) return error.Unavailable;
        self.events.add(self.name);
    }

    fn stop(context: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.events.add("-");
        self.events.add(self.name);
    }

    fn service(self: *Probe) server.Service {
        return .{ .name = self.name, .context = self, .start = start, .stop = stop };
    }
};

fn greet(ctx: *server.RouteContext) anyerror!void {
    const self: *Probe = @ptrCast(@alignCast(ctx.context.?));
    try ctx.respond(.ok, "text/plain", self.name);
}

fn slow(ctx: *server.RouteContext) anyerror!void {
    const self: *Probe = @ptrCast(@alignCast(ctx.context.?));
    self.entered.store(true, .release);
    _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 300 * std.time.ns_per_ms }, null);
    self.events.add("handled");
    try ctx.respond(.ok, "text/plain", "finished");
}

fn count(ctx: *engine.Context) anyerror!void {
    const self: *Probe = @ptrCast(@alignCast(ctx.state.?));
    self.calls += 1;
    try ctx.set("calls", .{ .integer = self.calls });
}

fn environment(a: std.mem.Allocator, port: []const u8) !Environment {
    const db = fixture.options();
    var map: Environment = .empty;
    try map.put(a, "PG_GQL_DB_HOST", db.host);
    try map.put(a, "PG_GQL_DB_PORT", try std.fmt.allocPrint(a, "{d}", .{db.port}));
    try map.put(a, "PG_GQL_DB_USER", db.user);
    try map.put(a, "PG_GQL_DB_PASSWORD", db.password);
    try map.put(a, "PG_GQL_DB_NAME", db.database);
    try map.put(a, "PG_GQL_ADMIN_SECRET", "app-secret");
    try map.put(a, "PG_GQL_TRACKED_TABLES", "artist");
    try map.put(a, "PG_GQL_LISTEN_PORT", port);
    try map.put(a, "PG_GQL_HTTP_WORKERS", "2");
    return map;
}

fn portOf(running: *const server.Server) u16 {
    return running.listener.?.socket.address.getPort();
}

/// One request, returning the whole response.
fn send(a: std.mem.Allocator, io: std.Io, port: u16, method: []const u8, path: []const u8, body: []const u8) ![]u8 {
    return exchange(a, io, port, method, path, "x-hasura-admin-secret: app-secret\r\n", body);
}

fn exchange(a: std.mem.Allocator, io: std.Io, port: u16, method: []const u8, path: []const u8, headers: []const u8, body: []const u8) ![]u8 {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.print(
        "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nContent-Type: application/json\r\n" ++
            "{s}Content-Length: {d}\r\n\r\n{s}",
        .{ method, path, headers, body.len, body },
    );
    try writer.interface.flush();
    var read_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    return reader.interface.allocRemaining(a, .limited(16 * 1024));
}

fn expectContains(response: []const u8, wanted: []const u8) !void {
    if (std.mem.indexOf(u8, response, wanted) != null) return;
    std.debug.print("expected {s} in:\n{s}\n", .{ wanted, response });
    return error.UnexpectedResponse;
}

test "lifecycle: two applications in one process share nothing" {
    const allocator = std.testing.allocator;
    if (fixture.options().ssl_root_cert != null) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var events: Events = .{};
    var first: Probe = .{ .events = &events, .name = "first" };
    var second: Probe = .{ .events = &events, .name = "second" };
    const commands = [_]engine.Command{.{
        .name = "countCall",
        .result = &.{.{ .name = "calls", .type = .Int }},
        .state = &first,
        .run = count,
    }};
    const first_env = try environment(a, "0");
    const second_env = try environment(a, "0");
    const one = (try server.Server.start(allocator, .{
        .environment = &first_env,
        .modules = &.{.{ .id = "counting", .commands = &commands }},
        .routes = &.{.{ .method = .POST, .path = "/hooks/one", .context = &first, .handler = greet }},
        .services = &.{first.service()},
    })).?;
    defer one.stop();
    const two = (try server.Server.start(allocator, .{
        .environment = &second_env,
        .routes = &.{.{ .method = .POST, .path = "/hooks/two", .context = &second, .handler = greet }},
        .services = &.{second.service()},
    })).?;
    defer two.stop();

    const mutation = "{\"query\":\"mutation{countCall{calls}}\"}";
    try expectContains(try send(a, io, portOf(one), "POST", "/graphql", mutation), "\"calls\":1");
    try expectContains(try send(a, io, portOf(two), "POST", "/graphql", mutation), "\"errors\"");
    try expectContains(try send(a, io, portOf(one), "POST", "/hooks/one", "{}"), "first");
    try expectContains(try send(a, io, portOf(two), "POST", "/hooks/two", "{}"), "second");
    try expectContains(try send(a, io, portOf(two), "POST", "/hooks/one", "{}"), "404 Not Found");
    try std.testing.expectEqual(@as(i64, 1), first.calls);
}

test "lifecycle: a failed start stops what started, in reverse order" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var events: Events = .{};
    var database: Probe = .{ .events = &events, .name = "a" };
    var mailer: Probe = .{ .events = &events, .name = "b" };
    var broken: Probe = .{ .events = &events, .name = "c", .fails = true };
    const env = try environment(a, "0");
    try std.testing.expectError(error.Unavailable, server.Server.start(allocator, .{
        .environment = &env,
        .services = &.{ database.service(), mailer.service(), broken.service() },
    }));
    try std.testing.expectEqualStrings("a b - b - a ", events.slice());

    // A later step failing, here the listener, unwinds the services too.
    events = .{};
    const holder = (try server.Server.start(allocator, .{ .environment = &env })).?;
    defer holder.stop();
    const taken = try environment(a, try std.fmt.allocPrint(a, "{d}", .{portOf(holder)}));
    try std.testing.expectError(error.AddressInUse, server.Server.start(allocator, .{
        .environment = &taken,
        .services = &.{database.service()},
    }));
    try std.testing.expectEqualStrings("a - a ", events.slice());

    try std.testing.expectError(error.ReservedRoute, server.Server.start(allocator, .{
        .environment = &env,
        .routes = &.{.{ .method = .POST, .path = "/graphql", .handler = greet }},
    }));
}

test "lifecycle: stopping finishes the request in progress before its services" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var events: Events = .{};
    var probe: Probe = .{ .events = &events, .name = "s" };
    const env = try environment(a, "0");
    const running = (try server.Server.start(allocator, .{
        .environment = &env,
        .routes = &.{.{ .method = .POST, .path = "/slow", .context = &probe, .handler = slow }},
        .services = &.{probe.service()},
    })).?;
    const port = portOf(running);

    var request_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer request_arena.deinit();
    var pending = try io.concurrent(send, .{ request_arena.allocator(), io, port, "POST", "/slow", "{}" });
    while (!probe.entered.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    running.stop();

    try std.testing.expectEqualStrings("s handled - s ", events.slice());
    try expectContains(try pending.await(io), "finished");
    try std.testing.expectError(error.ConnectionRefused, send(a, io, port, "POST", "/slow", "{}"));
}

test "lifecycle: a REST-only application opens no GraphQL endpoint" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var events: Events = .{};
    var probe: Probe = .{ .events = &events, .name = "r" };
    const env = try environment(a, "0");
    const running = (try server.Server.start(allocator, .{
        .environment = &env,
        .graphql = false,
        .modules = &.{.{ .id = "counting", .commands = &.{.{
            .name = "countCall",
            .result = &.{.{ .name = "calls", .type = .Int }},
            .state = &probe,
            .graphql = false,
            .rest = .{ .path = "/api/v1/calls" },
            .run = count,
        }} }},
    })).?;
    defer running.stop();
    const port = portOf(running);

    try expectContains(try send(a, io, port, "POST", "/api/v1/calls", "{}"), "{\"calls\":1}");
    try expectContains(try send(a, io, port, "POST", "/graphql", "{\"query\":\"{__typename}\"}"), "404 Not Found");
    try expectContains(try send(a, io, port, "POST", "/v1/graphql", "{\"query\":\"{__typename}\"}"), "404 Not Found");
    try expectContains(try send(a, io, port, "GET", "/api/v1/calls", ""), "405 Method Not Allowed");
    try std.testing.expectEqual(@as(i64, 1), probe.calls);
}

const jwt_key = "test-signing-key-of-32-bytes-or-more";

fn token(a: std.mem.Allocator, subject: []const u8, extra_claims: []const u8) ![]u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
    const payload = try std.fmt.allocPrint(a,
        \\{{"iss":"idp","aud":"shop","sub":"{s}","exp":4102444800,"https://hasura.io/jwt/claims":{{"x-hasura-default-role":"member","x-hasura-allowed-roles":["member"]{s}}}}}
    , .{ subject, extra_claims });
    var signing: std.ArrayListUnmanaged(u8) = .empty;
    for ([_][]const u8{ "{\"alg\":\"HS256\"}", payload }, 0..) |part, index| {
        const encoded = try a.alloc(u8, encoder.calcSize(part.len));
        if (index != 0) try signing.append(a, '.');
        try signing.appendSlice(a, encoder.encode(encoded, part));
    }
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, signing.items, jwt_key);
    var signature: [encoder.calcSize(Hmac.mac_length)]u8 = undefined;
    return std.fmt.allocPrint(a, "{s}.{s}", .{ signing.items, encoder.encode(&signature, &mac) });
}

/// A directory that can be switched off.
const Outage = struct {
    inner: engine.tenancy.Directory,
    down: std.atomic.Value(bool) = .init(false),

    fn resolve(context: *anyopaque, arena: std.mem.Allocator, query: engine.tenancy.Query) engine.tenancy.ResolveError!engine.tenancy.Placement {
        const self: *Outage = @ptrCast(@alignCast(context));
        if (self.down.load(.acquire)) return error.Unavailable;
        return self.inner.resolveFn(self.inner.context, arena, query);
    }
};

fn whoami(ctx: *engine.Context) anyerror!void {
    try ctx.set("tenant", .{ .string = ctx.tenant.? });
}

test "tenancy: only a pinned member reaches a connection, over every HTTP binding" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "metadata.json", .data =
        \\{"version":1,"tables":["artist"],"roles":[{"name":"member","select":[{"collection":"artist","columns":["artist_id","name"]}]}]}
    });
    var env = try environment(a, "0");
    _ = env.swapRemove("PG_GQL_TRACKED_TABLES");
    try env.put(a, "PG_GQL_METADATA_FILE", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/metadata.json", .{tmp.sub_path}));
    try env.put(a, "PG_GQL_JWT_HS256_KEY", jwt_key);
    try env.put(a, "PG_GQL_JWT_ISSUER", "idp");
    try env.put(a, "PG_GQL_JWT_AUDIENCE", "shop");
    try env.put(a, "PG_GQL_POOL_SIZE", "1");
    try env.put(a, "PG_GQL_POOL_WAIT_MS", "100");

    var tenancy = try engine.tenancy.Manifest.parse(a,
        \\{"project":"shop","serves":"north","tenants":[{"id":"north","target":"db-n","epoch":1}],
        \\ "members":[{"issuer":"idp","subject":"ann","tenant":"north","roles":["member"]},
        \\            {"issuer":"idp","subject":"sus","tenant":"north","roles":["member"],"suspended":true}]}
    );
    var outage: Outage = .{ .inner = tenancy.directory };
    tenancy.directory = .{ .context = &outage, .resolveFn = Outage.resolve };

    // Tenants need a verifiable identity.
    var unsigned = try environment(a, "0");
    try std.testing.expectError(error.TenancyRequiresJwt, server.Server.start(allocator, .{ .environment = &unsigned, .tenancy = tenancy }));

    const running = (try server.Server.start(allocator, .{
        .environment = &env,
        .tenancy = tenancy,
        .modules = &.{.{ .id = "who", .commands = &.{.{
            .name = "whoami",
            .result = &.{.{ .name = "tenant", .type = .String }},
            .roles = &.{"member"},
            .rest = .{ .path = "/api/v1/whoami" },
            .run = whoami,
        }} }},
    })).?;
    defer running.stop();
    const port = portOf(running);
    const ann = try token(a, "ann", "");
    const read = "{\"query\":\"{artist(limit:1){name}}\"}";
    const who = "{\"query\":\"mutation{whoami{tenant}}\"}";

    try expectContains(try sendBearer(a, io, port, "/graphql", ann, read), "\"artist\"");
    try expectContains(try sendBearer(a, io, port, "/graphql", ann, who), "\"tenant\":\"north\"");
    try expectContains(try sendBearer(a, io, port, "/api/v1/whoami", ann, "{}"), "{\"tenant\":\"north\"}");

    // With the only connection taken, a refusal still answers at once.
    var lease = try running.pool.acquire(io);
    defer lease.release(io);
    const Refusal = struct { token: []const u8, status: []const u8 };
    for ([_]Refusal{
        .{ .token = try token(a, "sus", ""), .status = "403 Forbidden" },
        .{ .token = try token(a, "nobody", ""), .status = "403 Forbidden" },
        .{ .token = try token(a, "ann", ",\"x-hasura-tenant-id\":\"south\""), .status = "403 Forbidden" },
        .{ .token = try token(a, "ann", ",\"x-hasura-tenant-id\":[\"north\"]"), .status = "403 Forbidden" },
        .{ .token = try token(a, "", ""), .status = "401 Unauthorized" },
    }) |refusal| {
        try expectContains(try sendBearer(a, io, port, "/graphql", refusal.token, read), refusal.status);
        try expectContains(try sendBearer(a, io, port, "/api/v1/whoami", refusal.token, "{}"), refusal.status);
    }
    // An admin secret, with or without headers naming a tenant, is no member.
    try expectContains(try send(a, io, port, "POST", "/graphql", read), "401 Unauthorized");
    try expectContains(try send(a, io, port, "POST", "/api/v1/whoami", "{}"), "401 Unauthorized");
    outage.down.store(true, .release);
    try expectContains(try sendBearer(a, io, port, "/graphql", ann, read), "503 Service Unavailable");
    try expectContains(try sendBearer(a, io, port, "/api/v1/whoami", ann, "{}"), "tenant_unavailable");
}

/// A bearer request that also claims another tenant in a header.
fn sendBearer(a: std.mem.Allocator, io: std.Io, port: u16, path: []const u8, bearer: []const u8, body: []const u8) ![]u8 {
    const headers = try std.fmt.allocPrint(a, "Authorization: Bearer {s}\r\nx-hasura-tenant-id: south\r\n", .{bearer});
    return exchange(a, io, port, "POST", path, headers, body);
}

/// An exporter that can hang or fail.
const Collector = struct {
    received: std.atomic.Value(usize) = .init(0),
    hang: std.atomic.Value(bool) = .init(false),
    fail: std.atomic.Value(bool) = .init(false),
    last: server.Event = undefined,

    fn @"export"(context: *anyopaque, events: []const server.Event) anyerror!void {
        const self: *Collector = @ptrCast(@alignCast(context));
        while (self.hang.load(.acquire)) _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms }, null);
        if (self.fail.load(.acquire)) return error.CollectorDown;
        self.last = events[events.len - 1];
        _ = self.received.fetchAdd(events.len, .release);
    }
};

fn divide(ctx: *engine.Context) anyerror!void {
    var result = try ctx.query("SELECT 1/0", &.{});
    result.deinit();
    try ctx.set("value", .{ .integer = 0 });
}

test "telemetry: events correlate a failure, and a dead exporter costs only events" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = try environment(a, "0");
    try env.put(a, "PG_GQL_TELEMETRY_QUEUE", "2");
    var collector: Collector = .{};
    const running = (try server.Server.start(allocator, .{
        .environment = &env,
        .observer = .{ .context = &collector, .exportFn = Collector.@"export" },
        .modules = &.{.{ .id = "math", .commands = &.{.{
            .name = "divide",
            .result = &.{.{ .name = "value", .type = .Int }},
            .rest = .{ .path = "/api/v1/divide" },
            .run = divide,
        }} }},
    })).?;
    var stopped = false;
    defer if (!stopped) running.stop();
    const port = portOf(running);

    const response = try send(a, io, port, "POST", "/api/v1/divide", "{}");
    try expectContains(response, "500 Internal Server Error");
    while (collector.received.load(.acquire) == 0) try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    const event = collector.last;
    try expectContains(response, &event.trace_id);
    try std.testing.expectEqualStrings("22012", &event.sqlstate.?);
    try std.testing.expectEqualStrings("divide", event.operation);
    try std.testing.expectEqual(@as(u16, 500), event.status);
    try std.testing.expectEqual(.rest, event.route);

    collector.hang.store(true, .release);
    for (0..8) |_| {
        try expectContains(try send(a, io, port, "POST", "/graphql", "{\"query\":\"{nothing}\"}"), "200 OK");
    }
    try std.testing.expect(running.metrics.telemetry_dropped.load(.monotonic) > 0);
    collector.fail.store(true, .release);
    collector.hang.store(false, .release);
    try expectContains(try send(a, io, port, "GET", "/healthz", ""), "200 OK");
    while (running.metrics.telemetry_failures.load(.monotonic) == 0) try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    running.stop();
    stopped = true;
}
