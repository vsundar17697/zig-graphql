//! pg-gql-server: exposes the NDC HTTP surface (GET /capabilities, GET /schema,
//! POST /query, POST /mutation) and the GraphQL-client-compatible POST /graphql.
//!
//! Connects to Postgres through a fixed-size connection pool (see
//! docs/decisions/0015-connection-pool.md). Startup loads a schema snapshot
//! or discovers the catalog through one leased connection. The `SchemaModel`/`TypeSystem` are then
//! shared read-only across every request. A fixed HTTP worker pool and bounded
//! accept queue limit concurrently handled and pending connections.

const std = @import("std");
const pg_gql = @import("pg_gql");
const routes = @import("routes.zig");
const startup_policy = @import("startup_policy.zig");
const DeadlineReader = @import("deadline_reader.zig");
const DeadlineWriter = @import("deadline_writer.zig");

const ConnectionQueue = std.Io.Queue(std.Io.net.Stream);

fn positiveEnv(comptime T: type, name: [*:0]const u8, default: T) !T {
    const raw = std.c.getenv(name) orelse return default;
    const value = try std.fmt.parseInt(T, std.mem.span(raw), 10);
    if (value == 0) return error.InvalidPositiveConfiguration;
    return value;
}

fn getEnvOrDefault(allocator: std.mem.Allocator, name: [*:0]const u8, default: []const u8) ![]const u8 {
    if (std.c.getenv(name)) |value| return allocator.dupe(u8, std.mem.span(value));
    return allocator.dupe(u8, default);
}

/// A comma-separated list of exact table names in the current public schema.
fn trackedTables(allocator: std.mem.Allocator, raw: []const u8) !?[]const []const u8 {
    if (raw.len == 0) return null;
    var result: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer result.deinit(allocator);
    var entries = std.mem.splitScalar(u8, raw, ',');
    while (entries.next()) |entry| {
        const name = std.mem.trim(u8, entry, " \t\r\n");
        if (name.len == 0) return error.EmptyTrackedTable;
        try result.append(allocator, name);
    }
    return try result.toOwnedSlice(allocator);
}

fn loadMetadata(allocator: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, path: []const u8) !pg_gql.schema.metadata.Metadata {
    const json = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
    defer allocator.free(json);
    return pg_gql.schema.metadata.parse(arena, json);
}

fn jwtConfig() !?@import("jwt.zig").Config {
    const key = std.c.getenv("PG_GQL_JWT_HS256_KEY");
    const issuer = std.c.getenv("PG_GQL_JWT_ISSUER");
    const audience = std.c.getenv("PG_GQL_JWT_AUDIENCE");
    if (key == null and issuer == null and audience == null) return null;
    const config: @import("jwt.zig").Config = .{
        .key = std.mem.span(key orelse return error.IncompleteJwtConfiguration),
        .issuer = std.mem.span(issuer orelse return error.IncompleteJwtConfiguration),
        .audience = std.mem.span(audience orelse return error.IncompleteJwtConfiguration),
    };
    if (config.key.len < 32 or config.issuer.len == 0 or config.audience.len == 0) return error.InvalidJwtConfiguration;
    return config;
}

/// What an application adds to the stock server.
pub const Config = struct {
    /// Native commands, published next to the generated schema.
    modules: []const pg_gql.engine.Module = &.{},
};

/// Serves until the process is stopped. Configuration comes from the
/// `PG_GQL_*` environment variables.
pub fn run(app: Config) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const db_host = try getEnvOrDefault(allocator, "PG_GQL_DB_HOST", "127.0.0.1");
    defer allocator.free(db_host);
    const db_port_str = try getEnvOrDefault(allocator, "PG_GQL_DB_PORT", "55432");
    defer allocator.free(db_port_str);
    const db_user = try getEnvOrDefault(allocator, "PG_GQL_DB_USER", "pggql");
    defer allocator.free(db_user);
    const db_password = try getEnvOrDefault(allocator, "PG_GQL_DB_PASSWORD", "");
    defer allocator.free(db_password);
    const db_name = try getEnvOrDefault(allocator, "PG_GQL_DB_NAME", "pggql");
    defer allocator.free(db_name);
    const db_connect_timeout_str = try getEnvOrDefault(allocator, "PG_GQL_DB_CONNECT_TIMEOUT_SECONDS", "10");
    defer allocator.free(db_connect_timeout_str);
    const db_connect_timeout = try std.fmt.parseInt(u32, db_connect_timeout_str, 10);
    if (db_connect_timeout < 2) return error.InvalidDatabaseConnectTimeout;

    const listen_port_str = try getEnvOrDefault(allocator, "PG_GQL_LISTEN_PORT", "8080");
    defer allocator.free(listen_port_str);
    const pool_size_str = try getEnvOrDefault(allocator, "PG_GQL_POOL_SIZE", "5");
    defer allocator.free(pool_size_str);

    const tracked_table_names = try getEnvOrDefault(allocator, "PG_GQL_TRACKED_TABLES", "");
    defer allocator.free(tracked_table_names);
    const tracked_tables = try trackedTables(allocator, tracked_table_names);
    defer if (tracked_tables) |tables| allocator.free(tables);

    const metadata_path = try getEnvOrDefault(allocator, "PG_GQL_METADATA_FILE", "");
    defer allocator.free(metadata_path);
    if (metadata_path.len != 0 and tracked_tables != null) return error.ConflictingTrackingConfiguration;

    const snapshot_path = try getEnvOrDefault(allocator, "PG_GQL_SCHEMA_FILE", "");
    defer allocator.free(snapshot_path);
    const export_path = try getEnvOrDefault(allocator, "PG_GQL_EXPORT_SCHEMA_FILE", "");
    defer allocator.free(export_path);
    if (snapshot_path.len != 0 and export_path.len != 0) return error.ConflictingSchemaMode;

    const bind_host = try getEnvOrDefault(allocator, "PG_GQL_LISTEN_HOST", "127.0.0.1");
    defer allocator.free(bind_host);
    const admin_secret = if (std.c.getenv("PG_GQL_ADMIN_SECRET")) |value| blk: {
        const secret = std.mem.span(value);
        if (secret.len == 0) return error.EmptyAdminSecret;
        break :blk @import("admin_auth.zig").digest(secret);
    } else null;

    const anonymous_role_name = if (std.c.getenv("PG_GQL_UNAUTHORIZED_ROLE")) |name|
        std.mem.span(name)
    else
        null;
    if (anonymous_role_name != null and admin_secret == null) return error.AnonymousRoleRequiresAdminSecret;

    const jwt = try jwtConfig();
    if (jwt != null and admin_secret == null) return error.JwtRequiresAdminSecret;

    const dev_mode = if (std.c.getenv("PG_GQL_DEV_MODE")) |value| blk: {
        if (!std.mem.eql(u8, std.mem.span(value), "true")) return error.InvalidDevMode;
        break :blk true;
    } else false;
    // Exporting a snapshot opens no listener, so it needs no caller identity.
    if (export_path.len == 0) try startup_policy.checkAuth(admin_secret != null, dev_mode, bind_host);
    const cors_origins = if (std.c.getenv("PG_GQL_CORS_ORIGINS")) |value| std.mem.span(value) else "";
    try startup_policy.checkCorsOrigins(cors_origins);

    const management_port: ?u16 = if (std.c.getenv("PG_GQL_MANAGEMENT_PORT")) |value|
        try std.fmt.parseInt(u16, std.mem.span(value), 10)
    else
        null;
    const management_host = if (std.c.getenv("PG_GQL_MANAGEMENT_HOST")) |value| std.mem.span(value) else "127.0.0.1";
    const management_loopback = startup_policy.isLoopbackHost(management_host);
    if (management_port != null and !management_loopback and admin_secret == null)
        return error.ManagementListenerRequiresAdminSecret;

    const db_port = try std.fmt.parseInt(u16, db_port_str, 10);
    const listen_port = try std.fmt.parseInt(u16, listen_port_str, 10);
    const pool_size = try std.fmt.parseInt(usize, pool_size_str, 10);

    if (pool_size == 0) return error.InvalidPoolSize;
    const Options = pg_gql.pg_wire.Connection.Options;
    const requested_ssl_mode: ?Options.SslMode = if (std.c.getenv("PG_GQL_DB_SSLMODE")) |value|
        Options.SslMode.parse(std.mem.span(value)) orelse return error.InvalidDatabaseSslMode
    else
        null;
    const ssl_root_cert: ?[]const u8 = if (std.c.getenv("PG_GQL_DB_SSLROOTCERT")) |value| std.mem.span(value) else null;
    const ssl_mode = try startup_policy.databaseSslMode(
        db_host,
        if (std.c.getenv("PGHOSTADDR")) |value| std.mem.span(value) else null,
        requested_ssl_mode,
        ssl_root_cert,
    );
    const db_options = Options{
        .host = db_host,
        .port = db_port,
        .user = db_user,
        .password = db_password,
        .database = db_name,
        .connect_timeout_s = db_connect_timeout,
        .ssl_mode = ssl_mode,
        .ssl_root_cert = ssl_root_cert,
        // Always bounded: there is no "no timeout" setting.
        .statement_timeout_ms = try positiveEnv(u32, "PG_GQL_DB_STATEMENT_TIMEOUT_MS", 30_000),
        .max_result_bytes = try positiveEnv(u32, "PG_GQL_MAX_RESULT_BYTES", 32 * 1024 * 1024),
        .max_result_rows = try positiveEnv(u32, "PG_GQL_MAX_ROWS", 100_000),
    };

    var pool = pg_gql.pg_wire.Pool.init(allocator, db_options, pool_size);
    defer pool.deinit();
    pool.acquire_timeout_ms = try positiveEnv(u32, "PG_GQL_POOL_WAIT_MS", 5_000);

    var threaded: std.Io.Threaded = .init(allocator, .{});
    const io = threaded.io();

    var schema_arena = std.heap.ArenaAllocator.init(allocator);
    defer schema_arena.deinit();

    const metadata = if (metadata_path.len > 0)
        try loadMetadata(allocator, schema_arena.allocator(), io, metadata_path)
    else
        null;
    const schema_allocator = schema_arena.allocator();
    const tables = if (metadata) |config| config.tables else tracked_tables;
    const rows = if (snapshot_path.len != 0) blk: {
        const json = try std.Io.Dir.cwd().readFileAlloc(io, snapshot_path, allocator, .limited(pg_gql.schema.snapshot.max_bytes));
        defer allocator.free(json);
        break :blk try pg_gql.schema.snapshot.parse(schema_allocator, json);
    } else blk: {
        var lease = try pool.acquire(io);
        defer lease.release(io);
        break :blk try pg_gql.executor.introspectRowsWithScope(schema_allocator, lease.conn, tables != null);
    };
    const declarations = if (metadata) |config| config.roles else &.{};
    if (declarations.len > 0 and admin_secret == null and export_path.len == 0) return error.RolesRequireAdminSecret;
    // Built once at startup, never per request (see
    // docs/decisions/0013-graphql-type-system.md). Embedded hosts use the same call.
    var project = try pg_gql.engine.compileProject(schema_allocator, rows, tracked_tables, metadata);
    try project.publishCommands(schema_allocator, app.modules);
    const schema_model = project.model;
    const type_system = project.types;
    const roles = project.roles;
    std.log.info("loaded {d} collection(s) from {s}", .{ schema_model.collections.count(), if (snapshot_path.len != 0) "snapshot" else "PostgreSQL" });

    const anonymous_role = if (anonymous_role_name) |name| blk: {
        const role = roles.getPtr(name) orelse return error.UnknownAnonymousRole;
        if (role.claim_names.count() != 0) return error.AnonymousRoleRequiresSessionClaims;
        break :blk role;
    } else null;
    if (export_path.len != 0) {
        const json = try pg_gql.schema.snapshot.serialize(schema_allocator, rows, &schema_model);
        var file = try std.Io.Dir.cwd().createFileAtomic(io, export_path, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, json);
        try file.replace(io);
        std.log.info("exported schema snapshot to {s}", .{export_path});
        return;
    }

    var metrics: @import("metrics.zig").Metrics = .{};
    const ctx = routes.ServerContext{
        .metrics = &metrics,
        .pool = &pool,
        .schema_model = &schema_model,
        .type_system = &type_system,
        .admin_secret = admin_secret,
        .roles = roles,
        .commands = project.commands,
        .anonymous_role = anonymous_role,
        .jwt = jwt,
        .cors_origins = cors_origins,
        .request_timeout_ms = try positiveEnv(u32, "PG_GQL_REQUEST_TIMEOUT_MS", 30_000),
        .dev_mode = dev_mode,
    };
    var management_ctx = ctx;
    management_ctx.surface = .management;
    management_ctx.open_metrics = management_loopback;

    const bind_addr = try std.Io.net.IpAddress.parse(bind_host, listen_port);
    var server = try std.Io.net.IpAddress.listen(&bind_addr, io, .{ .reuse_address = true });
    defer server.deinit(io);

    const worker_count = try positiveEnv(u16, "PG_GQL_HTTP_WORKERS", 16);
    const queue_capacity = try positiveEnv(u16, "PG_GQL_HTTP_QUEUE_CAPACITY", 32);
    const idle_seconds = try positiveEnv(u16, "PG_GQL_HTTP_IDLE_TIMEOUT_SECONDS", 10);
    const idle_ms: i32 = @as(i32, idle_seconds) * 1000;
    const read_seconds = try positiveEnv(u16, "PG_GQL_HTTP_READ_TIMEOUT_SECONDS", 10);
    const read_ms = @as(i64, read_seconds) * 1000;
    const write_seconds = try positiveEnv(u16, "PG_GQL_HTTP_WRITE_TIMEOUT_SECONDS", 10);
    const write_ms = @as(i64, write_seconds) * 1000;
    const max_requests = try positiveEnv(u16, "PG_GQL_HTTP_MAX_REQUESTS_PER_CONNECTION", 32);

    const pending = try allocator.alloc(std.Io.net.Stream, queue_capacity);
    defer allocator.free(pending);
    var queue: ConnectionQueue = .init(pending);
    const workers = try allocator.alloc(std.Thread, worker_count);
    defer allocator.free(workers);
    var started: usize = 0;
    defer {
        queue.close(io);
        for (workers[0..started]) |thread| thread.join();
    }
    for (workers) |*worker| {
        worker.* = try std.Thread.spawn(.{}, connectionWorker, .{ allocator, &queue, &ctx, idle_ms, read_ms, write_ms, max_requests });
        started += 1;
    }

    var management_server: ?std.Io.net.Server = if (management_port) |port| blk: {
        const address = try std.Io.net.IpAddress.parse(management_host, port);
        break :blk try std.Io.net.IpAddress.listen(&address, io, .{ .reuse_address = true });
    } else null;
    defer if (management_server) |*listener| listener.deinit(io);
    if (management_server) |*listener| {
        // Its own thread, so diagnostics stay reachable when the public queue is full.
        const thread = try std.Thread.spawn(.{}, managementWorker, .{ allocator, listener, &management_ctx, idle_ms, read_ms, write_ms });
        thread.detach();
        std.log.info("management listener on {s}:{d}", .{ management_host, management_port.? });
    }

    std.log.info("pg-gql-server listening on {s}:{d} ({d} HTTP workers, {d} pending connections, pool size {d})", .{
        bind_host, listen_port, worker_count, queue_capacity, pool_size,
    });

    while (true) {
        const stream = server.accept(io) catch |err| {
            std.log.err("accept failed: {t}", .{err});
            continue;
        };

        _ = metrics.connections.fetchAdd(1, .monotonic);
        const queued = queue.put(io, &.{stream}, 0) catch |err| {
            stream.close(io);
            return err;
        };
        if (queued == 0) {
            _ = metrics.rejected.fetchAdd(1, .monotonic);
            stream.close(io);
        }
    }
}

fn connectionWorker(allocator: std.mem.Allocator, queue: *ConnectionQueue, ctx: *const routes.ServerContext, idle_ms: i32, read_ms: i64, write_ms: i64, max_requests: u16) void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    while (true) {
        const stream = queue.getOneUncancelable(io) catch return;
        defer stream.close(io);
        _ = ctx.metrics.active.fetchAdd(1, .monotonic);
        defer _ = ctx.metrics.active.fetchSub(1, .monotonic);

        handleConnection(allocator, io, stream, ctx, idle_ms, read_ms, write_ms, max_requests) catch |err| {
            if (err != error.HttpConnectionClosing) std.log.err("request handling failed trace={s}: {t}", .{ pg_gql.pg_wire.trace.id(), err });
        };
    }
}

/// One request per connection, served serially.
fn managementWorker(allocator: std.mem.Allocator, listener: *std.Io.net.Server, ctx: *const routes.ServerContext, idle_ms: i32, read_ms: i64, write_ms: i64) void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    while (true) {
        const stream = listener.accept(io) catch |err| {
            std.log.err("management accept failed: {t}", .{err});
            continue;
        };
        defer stream.close(io);
        _ = ctx.metrics.active.fetchAdd(1, .monotonic);
        defer _ = ctx.metrics.active.fetchSub(1, .monotonic);
        handleConnection(allocator, io, stream, ctx, idle_ms, read_ms, write_ms, 1) catch |err| {
            if (err != error.HttpConnectionClosing) std.log.err("management request failed: {t}", .{err});
        };
    }
}

fn handleConnection(
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    ctx: *const routes.ServerContext,
    idle_ms: i32,
    read_ms: i64,
    write_ms: i64,
    max_requests: u16,
) !void {
    try @import("socket_deadline.zig").setNonblocking(stream.socket.handle);
    var read_buf: [16 * 1024]u8 = undefined;
    var write_buf: [16 * 1024]u8 = undefined;
    var stream_reader = DeadlineReader.init(io, stream, &read_buf);
    var stream_writer = DeadlineWriter.init(io, stream.socket.handle, &write_buf, write_ms);

    var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);
    for (0..max_requests) |index| {
        if (stream_reader.interface.buffered().len == 0) {
            var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, idle_ms) == 0) return;
        }

        stream_reader.begin(read_ms);
        stream_writer.begin();
        var request = http_server.receiveHead() catch |err| {
            if (DeadlineReader.timedOut(&stream_reader.interface)) {
                _ = ctx.metrics.read_timeouts.fetchAdd(1, .monotonic);
                return;
            }
            return err;
        };
        _ = ctx.metrics.requests.fetchAdd(1, .monotonic);
        routes.beginRequest(io, request.head_buffer);
        if (index + 1 == max_requests) request.head.keep_alive = false;
        if (request.head.transfer_encoding != .none and request.head.content_length != null) {
            request.head.keep_alive = false;
            return routes.respondJson(&request, "{\"error\":\"ambiguous request body framing\"}", .bad_request);
        }
        routes.handle(allocator, io, &request, ctx) catch |err| {
            if (stream_writer.timed_out) {
                _ = ctx.metrics.write_timeouts.fetchAdd(1, .monotonic);
                return;
            }
            return err;
        };
        if (DeadlineReader.timedOut(&stream_reader.interface)) _ = ctx.metrics.read_timeouts.fetchAdd(1, .monotonic);
        if (!request.head.keep_alive or http_server.reader.state != .ready) return;
    }
}

// `main()`'s body (where `routes` is actually referenced) isn't analyzed by
// the test runner, so without this, routes.zig -- and transitively
// ndc_request.zig/schema_json.zig -- would never be analyzed and their test
// blocks would silently never run. Same pattern as every other root.zig in
// this codebase (see e.g. graphql_parser/root.zig).
test {
    std.testing.refAllDecls(@This());
    _ = routes;
    _ = startup_policy;
}
