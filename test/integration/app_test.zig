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

fn mark(ctx: *engine.Context) anyerror!void {
    try ctx.precondition(.{ .calls = 0 });
    try count(ctx);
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
    // Each command POST is a new intent, so it gets a key no earlier run used.
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const key = if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, path, "/api/v1/"))
        try std.fmt.allocPrint(a, "Idempotency-Key: {s}\r\n", .{&std.fmt.bytesToHex(nonce, .lower)})
    else
        "";
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.print(
        "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nContent-Type: application/json\r\n" ++
            "{s}{s}Content-Length: {d}\r\n\r\n{s}",
        .{ method, path, headers, key, body.len, body },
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
    try fixture.bind(std.testing.allocator);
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
    try expectContains(try send(a, io, portOf(one), "POST", "/v1/graphql", mutation), "\"calls\":1");
    try expectContains(try send(a, io, portOf(two), "POST", "/v1/graphql", mutation), "\"errors\"");
    try expectContains(try send(a, io, portOf(one), "POST", "/hooks/one", "{}"), "first");
    try expectContains(try send(a, io, portOf(two), "POST", "/hooks/two", "{}"), "second");
    try expectContains(try send(a, io, portOf(two), "POST", "/hooks/one", "{}"), "404 Not Found");
    try std.testing.expectEqual(@as(i64, 1), first.calls);
}

test "lifecycle: a failed start stops what started, in reverse order" {
    try fixture.bind(std.testing.allocator);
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
    // Nothing it started runs on: the threads wake every 200 ms.
    try std.Io.sleep(std.testing.io, .fromMilliseconds(500), .awake);

    try std.testing.expectError(error.ReservedRoute, server.Server.start(allocator, .{
        .environment = &env,
        .routes = &.{.{ .method = .POST, .path = "/graphql", .handler = greet }},
    }));
}

test "lifecycle: stopping finishes the request in progress before its services" {
    try fixture.bind(std.testing.allocator);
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
    try fixture.bind(std.testing.allocator);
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
        .modules = &.{.{ .id = "counting", .commands = &.{ .{
            .name = "countCall",
            .result = &.{.{ .name = "calls", .type = .Int }},
            .state = &probe,
            .graphql = false,
            .rest = .{ .path = "/api/v1/calls" },
            .run = count,
        }, .{
            .name = "replaceMark",
            .arguments = &.{ .{ .name = "id", .type = .Int }, .{ .name = "label", .type = .String } },
            .result = &.{.{ .name = "calls", .type = .Int }},
            .state = &probe,
            .graphql = false,
            .rest = .{ .method = .PUT, .path = "/api/v1/marks/{id}" },
            .run = mark,
        }, .{
            .name = "carelessMark",
            .arguments = &.{.{ .name = "id", .type = .Int }},
            .result = &.{.{ .name = "calls", .type = .Int }},
            .state = &probe,
            .graphql = false,
            .rest = .{ .method = .PUT, .path = "/api/v1/careless/{id}" },
            .run = count,
        }, .{
            .name = "dropMark",
            .arguments = &.{.{ .name = "id", .type = .Int }},
            .result = &.{.{ .name = "calls", .type = .Int }},
            .state = &probe,
            .graphql = false,
            .rest = .{ .method = .DELETE, .path = "/api/v1/marks/{id}", .status = .no_content },
            .run = mark,
        } } }},
    })).?;
    defer running.stop();
    const port = portOf(running);

    try expectContains(try send(a, io, port, "POST", "/api/v1/calls", "{}"), "{\"calls\":1}");
    try expectContains(try send(a, io, port, "POST", "/graphql", "{\"query\":\"{__typename}\"}"), "404 Not Found");
    try expectContains(try send(a, io, port, "POST", "/v1/graphql", "{\"query\":\"{__typename}\"}"), "404 Not Found");
    try expectContains(try send(a, io, port, "GET", "/api/v1/calls", ""), "405 Method Not Allowed");
    try std.testing.expectEqual(@as(i64, 1), probe.calls);

    // PUT takes the rest of its input from the body, DELETE answers nothing.
    const seen = "x-hasura-admin-secret: app-secret\r\nIf-Match: *\r\n";
    try expectContains(try send(a, io, port, "PUT", "/api/v1/marks/7", "{\"label\":\"a\"}"), "428 ");
    try expectContains(try exchange(a, io, port, "PUT", "/api/v1/marks/7", seen, "{\"label\":\"a\"}"), "{\"calls\":2}");
    try expectContains(try exchange(a, io, port, "PUT", "/api/v1/marks/7", seen, "{\"id\":8,\"label\":\"a\"}"), "422 ");
    // A handler that never looks at the version does not get to write.
    try expectContains(try exchange(a, io, port, "PUT", "/api/v1/careless/7", seen, "{}"), "500 ");
    const dropped = try exchange(a, io, port, "DELETE", "/api/v1/marks/7", seen, "");
    try expectContains(dropped, "204 No Content");
    try std.testing.expect(std.mem.endsWith(u8, dropped, "\r\n\r\n"));
    try expectContains(try send(a, io, port, "OPTIONS", "/api/v1/marks/7", ""), "allow: PUT, DELETE, OPTIONS");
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
        \\{"project":"fixture","isolation":"database","serves":"north","tenants":[{"id":"north","target":"main","epoch":1}],
        \\ "members":[{"issuer":"idp","subject":"ann","tenant":"north","roles":["member"]},
        \\            {"issuer":"idp","subject":"sus","tenant":"north","roles":["member"],"suspended":true}]}
    );
    var outage: Outage = .{ .inner = tenancy.directory };
    tenancy.directory = .{ .context = &outage, .resolveFn = Outage.resolve };

    // Tenants need a verifiable identity.
    var unsigned = try environment(a, "0");
    try std.testing.expectError(error.TenancyRequiresJwt, server.Server.start(allocator, .{ .environment = &unsigned, .tenancy = tenancy }));

    // Nor will it serve a database no project has been bound to.
    const database = try fixture.connect(allocator);
    defer database.close();
    try database.script("DROP SCHEMA IF EXISTS pggql_control CASCADE");
    try std.testing.expectError(error.ProjectNotSetUp, server.Server.start(allocator, .{ .environment = &env, .tenancy = tenancy }));
    var untenanted = try environment(a, "0");
    try std.testing.expectError(error.ProjectNotSetUp, server.Server.start(allocator, .{ .environment = &untenanted }));
    try fixture.bind(allocator);
    // A misspelled setting or a second source of membership is not ignored.
    try env.put(a, "PG_GQL_STATEMENT_TIMEOUT", "0");
    try std.testing.expectError(error.UnknownSetting, server.Server.start(allocator, .{ .environment = &env, .tenancy = tenancy }));
    _ = env.swapRemove("PG_GQL_STATEMENT_TIMEOUT");
    try env.put(a, "PG_GQL_TENANCY_PATH", "other.json");
    try std.testing.expectError(error.ConflictingTenancyConfiguration, server.Server.start(allocator, .{ .environment = &env, .tenancy = tenancy }));
    _ = env.swapRemove("PG_GQL_TENANCY_PATH");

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

    try expectContains(try sendBearer(a, io, port, "/v1/graphql", ann, read), "\"artist\"");
    try expectContains(try sendBearer(a, io, port, "/v1/graphql", ann, who), "\"tenant\":\"north\"");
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
        try expectContains(try sendBearer(a, io, port, "/v1/graphql", refusal.token, read), refusal.status);
        try expectContains(try sendBearer(a, io, port, "/api/v1/whoami", refusal.token, "{}"), refusal.status);
    }
    // An admin secret, with or without headers naming a tenant, is no member.
    try expectContains(try send(a, io, port, "POST", "/v1/graphql", read), "401 Unauthorized");
    try expectContains(try send(a, io, port, "POST", "/api/v1/whoami", "{}"), "401 Unauthorized");
    outage.down.store(true, .release);
    try expectContains(try sendBearer(a, io, port, "/v1/graphql", ann, read), "503 Service Unavailable");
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
    try fixture.bind(std.testing.allocator);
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
        try expectContains(try send(a, io, port, "POST", "/v1/graphql", "{\"query\":\"{nothing}\"}"), "200 OK");
    }
    try std.testing.expect(running.metrics.telemetry_dropped.load(.monotonic) > 0);
    collector.fail.store(true, .release);
    collector.hang.store(false, .release);
    try expectContains(try send(a, io, port, "GET", "/healthz", ""), "200 OK");
    while (running.metrics.telemetry_failures.load(.monotonic) == 0) try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    running.stop();
    stopped = true;
}

/// Keeps its request open until released.
const Hold = struct {
    entered: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),

    fn run(ctx: *engine.Context) anyerror!void {
        const self: *Hold = @ptrCast(@alignCast(ctx.state.?));
        self.entered.store(true, .release);
        while (!self.released.load(.acquire)) pause();
        try ctx.set("done", .{ .bool = true });
    }

    fn pause() void {
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms }, null);
    }
};

fn sql(allocator: std.mem.Allocator, statement: []const u8) !void {
    const connection = try pg_gql.pg_wire.Connection.connect(allocator, fixture.options());
    defer connection.close();
    var result = try connection.query(statement, &.{});
    result.deinit();
}

fn probeMetadata(a: std.mem.Allocator, roles: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"version\":1,\"tables\":[\"revision_probe\"],\"roles\":[{s}]}}", .{roles});
}

const reader_both = "{\"name\":\"reader\",\"select\":[{\"collection\":\"revision_probe\",\"columns\":[\"id\",\"name\"]}]}";
const reader_id = "{\"name\":\"reader\",\"select\":[{\"collection\":\"revision_probe\",\"columns\":[\"id\"]}]}";

fn revisionOf(response: []const u8) ![]const u8 {
    const marker = "\"revision\":\"";
    const start = (std.mem.indexOf(u8, response, marker) orelse return error.NoRevision) + marker.len;
    return response[start..][0..64];
}

fn publishRequest(a: std.mem.Allocator, io: std.Io, port: u16, expected: []const u8, metadata: []const u8) ![]u8 {
    const body = try std.fmt.allocPrint(a, "{{\"expected\":\"{s}\",\"metadata\":{s}}}", .{ expected, metadata });
    return send(a, io, port, "POST", "/revision", body);
}

const Racer = struct {
    running: *server.Server,
    io: std.Io,
    expected: []const u8,
    metadata: []const u8,
    outcome: anyerror!void = {},

    fn publish(self: *Racer) void {
        if (self.running.activate(self.io, self.expected, self.metadata)) |_| {} else |err| self.outcome = err;
    }
};

test "revisions: activation is compare-and-swap, atomic and bounded" {
    try fixture.bind(std.testing.allocator);
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    try sql(allocator, "DROP TABLE IF EXISTS revision_probe");
    try sql(allocator, "CREATE TABLE revision_probe (id integer PRIMARY KEY, name text)");
    defer sql(allocator, "DROP TABLE IF EXISTS revision_probe") catch {};
    try sql(allocator, "INSERT INTO revision_probe VALUES (1, 'kept')");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "metadata.json", .data = try probeMetadata(a, reader_both) });
    var env = try environment(a, "0");
    _ = env.swapRemove("PG_GQL_TRACKED_TABLES");
    try env.put(a, "PG_GQL_METADATA_FILE", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/metadata.json", .{tmp.sub_path}));
    try env.put(a, "PG_GQL_MANAGEMENT_PORT", "0");

    var hold: Hold = .{};
    const modules: []const engine.Module = &.{.{ .id = "holding", .commands = &.{.{
        .name = "hold",
        .kind = .query,
        .result = &.{.{ .name = "done", .type = .Boolean }},
        .state = &hold,
        .run = Hold.run,
    }} }};
    const running = (try server.Server.start(allocator, .{ .environment = &env, .modules = modules })).?;
    defer running.stop();
    // A failed assertion must not leave the held request running.
    defer hold.released.store(true, .release);
    const port = portOf(running);
    const manage = running.management_listener.?.socket.address.getPort();
    const reader = "x-hasura-admin-secret: app-secret\r\nx-hasura-role: reader\r\n";
    const names = "{\"query\":\"{revision_probe{id name}}\"}";
    const ids = "{\"query\":\"{revision_probe{id}}\"}";

    // Only the operator sees revisions, and only on the management listener.
    try expectContains(try send(a, io, port, "GET", "/revision", ""), "404 Not Found");
    try expectContains(try exchange(a, io, manage, "GET", "/revision", "", ""), "401 Unauthorized");
    try expectContains(try exchange(a, io, manage, "GET", "/revision", reader, ""), "401 Unauthorized");
    const first = try send(a, io, manage, "GET", "/revision", "");
    try expectContains(first, "\"drift\":\"none\"");
    const one = try revisionOf(first);

    // A stale or broken candidate changes nothing.
    try expectContains(try publishRequest(a, io, manage, &@as([64]u8, @splat('0')), try probeMetadata(a, reader_id)), "RevisionConflict");
    const broken = "{\"name\":\"reader\",\"select\":[{\"collection\":\"revision_probe\",\"columns\":[\"absent\"]}]}";
    try expectContains(try publishRequest(a, io, manage, one, try probeMetadata(a, broken)), "InvalidGrant");
    try expectContains(try exchange(a, io, port, "POST", "/v1/graphql", reader, names), "\"name\":\"kept\"");
    try expectContains(try send(a, io, manage, "GET", "/revision", ""), one);

    // A slow request keeps the revision it started under.
    const Slow = struct {
        fn run(shared_io: std.Io, public: u16, response: *[512]u8, length: *usize) void {
            var own = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer own.deinit();
            const text = send(own.allocator(), shared_io, public, "POST", "/v1/graphql", "{\"query\":\"{hold{done}}\"}") catch return;
            length.* = @min(text.len, response.len);
            @memcpy(response[0..length.*], text[0..length.*]);
        }
    };
    var held: [512]u8 = undefined;
    var held_length: usize = 0;
    const slow_request = try std.Thread.spawn(.{}, Slow.run, .{ io, port, &held, &held_length });
    var joined = false;
    defer if (!joined) {
        hold.released.store(true, .release);
        slow_request.join();
    };
    while (!hold.entered.load(.acquire)) Hold.pause();

    const narrowed = try publishRequest(a, io, manage, one, try probeMetadata(a, reader_id));
    try expectContains(narrowed, "\"draining\":true");
    const two = try revisionOf(narrowed);
    // New requests see the narrowed role at once.
    try expectContains(try exchange(a, io, port, "POST", "/v1/graphql", reader, names), "\"errors\"");
    try expectContains(try exchange(a, io, port, "POST", "/v1/graphql", reader, ids), "\"id\":1");
    // Old revisions do not pile up behind a slow request.
    try expectContains(try publishRequest(a, io, manage, two, try probeMetadata(a, reader_both)), "RevisionDraining");
    hold.released.store(true, .release);
    slow_request.join();
    joined = true;
    try expectContains(held[0..held_length], "\"done\":true");
    // The reply precedes the release of the pin by a moment.
    var attempts: usize = 0;
    while (running.revisions.status(io).draining and attempts < 400) : (attempts += 1) Hold.pause();
    try expectContains(try send(a, io, manage, "GET", "/revision", ""), "\"draining\":false");

    // Revoking the role takes effect with the activation.
    const revoked = try publishRequest(a, io, manage, two, try probeMetadata(a, ""));
    const three = try revisionOf(revoked);
    try expectContains(try exchange(a, io, port, "POST", "/v1/graphql", reader, ids), "403 Forbidden");

    // What was activated is what a restart serves.
    const restarted = (try server.Server.start(allocator, .{ .environment = &env, .modules = modules })).?;
    try std.testing.expectEqualStrings(three, &restarted.revisions.status(io).revision);
    restarted.stop();

    // Two publishers of the same revision: one wins.
    var racers = [_]Racer{
        .{ .running = running, .io = io, .expected = three, .metadata = try probeMetadata(a, reader_both) },
        .{ .running = running, .io = io, .expected = three, .metadata = try probeMetadata(a, reader_id) },
    };
    const threads = [_]std.Thread{
        try std.Thread.spawn(.{}, Racer.publish, .{&racers[0]}),
        try std.Thread.spawn(.{}, Racer.publish, .{&racers[1]}),
    };
    for (threads) |thread| thread.join();
    var lost: usize = 0;
    for (racers) |racer| racer.outcome catch |err| {
        try std.testing.expectEqual(error.RevisionConflict, err);
        lost += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), lost);

    // The database can move underneath an active revision.
    const four = try publishRequest(a, io, manage, &running.revisions.status(io).revision, try probeMetadata(a, reader_both));
    _ = try revisionOf(four);
    try sql(allocator, "ALTER TABLE revision_probe ADD COLUMN note text");
    try expectContains(try send(a, io, manage, "GET", "/revision", ""), "\"drift\":\"additive\"");
    try sql(allocator, "ALTER TABLE revision_probe DROP COLUMN name");
    try expectContains(try send(a, io, manage, "GET", "/revision", ""), "\"drift\":\"breaking\"");
    try expectContains(try publishRequest(a, io, manage, try revisionOf(four), try probeMetadata(a, reader_both)), "InvalidGrant");
}

test "endpoints: a stored operation behind a path is planned and authorized for its caller" {
    try fixture.bind(std.testing.allocator);
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    try sql(allocator, "DROP TABLE IF EXISTS endpoint_probe");
    try sql(allocator, "CREATE TABLE endpoint_probe (id integer PRIMARY KEY, owner integer NOT NULL, name text)");
    defer sql(allocator, "DROP TABLE IF EXISTS endpoint_probe") catch {};
    try sql(allocator, "INSERT INTO endpoint_probe VALUES (1, 1, 'mine'), (2, 2, 'theirs')");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "metadata.json", .data =
        \\{"version":1,"tables":["endpoint_probe"],"roles":[{"name":"owner","select":[
        \\ {"collection":"endpoint_probe","columns":["id","name"],"predicate":{"owner":{"_eq":{"session":"x-hasura-user-id"}}}}]}],
        \\ "endpoints":[
        \\ {"name":"one","method":"GET","path":"/api/v1/probe/{id}","query":"query($id: Int!) { endpoint_probe_by_pk(id: $id) { id name } }"},
        \\ {"name":"search","method":"GET","path":"/api/v1/probe","query":"query($name: String) { endpoint_probe(where: {name: {_eq: $name}}) { id } }"},
        \\ {"name":"rename","method":"PATCH","path":"/api/v1/probe/{id}","query":"mutation($id: Int!, $name: String!) { update_endpoint_probe(where: {id: {_eq: $id}}, _set: {name: $name}) { affected_rows } }"}]}
    });
    var env = try environment(a, "0");
    _ = env.swapRemove("PG_GQL_TRACKED_TABLES");
    try env.put(a, "PG_GQL_METADATA_FILE", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/metadata.json", .{tmp.sub_path}));
    try env.put(a, "PG_GQL_MANAGEMENT_PORT", "0");
    const running = (try server.Server.start(allocator, .{ .environment = &env })).?;
    defer running.stop();
    const port = portOf(running);
    const owner = "x-hasura-admin-secret: app-secret\r\nx-hasura-role: owner\r\nx-hasura-user-id: 1\r\n";
    const operator = "x-hasura-admin-secret: app-secret\r\n";

    // The row filter of the role applies, not the path.
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/probe/1", owner, ""), "{\"id\":1,\"name\":\"mine\"}");
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/probe/2", owner, ""), "404 Not Found");
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/probe/2", operator, ""), "theirs");
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/probe?name=theirs", owner, ""), "\r\n\r\n[]");
    // A filter value left out never widens the answer.
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/probe", owner, ""), "400 Bad Request");
    // Nothing answers where stored operations used to be.
    try expectContains(try exchange(a, io, port, "GET", "/api/rest/probe/1", operator, ""), "404 Not Found");
    for ([_][]const u8{
        "{\"query\":\"query($n: String) { endpoint_probe(where: {name: {_eq: $n}}) { id } }\"}",
        "{\"query\":\"query($n: String) { endpoint_probe(where: {_or: [{name: {_eq: $n}}]}) { id } }\"}",
        "{\"query\":\"query($n: String) { endpoint_probe(where: {name: {_eq: $n}}) { id } }\",\"variables\":{\"n\":null}}",
        "{\"query\":\"{ endpoint_probe(where: {name: {_eq: null}}) { id } }\"}",
        "{\"query\":\"query($c: String_comparison_exp) { endpoint_probe(where: {name: $c}) { id } }\"}",
    }) |body|
        try expectContains(try exchange(a, io, port, "POST", "/v1/graphql", owner, body), "\"errors\"");
    // An omitted whole filter still means no filter.
    try expectContains(try exchange(a, io, port, "POST", "/v1/graphql", owner, "{\"query\":\"query($w: endpoint_probe_bool_exp) { endpoint_probe(where: $w) { id } }\"}"), "{\"data\":{\"endpoint_probe\":[{\"id\":1}]}}");

    // Identity first, then the endpoint's callers, then the values.
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/probe/1", "", ""), "401 Unauthorized");
    try expectContains(try exchange(a, io, port, "PATCH", "/api/v1/probe/1", owner, "{\"name\":\"x\"}"), "403 Forbidden");
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/probe/one", owner, ""), "invalid_parameters");
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/probe/1?owner=2", owner, ""), "invalid_parameters");
    try expectContains(try exchange(a, io, port, "DELETE", "/api/v1/probe/1", operator, ""), "405 Method Not Allowed");
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/absent", operator, ""), "404 Not Found");
    try expectContains(try send(a, io, running.management_listener.?.socket.address.getPort(), "GET", "/api/v1/probe/1", ""), "404 Not Found");

    try expectContains(try exchange(a, io, port, "PATCH", "/api/v1/probe/1", operator, "{\"name\":\"renamed\"}"), "{\"affected_rows\":1}");
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/probe/1", owner, ""), "renamed");
    // A constraint failure is a problem, and writes nothing.
    try sql(allocator, "ALTER TABLE endpoint_probe ADD CHECK (name <> 'bad')");
    const refused = try exchange(a, io, port, "PATCH", "/api/v1/probe/1", operator, "{\"name\":\"bad\"}");
    try expectContains(refused, "409 Conflict");
    try expectContains(refused, "application/problem+json");
    try expectContains(try exchange(a, io, port, "GET", "/api/v1/probe/1", owner, ""), "renamed");
}
