//! pg-gql-server: GraphQL on the public listener, the NDC connector routes and
//! metrics on the management listener, and whatever routes an application adds.
//!
//! A `Server` owns everything it needs, so one process can run several. Its
//! schema is built once at start and shared read-only across requests;
//! `crew.zig` limits what is worked on at once, and `dispatcher.zig` holds the
//! connections that are not being served. See docs/decisions/0015 and 0054.

const std = @import("std");
const builtin = @import("builtin");
const pg_gql = @import("pg_gql");
const routes = @import("routes.zig");
const startup_policy = @import("startup_policy.zig");
const http_transport = @import("http_transport");
const DeadlineReader = http_transport.DeadlineReader;
const DeadlineWriter = http_transport.DeadlineWriter;
const telemetry = @import("telemetry.zig");
const logs = @import("logs.zig");
/// A program that starts a server takes these as its own `std_options`: its
/// logs are exported with them, and its threads, of which each request that
/// waits for another service has several, take less memory.
pub const std_options: std.Options = .{
    .logFn = logs.logFn,
    // Every thread has this much for the trace of a stack overflow. The trace
    // needs 32 KB in an optimized build, and 98 KB in a debug one.
    .signal_stack_size = if (builtin.mode == .debug) 256 * 1024 else 64 * 1024,
};

const Reasons = pg_gql.engine.Reasons;
const Dispatcher = http_transport.Dispatcher;
const Crew = http_transport.Crew;
/// How often a blocked listener or idle connection looks for a stop request.
const stop_check_ms = 50;

pub const Route = routes.Route;
pub const Observer = telemetry.Observer;
pub const Event = telemetry.Event;
pub const RouteContext = routes.RouteContext;

/// Something the application's commands and routes use, started before the
/// server listens and stopped, in reverse order, after it has drained.
pub const Service = struct {
    name: []const u8,
    context: *anyopaque,
    start: *const fn (*anyopaque) anyerror!void,
    stop: *const fn (*anyopaque) void,
};

/// What an application adds to the stock server.
/// Comma separated, newest first.
fn cursorKeys(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var keys: std.ArrayListUnmanaged([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |key| {
        if (key.len == 0) continue;
        if (key.len < 32) return error.CursorKeyTooShort;
        try keys.append(arena, try arena.dupe(u8, key));
    }
    return keys.items;
}

pub const Config = struct {
    /// Native commands, published next to the generated schema.
    modules: []const pg_gql.engine.Module = &.{},
    /// Handlers on the public listener. Engine paths are reserved.
    routes: []const Route = &.{},
    services: []const Service = &.{},
    /// Membership and placement. Null reads the manifest at
    /// `PG_GQL_TENANCY_PATH`, if set. Needs JWT, and every application request
    /// is then pinned to the tenant this server's database holds.
    tenancy: ?pg_gql.engine.Tenancy = null,
    /// Receives a redacted event per request. See `telemetry.Observer`.
    observer: ?Observer = null,
    /// False opens no GraphQL endpoint.
    graphql: bool = true,
    /// `PG_GQL_*` settings; null reads the process environment. Must outlive
    /// the server.
    environment: ?*const std.StringArrayHashMapUnmanaged([]const u8) = null,

    fn get(self: Config, name: [:0]const u8) ?[]const u8 {
        if (self.environment) |map| return map.get(name);
        return std.mem.span(std.c.getenv(name) orelse return null);
    }

    /// Every setting the server reads, with what `--help` says about it
    /// (null text: a section heading). The prefix is reserved: a misspelled
    /// or retired name is refused rather than silently ignored.
    pub const settings = [_]Setting{
        .{ .name = "Authentication", .help = null },
        .{ .name = "ADMIN_SECRET", .help = "Admin secret for API and management routes. This or ADMIN_SECRETS is required unless DEV_MODE" },
        .{ .name = "ADMIN_SECRETS", .help = "Up to four comma-separated admin secrets, all accepted, for rotation" },
        .{ .name = "UNAUTHORIZED_ROLE", .help = "Role served to callers that present no credentials; needs an admin secret" },
        .{ .name = "JWT_HS256_KEY", .help = "HS256 signing key (>= 32 bytes), in place of a JWK set" },
        .{ .name = "JWT_ISSUER", .help = "Required `iss` claim" },
        .{ .name = "JWT_AUDIENCE", .help = "Required `aud` claim" },
        .{ .name = "JWT_AUDIENCE_CLAIM", .help = "Claim that names the audience, such as client_id or azp [aud]" },
        .{ .name = "JWT_JWKS_URL", .help = "JWKS URL; with no key setting it is discovered from JWT_ISSUER" },
        .{ .name = "JWT_JWKS_FILE", .help = "JWKS file, in place of JWT_JWKS_URL" },
        .{ .name = "JWT_JWKS_REFRESH_SECONDS", .help = "JWKS refresh interval [60]" },
        .{ .name = "JWT_CLAIMS", .help = "Claims namespace or JSON claims map (v2 claims_namespace/claims_map)" },
        .{ .name = "JWT_HEADER", .help = "JSON as v2 `header`: {\"type\": \"Cookie\" or \"CustomHeader\", \"name\": ...} [Authorization: Bearer]" },
        .{ .name = "JWT_ALLOWED_SKEW_SECONDS", .help = "Clock skew allowed on exp/nbf, at most 600 [0]" },
        .{ .name = "JWT_PROVIDERS", .help = "JSON list of issuers; replaces the single-issuer JWT_* settings" },
        .{ .name = "AUTH_HOOK", .help = "Webhook URL that resolves a session from request headers" },
        .{ .name = "AUTH_HOOK_MODE", .help = "GET (forward headers) or POST ({\"headers\": ...}) [GET]" },
        .{ .name = "Listeners", .help = null },
        .{ .name = "LISTEN_HOST", .help = "Public listener address [127.0.0.1]" },
        .{ .name = "LISTEN_PORT", .help = "Public listener port [8080]" },
        .{ .name = "MANAGEMENT_HOST", .help = "Management listener address [127.0.0.1]" },
        .{ .name = "MANAGEMENT_PORT", .help = "Management listener port (metrics, revisions, console API); unset: none" },
        .{ .name = "CORS_ORIGINS", .help = "Exact comma-separated allowed origins; no wildcard" },
        .{ .name = "CONSOLE_DIR", .help = "Directory of the built console, served by the management listener at /console/" },
        .{ .name = "CONSOLE_ORIGIN", .help = "Origin of a console served elsewhere, allowed on the loopback management listener" },
        .{ .name = "CLIENT_IP_HEADER", .help = "Header carrying the caller's address from a trusted proxy (last hop wins)" },
        .{ .name = "DEV_MODE", .help = "true: serve without an admin secret, on loopback only; never in production" },
        .{ .name = "HTTP server", .help = null },
        .{ .name = "HTTP_WORKERS", .help = "Requests worked on at a time [16]" },
        .{ .name = "HTTP_QUEUE_CAPACITY", .help = "Connections held besides those being served [512]" },
        .{ .name = "HTTP_IDLE_TIMEOUT_SECONDS", .help = "Keep-alive idle time before a connection closes [75]" },
        .{ .name = "HTTP_READ_TIMEOUT_SECONDS", .help = "Time to read one request [10]" },
        .{ .name = "HTTP_WRITE_TIMEOUT_SECONDS", .help = "How long a client may take nothing of its answer [10]" },
        .{ .name = "HTTP_MAX_REQUESTS_PER_CONNECTION", .help = "Requests served on one keep-alive connection [32]" },
        .{ .name = "REQUEST_TIMEOUT_MS", .help = "End-to-end budget per request [30000]" },
        .{ .name = "SUBSCRIPTION_INTERVAL_MS", .help = "How often a subscription's data is read again [1000]" },
        .{ .name = "MAX_ROWS", .help = "Rows one request may read, nested ones included [5000]" },
        .{ .name = "MAX_WRITTEN_ROWS", .help = "Rows one request may write [100000]" },
        .{ .name = "MAX_RESULT_BYTES", .help = "Bytes one request may read [5242880]" },
        .{ .name = "MAX_REQUEST_BYTES", .help = "Bytes one request body may hold [1048576]" },
        .{ .name = "PostgreSQL", .help = null },
        .{ .name = "DB_HOST", .help = "Primary host [127.0.0.1]" },
        .{ .name = "DB_PORT", .help = "Primary port [15432] (development fixture default: set it in production)" },
        .{ .name = "DB_USER", .help = "User [pggql]" },
        .{ .name = "DB_PASSWORD", .help = "Password; prefer DB_PASSFILE" },
        .{ .name = "DB_PASSFILE", .help = "libpq passfile path" },
        .{ .name = "DB_NAME", .help = "Database [pggql]" },
        .{ .name = "DB_SSLMODE", .help = "libpq sslmode; remote hosts require verify-full" },
        .{ .name = "DB_SSLROOTCERT", .help = "CA bundle for verify-full" },
        .{ .name = "DB_CONNECT_TIMEOUT_SECONDS", .help = "Connect timeout [10]" },
        .{ .name = "DB_STATEMENT_TIMEOUT_MS", .help = "statement_timeout per statement [30000]" },
        .{ .name = "DB_IDLE_SECONDS", .help = "Close pooled connections idle this long; unset: kept until they age out" },
        .{ .name = "POOL_SIZE", .help = "Primary pool size [5]" },
        .{ .name = "POOL_WAIT_MS", .help = "Wait for a pooled connection before 503 [5000]" },
        .{ .name = "REPLICA_HOST", .help = "Read replica host; unset: reads use the primary" },
        .{ .name = "REPLICA_PORT", .help = "Read replica port [DB_PORT]" },
        .{ .name = "REPLICA_POOL_SIZE", .help = "Read replica pool size [POOL_SIZE]" },
        .{ .name = "REPLICA_MAX_LAG_MS", .help = "Replica lag above which reads go to the primary [5000]" },
        .{ .name = "CONNECTIONS_PATH", .help = "JSON file of further named read replicas" },
        .{ .name = "Schema and metadata", .help = null },
        .{ .name = "METADATA_FILE", .help = "Metadata (project) file to serve" },
        .{ .name = "SCHEMA_FILE", .help = "Serve from this catalog snapshot instead of introspecting" },
        .{ .name = "EXPORT_SCHEMA_FILE", .help = "Write a catalog snapshot here and exit" },
        .{ .name = "EXPORT_ENUM_TABLES", .help = "Comma-separated tables exported as enums (with EXPORT_SCHEMA_FILE)" },
        .{ .name = "EXPORT_FUNCTIONS", .help = "Comma-separated functions exported (with EXPORT_SCHEMA_FILE)" },
        .{ .name = "TRACKED_TABLES", .help = "Comma-separated public tables to serve when no METADATA_FILE" },
        .{ .name = "CONTRACT", .help = "Expected contract digest; startup fails on mismatch" },
        .{ .name = "SYNC_SECONDS", .help = "Follow revisions activated on other replicas, polling every 1-60; unset: off" },
        .{ .name = "TENANCY_PATH", .help = "Tenancy manifest; requires JWT" },
        .{ .name = "CURSOR_KEYS", .help = "Comma-separated cursor signing keys (>= 32 bytes; first signs)" },
        .{ .name = "CURSOR_TTL_SECONDS", .help = "Cursor lifetime [86400]" },
        .{ .name = "RECEIPT_TTL_SECONDS", .help = "Idempotency receipt lifetime [86400]" },
        .{ .name = "EVENT_CLEANUP_SECONDS", .help = "How often events past their trigger's retention are removed [60]" },
        .{ .name = "Shared cache", .help = null },
        .{ .name = "REDIS_URL", .help = "redis:// or rediss:// (TLS) URL of a Redis or Valkey that servers share @cached answers through; unset: each keeps its own" },
        .{ .name = "REDIS_KEY", .help = "Seals what is kept there (>= 32 bytes); the same on every server that shares, another for each environment" },
        .{ .name = "REDIS_CA_FILE", .help = "CA bundle for rediss; unset: the system's" },
        .{ .name = "REDIS_TIMEOUT_MS", .help = "The longest a request waits for it, at most 1000 [25]" },
        .{ .name = "Telemetry", .help = null },
        .{ .name = "OTLP_ENDPOINT", .help = "OTLP/HTTP traces endpoint" },
        .{ .name = "OTLP_LOGS_ENDPOINT", .help = "OTLP/HTTP logs endpoint" },
        .{ .name = "OTLP_METRICS_ENDPOINT", .help = "OTLP/HTTP metrics endpoint" },
        .{ .name = "OTLP_METRICS_SECONDS", .help = "Metrics export interval [60]" },
        .{ .name = "OTLP_HEADERS", .help = "JSON list of {\"name\",\"value\"} sent to OTLP endpoints" },
        .{ .name = "TRACE_SAMPLE", .help = "Trace sampling ratio 0-1 [1]" },
        .{ .name = "TELEMETRY_QUEUE", .help = "Buffered telemetry events before dropping [1024]" },
        .{ .name = "Operators (management access)", .help = null },
        .{ .name = "OPERATORS_PATH", .help = "JSON file of service operators and their scopes" },
        .{ .name = "OPERATOR_JWT_ISSUER", .help = "Operator SSO token issuer" },
        .{ .name = "OPERATOR_JWT_AUDIENCE", .help = "Operator SSO token audience" },
        .{ .name = "OPERATOR_JWT_HS256_KEY", .help = "Operator SSO HS256 key" },
        .{ .name = "OPERATOR_JWKS_URL", .help = "Operator SSO JWKS URL; with no key setting it is discovered from the issuer" },
        .{ .name = "OPERATOR_NAME_CLAIM", .help = "Claim naming the operator [sub]" },
        .{ .name = "OPERATOR_GROUPS_CLAIM", .help = "Claim listing the operator's groups [groups]" },
        .{ .name = "OPERATOR_GROUP_SCOPES", .help = "group=scope pairs, comma separated (readers=read,ops=deploy)" },
    };

    pub const Setting = struct { name: []const u8, help: ?[]const u8 };

    fn known(name: []const u8) bool {
        const prefix = "PG_GQL_";
        if (!std.mem.startsWith(u8, name, prefix)) return true;
        for (settings) |setting| if (setting.help != null and std.mem.eql(u8, name[prefix.len..], setting.name)) return true;
        return false;
    }

    fn refuseUnknown(self: Config) error{UnknownSetting}!void {
        if (self.environment) |map| {
            for (map.keys()) |name| if (!known(name)) return refused(name);
            return;
        }
        var index: usize = 0;
        while (std.c.environ[index]) |entry| : (index += 1) {
            const pair = std.mem.span(entry);
            const name = pair[0 .. std.mem.indexOfScalar(u8, pair, '=') orelse pair.len];
            if (!known(name)) return refused(name);
        }
    }

    fn refused(name: []const u8) error{UnknownSetting} {
        std.log.warn("unknown setting {s}", .{name});
        return error.UnknownSetting;
    }

    fn getOr(self: Config, name: [:0]const u8, default: []const u8) []const u8 {
        return self.get(name) orelse default;
    }

    fn positive(self: Config, comptime T: type, name: [:0]const u8, default: T) !T {
        const value = try std.fmt.parseInt(T, self.get(name) orelse return default, 10);
        if (value == 0) return error.InvalidPositiveConfiguration;
        return value;
    }
};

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

/// The file at `path`, which `setting` names.
fn readNamed(arena: std.mem.Allocator, io: std.Io, setting: []const u8, path: []const u8, limit: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(limit)) catch |err| {
        switch (err) {
            error.StreamTooLong => std.log.err("{s} names a file of over {d} bytes", .{ setting, limit }),
            else => std.log.err("{s} names a file that cannot be read", .{setting}),
        }
        return err;
    };
}

/// The identity provider operators sign in with, if one is named.
fn operatorConfig(app: Config) !?@import("operators.zig").Config {
    const key = app.get("PG_GQL_OPERATOR_JWT_HS256_KEY");
    const url = app.get("PG_GQL_OPERATOR_JWKS_URL");
    const issuer = app.get("PG_GQL_OPERATOR_JWT_ISSUER");
    const audience = app.get("PG_GQL_OPERATOR_JWT_AUDIENCE");
    const path = app.getOr("PG_GQL_OPERATORS_PATH", "");
    var config: @import("operators.zig").Config = .{ .path = path };
    config.name_claim = app.getOr("PG_GQL_OPERATOR_NAME_CLAIM", "sub");
    config.groups_claim = app.getOr("PG_GQL_OPERATOR_GROUPS_CLAIM", "groups");
    config.group_scopes = app.getOr("PG_GQL_OPERATOR_GROUP_SCOPES", "");
    if (config.name_claim.len == 0 or config.groups_claim.len == 0 or !@import("operators.zig").validMapping(config.group_scopes))
        return error.InvalidOperatorConfiguration;
    if (key != null or url != null or issuer != null or audience != null) {
        if (key != null and url != null) return error.InvalidOperatorConfiguration;
        config.jwt = .{
            .key = key orelse "",
            .issuer = issuer orelse return error.InvalidOperatorConfiguration,
            .audience = audience orelse return error.InvalidOperatorConfiguration,
        };
        if (key != null and key.?.len < 32) return error.InvalidOperatorConfiguration;
    } else if (config.group_scopes.len != 0) return error.InvalidOperatorConfiguration else if (path.len == 0) return null;
    return config;
}

/// The providers as written: the list, or the one the single variables name.
fn jwtProviders(app: Config, arena: std.mem.Allocator) ![]const @import("jwt_session.zig").Written {
    const Written = @import("jwt_session.zig").Written;
    const single = .{
        app.get("PG_GQL_JWT_HS256_KEY"), app.get("PG_GQL_JWT_ISSUER"),               app.get("PG_GQL_JWT_AUDIENCE"),
        app.get("PG_GQL_JWT_JWKS_FILE"), app.get("PG_GQL_JWT_JWKS_URL"),             app.get("PG_GQL_JWT_CLAIMS"),
        app.get("PG_GQL_JWT_HEADER"),    app.get("PG_GQL_JWT_ALLOWED_SKEW_SECONDS"), app.get("PG_GQL_JWT_AUDIENCE_CLAIM"),
    };
    var named: usize = 0;
    // Set but empty still counts: it is refused below, not passed over.
    inline for (single) |value| named += @intFromBool(value != null);
    if (app.get("PG_GQL_JWT_PROVIDERS")) |text| {
        if (named != 0) return error.InvalidJwtConfiguration;
        const list = std.json.parseFromSliceLeaky([]const Written, arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The text holds keys, so the reason is not repeated.
            else => return error.InvalidJwtConfiguration,
        };
        if (list.len == 0 or list.len > @import("jwt_session.zig").max_providers) return error.InvalidJwtConfiguration;
        return list;
    }
    if (named == 0) return &.{};
    var written: Written = .{
        .issuer = single[1] orelse return error.IncompleteJwtConfiguration,
        .audience = single[2] orelse return error.IncompleteJwtConfiguration,
        .hs256_key = single[0],
        .jwks_file = if (single[3]) |path| if (path.len != 0) path else null else null,
        .jwks_url = if (single[4]) |url| if (url.len != 0) url else null else null,
    };
    if (single[8]) |claim| written.audience_claim = claim;
    if (single[5]) |claims| written.claims = std.json.parseFromSliceLeaky(std.json.Value, arena, claims, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidClaimsConfiguration,
    };
    if (single[6]) |header| written.header = std.json.parseFromSliceLeaky(@import("jwt_session.zig").WrittenSource, arena, header, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJwtConfiguration,
    };
    if (single[7]) |skew| written.allowed_skew = std.fmt.parseInt(u32, skew, 10) catch return error.InvalidJwtConfiguration;
    return arena.dupe(Written, &.{written});
}

pub const Server = struct {
    allocator: std.mem.Allocator,
    config: Config,
    /// Startup settings. Each revision owns its own schema.
    arena: std.heap.ArenaAllocator,
    threaded: std.Io.Threaded,
    pool: pg_gql.pg_wire.Pool,
    revisions: pg_gql.engine.revision.Active = undefined,
    /// Held across activation, so the file and the pointer change together.
    publishing: std.Io.Mutex = .init,
    tracked_tables: ?[]const []const u8 = null,
    export_enum_tables: []const []const u8 = &.{},
    /// Functions an import will name, kept in the export though none is tracked yet.
    export_functions: []const []const u8 = &.{},
    /// Writing a catalog snapshot, of every schema unless tables are named.
    exports_catalog: bool = false,
    metadata_path: []const u8 = "",
    snapshot_path: []const u8 = "",
    has_tenancy: bool = false,
    metrics: @import("metrics.zig").Metrics = .{},
    tenancy: pg_gql.engine.Tenancy = undefined,
    context: routes.ServerContext = undefined,
    management_context: routes.ServerContext = undefined,
    /// The one browser origin that may manage revisions; empty for none.
    console_origin: []const u8 = "",
    console: ?@import("console_files.zig").Files = null,
    services_started: usize = 0,
    listener: ?std.Io.net.Server = null,
    management_listener: ?std.Io.net.Server = null,
    /// Who answers `/healthz`, `/readyz` and everything else.
    alive: ?Crew = null,
    ready: ?Crew = null,
    crew: ?Crew = null,
    dispatcher: ?Dispatcher = null,
    dispatching: ?std.Thread = null,
    events: telemetry.Buffer = undefined,
    collector: ?@import("otlp.zig").Collector = null,
    exporting: ?std.Thread = null,
    /// Log lines and metrics for a collector.
    signals: Signals = .{},
    /// Bounds each revision's cached results.
    cache_bytes: usize = 16 * 1024 * 1024,
    hook_cache: pg_gql.engine.cache.Cache = undefined,
    shared_cache: ?@import("shared_cache.zig").Shared = null,
    sharing: ?std.Thread = null,
    /// The standbys queries may read: the replica and any named connections.
    standbys: std.ArrayListUnmanaged(*@import("replica.zig").Replica) = .empty,
    watching: std.ArrayListUnmanaged(std.Thread) = .empty,
    /// The key sets of the token providers, each refreshed by its own thread.
    jwks: std.ArrayListUnmanaged(*@import("jwt").jwks.Store) = .empty,
    jwks_refresh_seconds: u32 = 60,
    event_cleanup_seconds: u32 = 60,
    refreshing: std.ArrayListUnmanaged(std.Thread) = .empty,
    /// Seconds between looks for a revision another replica published; zero
    /// where each replica is activated on its own.
    sync_seconds: u32 = 0,
    /// The publication this one serves. Guarded by `publishing`.
    followed: u64 = 0,
    /// The database publishes something this one could not take up.
    behind: std.atomic.Value(bool) = .init(false),
    syncing: ?std.Thread = null,
    /// The highest timeline a primary has shown this process.
    timeline: std.atomic.Value(u32) = .init(0),
    reaping: ?std.Thread = null,
    operators: ?@import("operators.zig").Config = null,
    operator_jwks: ?*@import("jwt").jwks.Store = null,
    refreshing_operators: ?std.Thread = null,
    live: @import("live.zig").Live = undefined,
    delivering: ?std.Thread = null,
    notifying: ?std.Thread = null,
    accepting: ?std.Thread = null,
    managing: [management_workers]?std.Thread = @splat(null),
    /// Whose turn it is to wait for a management connection.
    management_turn: std.Io.Mutex = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    timeouts: Timeouts = undefined,

    const Timeouts = struct { idle_ms: i64, read_ms: i64, write_ms: i64, max_requests: u16 };

    /// Returns once the listeners accept, or null after exporting a schema
    /// snapshot. A failure releases whatever had started.
    pub fn start(allocator: std.mem.Allocator, app: Config) !?*Server {
        try routes.checkRoutes(app.routes);
        const self = try allocator.create(Server);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .config = app,
            .arena = .init(allocator),
            .threaded = .init(allocator, .{}),
            .pool = undefined,
        };
        errdefer self.arena.deinit();
        errdefer self.threaded.deinit();
        if (try self.open()) return self;
        self.threaded.deinit();
        self.arena.deinit();
        allocator.destroy(self);
        return null;
    }

    /// False after a snapshot export, with nothing left open.
    fn open(self: *Server) !bool {
        const allocator = self.allocator;
        const a = self.arena.allocator();
        const app = self.config;
        const io = self.threaded.io();

        const db_host = app.getOr("PG_GQL_DB_HOST", "127.0.0.1");
        const db_port_str = app.getOr("PG_GQL_DB_PORT", "15432");
        const db_user = app.getOr("PG_GQL_DB_USER", "pggql");
        const db_password = app.getOr("PG_GQL_DB_PASSWORD", "");
        const db_name = app.getOr("PG_GQL_DB_NAME", "pggql");
        const db_connect_timeout_str = app.getOr("PG_GQL_DB_CONNECT_TIMEOUT_SECONDS", "10");
        const db_connect_timeout = try std.fmt.parseInt(u32, db_connect_timeout_str, 10);
        if (db_connect_timeout < 2) return error.InvalidDatabaseConnectTimeout;

        const listen_port_str = app.getOr("PG_GQL_LISTEN_PORT", "8080");
        const pool_size_str = app.getOr("PG_GQL_POOL_SIZE", "5");

        const tracked_table_names = app.getOr("PG_GQL_TRACKED_TABLES", "");
        const tracked_tables = try trackedTables(a, tracked_table_names);

        const metadata_path = app.getOr("PG_GQL_METADATA_FILE", "");
        if (metadata_path.len != 0 and tracked_tables != null) return error.ConflictingTrackingConfiguration;

        const snapshot_path = app.getOr("PG_GQL_SCHEMA_FILE", "");
        const export_path = app.getOr("PG_GQL_EXPORT_SCHEMA_FILE", "");
        if (snapshot_path.len != 0 and export_path.len != 0) return error.ConflictingSchemaMode;

        try app.refuseUnknown();
        const bind_host = app.getOr("PG_GQL_LISTEN_HOST", "127.0.0.1");
        const admin_secret = try @import("admin_auth.zig").Secrets.parse(app.get("PG_GQL_ADMIN_SECRET"), app.get("PG_GQL_ADMIN_SECRETS"));

        const anonymous_role_name = app.get("PG_GQL_UNAUTHORIZED_ROLE");
        if (anonymous_role_name != null and admin_secret == null) return error.AnonymousRoleRequiresAdminSecret;

        self.event_cleanup_seconds = try app.positive(u32, "PG_GQL_EVENT_CLEANUP_SECONDS", 60);
        const jwt = try self.openProviders(app, a);
        if (jwt.len != 0 and admin_secret == null) return error.JwtRequiresAdminSecret;
        if (try operatorConfig(app)) |wanted| {
            if (admin_secret == null) return error.OperatorsRequireAdminSecret;
            var settings = wanted;
            if (settings.path.len != 0) {
                settings.path = try a.dupe(u8, settings.path);
                // A file that cannot be read now is a mistake to say at once.
                var checked = std.heap.ArenaAllocator.init(self.allocator);
                defer checked.deinit();
                _ = @import("operators.zig").load(self.threaded.io(), checked.allocator(), settings.path) catch
                    return error.InvalidOperatorsFile;
            }
            if (settings.jwt) |signed| if (signed.key.len == 0) {
                const store = try self.openKeys(a, if (app.get("PG_GQL_OPERATOR_JWKS_URL")) |url| .{ .url = url } else .{ .issuer = signed.issuer });
                self.operator_jwks = store;
                settings.jwt.?.keys = store;
            };
            self.operators = settings;
        }

        const hook: ?@import("auth_hook.zig").Config = if (app.get("PG_GQL_AUTH_HOOK")) |url| blk: {
            const mode = app.getOr("PG_GQL_AUTH_HOOK_MODE", "GET");
            if (!std.mem.eql(u8, mode, "GET") and !std.mem.eql(u8, mode, "POST")) return error.InvalidAuthHookMode;
            if (!@import("http_client").secure(url)) return error.InsecureAuthHookUrl;
            // One way to identify a caller who holds no admin secret.
            if (admin_secret == null) return error.AuthHookRequiresAdminSecret;
            if (jwt.len != 0) return error.ConflictingAuthentication;
            if (anonymous_role_name != null) return error.ConflictingAuthentication;
            break :blk .{ .url = url, .post = std.mem.eql(u8, mode, "POST") };
        } else if (app.get("PG_GQL_AUTH_HOOK_MODE") != null) return error.InvalidAuthHookMode else null;

        const dev_mode = if (app.get("PG_GQL_DEV_MODE")) |value| blk: {
            if (!std.mem.eql(u8, value, "true")) return error.InvalidDevMode;
            break :blk true;
        } else false;
        // Exporting a snapshot opens no listener, so it needs no caller identity.
        if (export_path.len == 0) try startup_policy.checkAuth(admin_secret != null, dev_mode, bind_host);
        // The defaults are the development fixture's: a deployment that forgot
        // one should be able to see which.
        if (!dev_mode) for ([_][:0]const u8{ "PG_GQL_DB_HOST", "PG_GQL_DB_PORT", "PG_GQL_DB_USER", "PG_GQL_DB_NAME" }) |name| {
            if (app.get(name) == null) std.log.warn("{s} is not set: using the development default", .{name});
        };
        const named_origins = app.getOr("PG_GQL_CORS_ORIGINS", "");
        try startup_policy.checkCorsOrigins(named_origins);

        const management_port: ?u16 = if (app.get("PG_GQL_MANAGEMENT_PORT")) |value|
            try std.fmt.parseInt(u16, value, 10)
        else
            null;
        const management_host = app.getOr("PG_GQL_MANAGEMENT_HOST", "127.0.0.1");
        const management_loopback = startup_policy.isLoopbackHost(management_host);
        const console_origin = app.getOr("PG_GQL_CONSOLE_ORIGIN", "");
        if (console_origin.len != 0) {
            try startup_policy.checkCorsOrigins(console_origin);
            if (std.mem.indexOfScalar(u8, console_origin, ',') != null) return error.InvalidCorsOrigin;
            if (management_port == null or !management_loopback or admin_secret == null)
                return error.ConsoleOriginRequiresLoopbackManagementAndSecret;
        }
        const console_dir = app.getOr("PG_GQL_CONSOLE_DIR", "");
        if (console_dir.len != 0 and (management_port == null or admin_secret == null))
            return error.ConsoleRequiresManagementPortAndSecret;
        if (management_port != null and !management_loopback and admin_secret == null)
            return error.ManagementListenerRequiresAdminSecret;

        const db_port = try std.fmt.parseInt(u16, db_port_str, 10);
        const listen_port = try std.fmt.parseInt(u16, listen_port_str, 10);
        const pool_size = try std.fmt.parseInt(usize, pool_size_str, 10);

        if (pool_size == 0) return error.InvalidPoolSize;
        const Options = pg_gql.pg_wire.Connection.Options;
        const requested_ssl_mode: ?Options.SslMode = if (app.get("PG_GQL_DB_SSLMODE")) |value|
            Options.SslMode.parse(value) orelse return error.InvalidDatabaseSslMode
        else
            null;
        const ssl_root_cert = app.get("PG_GQL_DB_SSLROOTCERT");
        const ssl_mode = try startup_policy.databaseSslMode(
            db_host,
            if (std.c.getenv("PGHOSTADDR")) |value| std.mem.span(value) else null,
            requested_ssl_mode,
            ssl_root_cert,
        );
        const max_answer_bytes = try app.positive(u32, "PG_GQL_MAX_RESULT_BYTES", 5 * 1024 * 1024);
        const db_options = Options{
            .host = db_host,
            .port = db_port,
            .user = db_user,
            .password = db_password,
            .passfile = app.get("PG_GQL_DB_PASSFILE"),
            .database = db_name,
            .connect_timeout_s = db_connect_timeout,
            .ssl_mode = ssl_mode,
            .ssl_root_cert = ssl_root_cert,
            // Always bounded: there is no "no timeout" setting.
            .statement_timeout_ms = try app.positive(u32, "PG_GQL_DB_STATEMENT_TIMEOUT_MS", 30_000),
            // Stored metadata and events may be larger than a page.
            .max_result_bytes = @max(max_answer_bytes, 32 * 1024 * 1024),
            .max_answer_bytes = max_answer_bytes,
            .max_result_rows = try app.positive(u32, "PG_GQL_MAX_ROWS", 5_000),
            .max_written_rows = try app.positive(u32, "PG_GQL_MAX_WRITTEN_ROWS", 100_000),
        };

        self.pool = .init(allocator, db_options, pool_size);
        errdefer self.pool.deinit();
        self.pool.acquire_timeout_ms = try app.positive(u32, "PG_GQL_POOL_WAIT_MS", 5_000);
        // Zero keeps idle connections until they age out.
        if (app.get("PG_GQL_DB_IDLE_SECONDS") != null)
            self.pool.max_idle_ms = @as(i64, try app.positive(u32, "PG_GQL_DB_IDLE_SECONDS", 60)) * 1000;

        self.tracked_tables = tracked_tables;
        self.export_enum_tables = (try trackedTables(a, app.getOr("PG_GQL_EXPORT_ENUM_TABLES", ""))) orelse &.{};
        self.metadata_path = metadata_path;
        self.exports_catalog = export_path.len != 0;
        self.export_functions = (try trackedTables(a, app.getOr("PG_GQL_EXPORT_FUNCTIONS", ""))) orelse &.{};
        self.snapshot_path = snapshot_path;
        if (app.tenancy != null and app.get("PG_GQL_TENANCY_PATH") != null) return error.ConflictingTenancyConfiguration;
        const tenancy: ?pg_gql.engine.Tenancy = app.tenancy orelse if (app.get("PG_GQL_TENANCY_PATH")) |path| blk: {
            const json = try readNamed(a, io, "PG_GQL_TENANCY_PATH", path, 1024 * 1024);
            break :blk try pg_gql.engine.tenancy.Manifest.parse(a, json);
        } else null;
        if (tenancy) |value| {
            if (jwt.len == 0) return error.TenancyRequiresJwt;
            self.tenancy = value;
            self.has_tenancy = true;
        }
        // Embedded hosts compile with the same calls.
        var metadata: ?[]const u8 = if (metadata_path.len != 0)
            try readNamed(a, io, "PG_GQL_METADATA_FILE", metadata_path, pg_gql.schema.metadata.max_bytes)
        else
            null;
        // Before the catalog or any tenant's table is read. A snapshot lets the
        // server start while the database is away; it is then checked on each
        // connection, which also notices one restored or replaced under it.
        if (export_path.len == 0) {
            self.admit(io, a) catch |err| if (err != error.ConnectionFailed or snapshot_path.len == 0) return err;
            self.pool.check = .{ .context = self, .run = admitted };
        }
        if (export_path.len == 0 and self.has_tenancy) if (self.tenancy.registered) |rule| {
            const registered = try @import("registered.zig").create(a, &self.tenancy, rule, &self.pool, io);
            registered.check() catch |err| if (err != error.ConnectionFailed or snapshot_path.len == 0) return err;
            self.tenancy.directory = registered.directory();
        };
        if (export_path.len == 0 and self.has_tenancy and self.tenancy.public_directory == null) if (self.tenancy.public) |rule| {
            const listed = try @import("public_tenants.zig").create(a, &self.tenancy, rule, &self.pool, io);
            listed.check() catch |err| if (err != error.ConnectionFailed or snapshot_path.len == 0) return err;
            self.tenancy.public_directory = listed.directory();
        };
        if (app.get("PG_GQL_SYNC_SECONDS") != null and export_path.len == 0) {
            const sync = @import("revision_sync.zig");
            self.sync_seconds = try app.positive(u32, "PG_GQL_SYNC_SECONDS", 2);
            if (self.sync_seconds > sync.max_seconds or metadata_path.len == 0) return error.InvalidRevisionSync;
            var lease = try self.pool.acquire(io);
            defer lease.release(io);
            // The database holds what is served; the file is this replica's copy.
            const found = sync.latest(a, lease.conn, self.scope()) catch |err| {
                lease.markBrokenUnless(err);
                std.log.err("PG_GQL_SYNC_SECONDS needs the pggql_control schema (pg-gql setup) and " ++
                    "GRANT SELECT, INSERT, UPDATE ON pggql_control.published", .{});
                return err;
            };
            if (found) |publication| {
                metadata = publication.metadata;
                self.followed = publication.sequence;
            }
        }
        errdefer for (self.standbys.items) |standby| standby.pool.deinit();
        if (export_path.len == 0) {
            // The primary's database and credentials, on another host.
            const tls: Tls = .{ .options = db_options, .requested = requested_ssl_mode, .root = ssl_root_cert };
            if (app.get("PG_GQL_REPLICA_HOST")) |replica_host| {
                const port = if (app.get("PG_GQL_REPLICA_PORT")) |value| try std.fmt.parseInt(u16, value, 10) else db_options.port;
                try self.addStandby(tls, "replica", replica_host, port, try app.positive(u16, "PG_GQL_REPLICA_POOL_SIZE", @intCast(pool_size)), try app.positive(u32, "PG_GQL_REPLICA_MAX_LAG_MS", 5_000));
            }
            if (app.get("PG_GQL_CONNECTIONS_PATH")) |path| {
                const Named = struct { host: []const u8, port: ?u16 = null, pool_size: ?u16 = null, max_lag_ms: u32 = 5_000 };
                const text = try readNamed(a, io, "PG_GQL_CONNECTIONS_PATH", path, 64 * 1024);
                const file = std.json.parseFromSliceLeaky(struct { connections: std.json.ArrayHashMap(Named) }, a, text, .{ .allocate = .alloc_always }) catch
                    return error.InvalidConnections;
                for (file.connections.map.keys(), file.connections.map.values()) |name, one| {
                    if (name.len == 0 or std.mem.eql(u8, name, "primary") or std.mem.eql(u8, name, "replica") or one.pool_size == 0) return error.InvalidConnections;
                    try self.addStandby(tls, name, one.host, one.port orelse db_options.port, one.pool_size orelse @intCast(pool_size), one.max_lag_ms);
                }
            }
        }
        var why: pg_gql.engine.Refusal = .{};
        const generation = self.compile(io, metadata, .{ .arena = a, .into = &why }) catch |err| {
            if (why.message.len != 0) std.log.err("{f}", .{why});
            return err;
        };
        var published = false;
        defer if (!published) generation.destroy();
        if (self.followed != 0) try self.keep(io, generation, metadata.?);
        if (generation.project.roles.count() > 0 and admin_secret == null and export_path.len == 0) return error.RolesRequireAdminSecret;
        // Two replicas with the same digest serve the same contract.
        std.log.info("bundle {s}", .{generation.manifest.bundle});
        std.log.info("pg-gql {s}", .{pg_gql.version});
        std.log.info("loaded {d} collection(s) from {s}", .{ generation.project.model.collections.count(), if (snapshot_path.len != 0) "snapshot" else "PostgreSQL" });
        if (export_path.len != 0) {
            const rows = try self.catalog(io, a, true, try self.configured(a, metadata, .none));
            const json = try pg_gql.schema.snapshot.serialize(a, rows, &generation.project.model, self.export_functions);
            var file = try std.Io.Dir.cwd().createFileAtomic(io, export_path, .{ .replace = true });
            defer file.deinit(io);
            try file.file.writeStreamingAll(io, json);
            try file.replace(io);
            std.log.info("exported schema snapshot to {s}", .{export_path});
            self.pool.deinit();
            return false;
        }

        self.hook_cache = .{ .gpa = allocator };
        try self.openSharedCache(app, a, io);
        errdefer if (self.shared_cache) |*shared| shared.client.deinit(io);
        self.context = .{
            .shared_cache = if (self.shared_cache) |*shared| shared else null,
            .hook_cache = &self.hook_cache,
            .standbys = self.standbys.items,
            .behind = &self.behind,
            .operators = if (self.operators) |*held| held else null,
            .metrics = &self.metrics,
            .pool = &self.pool,
            // Each request binds the revision it pinned.
            .schema_model = undefined,
            .type_system = undefined,
            .admin_secret = admin_secret,
            .routes = app.routes,
            .tenancy = if (tenancy != null) &self.tenancy else null,
            .graphql = app.graphql,
            .environment = .{ .variables = app.environment, .tenant = if (self.has_tenancy) self.tenancy.tenant else "" },
            .jwt = jwt,
            .auth_hook = hook,
            // The console's page sends its data requests here.
            .cors_origins = if (console_dir.len == 0) named_origins else try std.fmt.allocPrint(a, "{s}{s}http://localhost:{d},http://127.0.0.1:{d}", .{
                named_origins, if (named_origins.len == 0) "" else ",", management_port.?, management_port.?,
            }),
            .client_ip_header = try a.dupe(u8, app.get("PG_GQL_CLIENT_IP_HEADER") orelse ""),
            .request_timeout_ms = try app.positive(u32, "PG_GQL_REQUEST_TIMEOUT_MS", 30_000),
            // A batch answers no more than one request may, plus its last entry.
            .batch_response_limit = max_answer_bytes,
            .max_request_bytes = try app.positive(u32, "PG_GQL_MAX_REQUEST_BYTES", 1024 * 1024),
            .dev_mode = dev_mode,
            .receipt_seconds = try app.positive(u32, "PG_GQL_RECEIPT_TTL_SECONDS", 24 * 60 * 60),
            .cursor_keys = try cursorKeys(a, app.getOr("PG_GQL_CURSOR_KEYS", "")),
            .cursor_seconds = try app.positive(u32, "PG_GQL_CURSOR_TTL_SECONDS", 24 * 60 * 60),
        };
        // A read-only directory still serves; it just cannot restore this one.
        if (export_path.len == 0) self.remember(io, generation) catch |err| std.log.warn("revision not kept: {t}", .{err});
        self.revisions = .{ .current = generation };
        published = true;
        errdefer self.revisions.deinit();
        self.console_origin = try a.dupe(u8, console_origin);
        if (console_dir.len != 0) self.console = @import("console_files.zig").Files.load(a, io, console_dir) catch |err| {
            std.log.err("PG_GQL_CONSOLE_DIR: {s} holds no built console ({t})", .{ console_dir, err });
            return err;
        };
        self.management_context = self.context;
        self.management_context.surface = .management;
        self.management_context.open_metrics = management_loopback;

        const worker_count = try app.positive(u16, "PG_GQL_HTTP_WORKERS", 16);
        const queue_capacity = try app.positive(u16, "PG_GQL_HTTP_QUEUE_CAPACITY", 512);
        self.timeouts = .{
            .idle_ms = @as(i64, try app.positive(u16, "PG_GQL_HTTP_IDLE_TIMEOUT_SECONDS", 75)) * 1000,
            .read_ms = @as(i64, try app.positive(u16, "PG_GQL_HTTP_READ_TIMEOUT_SECONDS", 10)) * 1000,
            .write_ms = @as(i64, try app.positive(u16, "PG_GQL_HTTP_WRITE_TIMEOUT_SECONDS", 10)) * 1000,
            .max_requests = try app.positive(u16, "PG_GQL_HTTP_MAX_REQUESTS_PER_CONNECTION", 32),
        };

        self.live = .{ .server = self, .interval_ms = try app.positive(u32, "PG_GQL_SUBSCRIPTION_INTERVAL_MS", 1000) };

        errdefer self.stopServices();
        for (app.services) |service| {
            service.start(service.context) catch |err| {
                std.log.warn("service {s} failed to start: {t}", .{ service.name, err });
                return err;
            };
            self.services_started += 1;
        }

        // Before anything they use is freed.
        errdefer self.drain();
        for (self.standbys.items) |standby| {
            try self.watching.append(a, try std.Thread.spawn(.{}, watchReplica, .{ self, standby }));
        }
        if (self.sync_seconds != 0) self.syncing = try std.Thread.spawn(.{}, followRevisions, .{self});
        self.reaping = try std.Thread.spawn(.{}, reapIdle, .{self});
        if (self.shared_cache != null) self.sharing = try std.Thread.spawn(.{}, keepShared, .{self});
        const address = try std.Io.net.IpAddress.parse(bind_host, listen_port);
        self.listener = try http_transport.listen(address);
        const limit = connectionLimit(@as(usize, worker_count) + queue_capacity, @as(usize, pool_size) + Dispatcher.margin + 64, worker_count);
        // Two things are kept for clients and services that are slow, and each
        // may take as much as all workers' answers together.
        const kept = @as(usize, worker_count) * max_answer_bytes;
        for (self.crews(), [_]u32{ 1, 2, worker_count }) |crew, places| crew.* = try .init(self.allocator, .{
            .places = places,
            .connections = limit + Dispatcher.margin,
            .outside = kept,
            .context = self,
            .serve = serveConnection,
        });
        self.dispatcher = try Dispatcher.init(self.allocator, &self.crew.?, .{
            .limit = limit,
            .idle_ms = self.timeouts.idle_ms,
            .read_ms = self.timeouts.read_ms,
            .write_ms = self.timeouts.write_ms,
            .unsent = kept,
            // Apart, for whether the database answers may take a while to find out.
            .lanes = try a.dupe(Dispatcher.Lane, &.{ .{ .path = "/healthz", .crew = &self.alive.? }, .{ .path = "/readyz", .crew = &self.ready.? } }),
        }, .{
            .active = &self.metrics.active,
            .read_timeouts = &self.metrics.read_timeouts,
            .write_timeouts = &self.metrics.write_timeouts,
        });
        var observed_by = app.observer;
        const collector_headers = try collectorHeaders(a, app.get("PG_GQL_OTLP_HEADERS"));
        if (app.get("PG_GQL_OTLP_ENDPOINT")) |url| {
            // Spans name operations and errors: not for the open network.
            if (!@import("http_client").secure(url)) return error.InsecureOtlpEndpoint;
            const sample = std.fmt.parseFloat(f64, app.get("PG_GQL_TRACE_SAMPLE") orelse "1") catch return error.InvalidTraceSample;
            if (!(sample >= 0 and sample <= 1)) return error.InvalidTraceSample;
            self.collector = .{ .allocator = self.allocator, .url = try a.dupe(u8, url), .next = app.observer, .sample = sample, .headers = collector_headers };
            observed_by = self.collector.?.observer();
        }
        if (observed_by) |observer| {
            self.events = .{
                .observer = observer,
                .events = try a.alloc(Event, try app.positive(u16, "PG_GQL_TELEMETRY_QUEUE", 1024)),
                .dropped = &self.metrics.telemetry_dropped,
                .failed = &self.metrics.telemetry_failures,
            };
            self.exporting = try std.Thread.spawn(.{}, exportWorker, .{self});
        }
        self.signals.headers = collector_headers;
        for ([_]struct { [:0]const u8, *[]const u8 }{
            .{ "PG_GQL_OTLP_METRICS_ENDPOINT", &self.signals.metrics_url },
            .{ "PG_GQL_OTLP_LOGS_ENDPOINT", &self.signals.logs_url },
        }) |named| if (app.get(named[0])) |url| {
            // Metrics and audit records are not for the open network either.
            if (!@import("http_client").secure(url)) return error.InsecureOtlpEndpoint;
            named[1].* = try a.dupe(u8, url);
        };
        self.signals.metrics_seconds = try app.positive(u32, "PG_GQL_OTLP_METRICS_SECONDS", 60);
        if (self.signals.logs_url.len != 0) {
            self.signals.queue = .{ .lines = try a.alloc(logs.Line, try app.positive(u16, "PG_GQL_TELEMETRY_QUEUE", 1024)) };
            logs.keep(&self.signals.queue);
        }
        if (self.signals.metrics_url.len != 0 or self.signals.logs_url.len != 0)
            self.signals.thread = try std.Thread.spawn(.{}, signalWorker, .{self});
        try self.live.start();
        for (self.crews()) |crew| try crew.*.?.start(io);
        if (management_port) |port| {
            const management_address = try std.Io.net.IpAddress.parse(management_host, port);
            self.management_listener = try http_transport.listen(management_address);
            // Its own thread, so diagnostics stay reachable when the public queue is full.
            for (&self.managing) |*thread| thread.* = try std.Thread.spawn(.{}, managementWorker, .{self});
            std.log.info("management listener on {s}:{d}", .{ management_host, port });
        }
        for (self.jwks.items) |store| try self.refreshing.append(a, try std.Thread.spawn(.{}, refreshKeys, .{ self, store }));
        if (self.operator_jwks) |store| self.refreshing_operators = try std.Thread.spawn(.{}, refreshKeys, .{ self, store });
        // Waits for work: a revision activated later may be the first to need it.
        self.delivering = try std.Thread.spawn(.{}, deliveryWorker, .{self});
        self.notifying = try std.Thread.spawn(.{}, eventWorker, .{self});
        self.dispatching = try std.Thread.spawn(.{}, dispatchWorker, .{self});
        self.accepting = try std.Thread.spawn(.{}, acceptWorker, .{self});
        std.log.info("pg-gql-server listening on {s}:{d} ({d} HTTP workers, {d} held connections, pool size {d})", .{
            bind_host, listen_port, worker_count, queue_capacity, pool_size,
        });
        return true;
    }

    pub fn catalog(self: *Server, io: std.Io, arena: std.mem.Allocator, tracked: bool, config: ?pg_gql.schema.metadata.Metadata) !pg_gql.schema.IntrospectionRows {
        if (self.snapshot_path.len != 0) {
            const json = try readNamed(arena, io, "PG_GQL_SCHEMA_FILE", self.snapshot_path, pg_gql.schema.snapshot.max_bytes);
            var rows = try pg_gql.schema.snapshot.parse(arena, json);
            // It may hold every schema. Without a list only `public` is served, as from the database.
            if (!tracked) {
                var kept: std.ArrayListUnmanaged(pg_gql.schema.TableRow) = .empty;
                for (rows.tables) |table| if (std.mem.eql(u8, table.schema_name, "public")) try kept.append(arena, table);
                rows.tables = kept.items;
            }
            return rows;
        }
        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        // An export may also name the tables an import will find marked `is_enum`.
        const enums = try std.mem.concat(arena, []const u8, &.{ if (config) |value| value.enum_tables else &.{}, self.export_enum_tables });
        const probes = if (config) |value| try pg_gql.schema.nativeProbes(arena, value.logical_models, value.native_queries) else &.{};
        const extensions = if (config) |value| value.extensions else &.{};
        const callables: pg_gql.schema.Callables = .{
            .listed = try pg_gql.schema.extension.callables(arena, extensions),
            .spatial = try pg_gql.schema.extension.nativeCallables(arena, extensions),
        };
        return pg_gql.executor.introspectCatalog(arena, lease.conn, tracked, enums, probes, callables);
    }

    /// Everything a revision needs, checked against the database as it is now.
    /// The database's project lock must agree with how it is about to be served.
    fn admit(self: *Server, io: std.Io, arena: std.mem.Allocator) !void {
        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        const found = try pg_gql.engine.isolation.read(arena, lease.conn);
        try pg_gql.engine.isolation.admit(found, if (self.has_tenancy) &self.tenancy else null);
        if (self.has_tenancy) if (self.tenancy.release) |wanted| {
            if (!try pg_gql.engine.isolation.caughtUp(lease.conn, self.tenancy.schema, wanted)) return error.TenantBehind;
        };
        // A typed command cannot answer a retry without somewhere to record it.
        for (self.config.modules) |module| for (module.commands) |command| {
            if (command.kind != .command) continue;
            if (!try pg_gql.engine.isolation.receiptsReady(lease.conn)) {
                std.log.err("the database role needs: GRANT SELECT, INSERT, UPDATE, DELETE ON pggql_control.receipt", .{});
                return error.ReceiptsUnavailable;
            }
            return;
        };
    }

    /// An asynchronous action needs somewhere to keep its calls.
    fn admitStore(self: *Server, io: std.Io) !void {
        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        if (try pg_gql.engine.action_store.ready(lease.conn)) return;
        std.log.err("run `pg-gql setup`; the database role needs: GRANT SELECT, INSERT, UPDATE ON pggql_control.action_call", .{});
        return error.ActionStoreUnavailable;
    }

    /// A request limit is counted where every replica sees it.
    fn admitRateStore(self: *Server, io: std.Io, keyed: bool) !void {
        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        if (try pg_gql.engine.rate_store.ready(lease.conn, keyed)) return;
        std.log.err("run `pg-gql setup`; the database role needs: GRANT SELECT, INSERT, UPDATE{s} ON pggql_control.rate", .{if (keyed) ", DELETE" else ""});
        return error.RateStoreUnavailable;
    }

    /// Delivery records what it did beside each event.
    fn admitEventStore(self: *Server, io: std.Io) !void {
        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        if (try pg_gql.engine.event_store.ready(lease.conn)) return;
        std.log.err("run `pg-gql setup`; the database role needs: GRANT SELECT, INSERT, UPDATE, DELETE ON pggql_control.event, " ++
            "and SELECT, INSERT ON pggql_control.event_invocation", .{});
        return error.EventStoreUnavailable;
    }

    /// After a failover the old primary may answer again, still writable. It
    /// is on an earlier timeline than the one promoted, and is not used again.
    /// A standby has no timeline of its own to show.
    fn newestTimeline(self: *Server, connection: *pg_gql.pg_wire.Connection) bool {
        var found = connection.query("SELECT CASE WHEN pg_catalog.pg_is_in_recovery() THEN '0' " ++
            "ELSE pg_catalog.substr(pg_catalog.pg_walfile_name(pg_catalog.pg_current_wal_lsn()), 1, 8) END", &.{}) catch
            return self.timeline.load(.acquire) == 0;
        defer found.deinit();
        const current = std.fmt.parseInt(u32, found.rows[0].columns[0].?, 16) catch return false;
        const seen = self.timeline.fetchMax(current, .acq_rel);
        if (current >= seen) return true;
        std.log.warn("database refused: timeline {d} is behind {d}", .{ current, seen });
        return false;
    }

    const Tls = struct {
        options: pg_gql.pg_wire.Connection.Options,
        requested: ?pg_gql.pg_wire.Connection.Options.SslMode,
        root: ?[]const u8,
    };

    /// A standby of the primary's database, read while it keeps up.
    fn addStandby(self: *Server, tls: Tls, name: []const u8, host: []const u8, port: u16, pool_size: u16, max_lag_ms: u32) !void {
        if (max_lag_ms < 250 or max_lag_ms > @import("replica.zig").max_lag_limit_ms) return error.InvalidReplicaLag;
        const a = self.arena.allocator();
        var options = tls.options;
        options.host = try a.dupe(u8, host);
        options.port = port;
        options.ssl_mode = try startup_policy.databaseSslMode(host, null, tls.requested, tls.root);
        const standby = try a.create(@import("replica.zig").Replica);
        standby.* = .{ .name = try a.dupe(u8, name), .pool = .init(self.allocator, options, pool_size), .max_lag_ms = max_lag_ms };
        standby.pool.acquire_timeout_ms = self.pool.acquire_timeout_ms;
        standby.pool.max_idle_ms = self.pool.max_idle_ms;
        standby.pool.check = .{ .context = self, .run = admittedStandby };
        try self.standbys.append(a, standby);
    }

    /// A standby has no timeline to compare.
    fn admittedStandby(context: *anyopaque, connection: *pg_gql.pg_wire.Connection) bool {
        const self: *Server = @ptrCast(@alignCast(context));
        return self.sameProject(connection);
    }

    fn admitted(context: *anyopaque, connection: *pg_gql.pg_wire.Connection) bool {
        const self: *Server = @ptrCast(@alignCast(context));
        return self.newestTimeline(connection) and self.sameProject(connection);
    }

    /// The database is still the project this server was started for.
    fn sameProject(self: *Server, connection: *pg_gql.pg_wire.Connection) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const found = pg_gql.engine.isolation.read(arena.allocator(), connection) catch return false;
        pg_gql.engine.isolation.admit(found, if (self.has_tenancy) &self.tenancy else null) catch |err| {
            std.log.warn("database refused: {t}", .{err});
            return false;
        };
        if (self.has_tenancy) if (self.tenancy.release) |wanted| {
            if (!(pg_gql.engine.isolation.caughtUp(connection, self.tenancy.schema, wanted) catch false)) {
                std.log.warn("database refused: TenantBehind", .{});
                return false;
            }
        };
        return true;
    }

    /// The stored metadata stays logical; this tenant's tables are bound here.
    pub fn configured(self: *Server, arena: std.mem.Allocator, metadata: ?[]const u8, reasons: Reasons) !?pg_gql.schema.metadata.Metadata {
        const config = if (metadata) |text| try pg_gql.schema.metadata.parseReasoned(arena, text, reasons) else null;
        if (!self.has_tenancy or self.tenancy.schema.len == 0) return config;
        return try pg_gql.engine.tenancy.place(arena, config orelse return error.TenantSchemaRequiresMetadata, self.tenancy.schema);
    }

    /// The caller owns the result until it publishes it.
    pub fn compile(self: *Server, io: std.Io, metadata: ?[]const u8, reasons: Reasons) !*pg_gql.engine.revision.Generation {
        return self.compiled(io, metadata, true, reasons);
    }

    /// `exact` as `engine.events.verify` takes it.
    pub fn compiled(self: *Server, io: std.Io, metadata: ?[]const u8, exact: bool, reasons: Reasons) !*pg_gql.engine.revision.Generation {
        const generation = try pg_gql.engine.revision.Generation.create(self.allocator);
        errdefer generation.destroy();
        const arena = generation.arena.allocator();
        generation.metadata = if (metadata) |text| try arena.dupe(u8, text) else null;
        generation.results.max_bytes = self.cache_bytes;
        const config = try self.configured(arena, generation.metadata, reasons);
        const rows = try self.catalog(io, arena, config != null or self.tracked_tables != null or self.exports_catalog, config);
        var why: pg_gql.engine.Refusal = .{};
        generation.project = pg_gql.engine.compileProject(arena, .{
            .rows = rows,
            .metadata = config,
            .tables = self.tracked_tables,
            .shared = if (self.has_tenancy) self.tenancy.rows else null,
        }, &why) catch |err| {
            // What it says ends with the generation.
            if (reasons.into) |into| into.* = try why.dupe(reasons.arena);
            return err;
        };
        if (exact) for (rows.unindexed) |row| {
            if (pg_gql.schema.findCollection(&generation.project.model, row.schema_name, row.table_name) == null) continue;
            std.log.warn("{s}.{s}.{s} has no index for location: what is near reads the whole table. CREATE INDEX ON {s}.{s} USING gist ({s})", .{
                row.schema_name, row.table_name, row.column_name, row.schema_name, row.table_name, row.column_name,
            });
        };
        try generation.project.publishCommands(arena, self.config.modules);
        // A route to a database this server was not given would read another.
        for (generation.project.routing) |route| {
            if (std.mem.eql(u8, route.to, "primary")) continue;
            for (self.standbys.items) |standby| {
                if (std.mem.eql(u8, standby.name, route.to)) break;
            } else if (exact) return error.UnknownConnection;
        }
        if (generation.project.actions.anyAsynchronous()) try self.admitStore(io);
        if (config) |value| {
            var limited = value.limits.global.requests_per_minute != null;
            for (value.limits.roles.map.values()) |own| limited = limited or own.requests_per_minute != null;
            var keyed = value.limits.global.rate_key != null;
            for (value.limits.roles.map.values()) |own| keyed = keyed or own.rate_key != null;
            if (limited) try self.admitRateStore(io, keyed);
        }
        // An event nothing captures is lost, and nothing would say so.
        if (generation.project.events.len != 0) {
            var lease = try self.pool.acquire(io);
            defer lease.release(io);
            try pg_gql.engine.events.verify(arena, lease.conn, generation.project.events, exact);
            if (self.has_tenancy and self.tenancy.rows != null and !try pg_gql.engine.event_store.keepsRowTenant(lease.conn)) {
                std.log.err("run `pg-gql setup`: this database does not keep whose an event is", .{});
                return error.EventStoreUnavailable;
            }
        }
        for (generation.project.subscriptions) |subscription| {
            if (subscription.declared.url == null and !subscription.declared.manual) continue;
            try self.admitEventStore(io);
            break;
        }
        // A cursor nobody can sign would be a page nobody can continue.
        if (generation.project.pages.len != 0 and
            std.mem.trim(u8, self.config.get("PG_GQL_CURSOR_KEYS") orelse "", ",").len == 0) return error.CursorKeyRequired;
        generation.project.model.requires_tenant = self.has_tenancy;
        if (self.has_tenancy) generation.project.model.fence = .{ .scope = self.tenancy.schema, .tenant = self.tenancy.tenant, .epoch = self.tenancy.epoch };
        pg_gql.engine.identity.nameTenant(&generation.project.model, if (self.has_tenancy) self.tenancy.tenant else "");
        generation.manifest = try pg_gql.engine.bundle.manifest(arena, &generation.project, rows);
        // The digest leaves out what a client cannot see, such as which function measures.
        var named: std.crypto.hash.sha2.Sha256 = .init(.{});
        named.update(&generation.manifest.bundle);
        if (generation.metadata) |text| named.update(&try pg_gql.engine.bundle.textDigest(arena, text));
        named.final(&generation.scope);
        // The deployment's pin: this build, metadata and schema, or nothing.
        if (self.config.get("PG_GQL_CONTRACT")) |expected| if (!std.mem.eql(u8, expected, &generation.manifest.contract)) {
            std.log.warn("this deployment pins contract {s}; this build and database give {s}", .{ expected, &generation.manifest.contract });
            return error.IncompatibleContract;
        };
        if (self.has_tenancy) if (self.tenancy.contract) |expected| {
            if (!std.mem.eql(u8, expected, &generation.manifest.contract)) return error.IncompatibleTenant;
        };
        // A hook that would be asked without its secret is not served.
        var roles = generation.project.roles.valueIterator();
        while (roles.next()) |role| for (role.declared) |grant| for ([_]?pg_gql.schema.metadata.Validation{ grant.insert_validation, grant.update_validation, grant.delete_validation }) |hook| {
            if (hook) |declared| try self.requireSecrets(arena, declared.headers, reasons);
        };
        for (generation.project.actions.items) |action| try self.requireSecrets(arena, action.declared.headers, reasons);
        for (generation.project.subscriptions) |subscription| try self.requireSecrets(arena, subscription.declared.headers, reasons);
        for (generation.project.remotes.items) |remote| try self.requireSecrets(arena, remote.declared.headers, reasons);
        if (self.config.get("PG_GQL_UNAUTHORIZED_ROLE")) |name| {
            const role = generation.project.roles.getPtr(name) orelse return error.UnknownAnonymousRole;
            if (role.claim_names.count() != 0 or role.takes_session) return error.AnonymousRoleRequiresSessionClaims;
            // Whoever does not say who they are sees only tenants declared public.
            if (self.has_tenancy and self.tenancy.rows != null and self.tenancy.public == null and self.tenancy.public_directory == null) return error.AnonymousRoleNeedsTenant;
            generation.anonymous = role;
        }
        return generation;
    }

    fn requireSecrets(self: *Server, arena: std.mem.Allocator, headers: []const pg_gql.schema.metadata.Validation.Header, reasons: Reasons) !void {
        for (headers) |header| {
            const name = header.value_from_env orelse continue;
            if (self.config.get(try arena.dupeSentinel(u8, name, 0)) != null) continue;
            return reasons.refuse(error.MissingHookSecret, &.{}, "the header {s} takes its value from {s}, which the environment does not have", .{ header.name, name });
        }
    }

    /// Replaces the active revision, or leaves it untouched. `expected` is the
    /// revision the caller reviewed. The metadata file is rewritten first, so a
    /// restart serves what was activated.
    pub fn activate(self: *Server, io: std.Io, expected: []const u8, metadata: []const u8) !pg_gql.engine.bundle.Digest {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var broken: []const []const u8 = &.{};
        return self.activateReviewed(io, expected, metadata, false, .{ .arena = arena.allocator() }, &broken);
    }

    /// `activate`, naming in `broken` the `/api/v1/` operations the candidate
    /// would stop serving to existing clients. Unless `allow_breaking`, as for
    /// a revert, any refuses it. What `reasons` and `broken` are given is in
    /// the arena of `reasons`.
    pub fn activateReviewed(
        self: *Server,
        io: std.Io,
        expected: []const u8,
        metadata: []const u8,
        allow_breaking: bool,
        reasons: Reasons,
        broken: *[]const []const u8,
    ) !pg_gql.engine.bundle.Digest {
        const report = reasons.arena;
        if (self.metadata_path.len == 0) return error.NotFileBacked;
        self.publishing.lockUncancelable(io);
        defer self.publishing.unlock(io);
        const status = self.revisions.status(io);
        const stale = !std.mem.eql(u8, &status.revision, expected);
        if (!stale and status.draining) return error.RevisionDraining;

        const candidate = try self.compile(io, metadata, reasons);
        var published = false;
        defer if (!published) candidate.destroy();
        const revision = candidate.manifest.bundle;
        // Repeating an activation that already happened is not a conflict.
        if (stale) return if (std.mem.eql(u8, &status.revision, &revision)) revision else error.RevisionConflict;
        // The operator's view, so that taking access from a role is never held back.
        if (!allow_breaking) {
            const serving = self.revisions.pin(io);
            defer self.revisions.unpin(io, serving);
            const openapi = pg_gql.engine.openapi;
            const found = try openapi.breaking(
                report,
                try openapi.document(report, &serving.project, null),
                try openapi.document(report, &candidate.project, null),
                try openapi.date(report, std.Io.Clock.real.now(io).toSeconds()),
            );
            if (found.len != 0) {
                broken.* = found;
                return error.BreakingChange;
            }
        }
        // Where replicas follow the database, it decides first, and refuses a
        // replica that has not caught up.
        const next = self.followed + 1;
        if (self.sync_seconds != 0) {
            var lease = try self.pool.acquire(io);
            defer lease.release(io);
            lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 5000;
            const won = @import("revision_sync.zig").advance(lease.conn, self.scope(), self.followed, &revision, metadata) catch |err| {
                lease.markBrokenUnless(err);
                return err;
            };
            if (!won) return error.RevisionConflict;
        }
        try self.keep(io, candidate, metadata);
        // Only activation and following publish, and both hold `publishing`.
        self.revisions.publish(io, candidate, expected) catch unreachable;
        published = true;
        if (self.sync_seconds != 0) self.followed = next;
        std.log.info("bundle {s}", .{revision});
        return revision;
    }

    fn scope(self: *const Server) []const u8 {
        return if (self.has_tenancy) self.tenancy.schema else "";
    }

    /// Kept before it is served, so that it can always be restored.
    fn keep(self: *Server, io: std.Io, candidate: *const pg_gql.engine.revision.Generation, metadata: []const u8) !void {
        try self.remember(io, candidate);
        var file = try std.Io.Dir.cwd().createFileAtomic(io, self.metadata_path, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, metadata);
        try file.file.sync(io);
        try file.replace(io);
    }

    /// Takes up what another replica published since this one last did.
    fn follow(self: *Server, io: std.Io) !void {
        const sync = @import("revision_sync.zig");
        self.publishing.lockUncancelable(io);
        defer self.publishing.unlock(io);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const found: sync.Published = found: {
            var lease = try self.pool.acquire(io);
            defer lease.release(io);
            lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + 5000;
            const seen = sync.sequence(lease.conn, self.scope()) catch |err| {
                lease.markBrokenUnless(err);
                return err;
            };
            if (seen <= self.followed) return self.behind.store(false, .release);
            break :found sync.latest(arena.allocator(), lease.conn, self.scope()) catch |err| {
                lease.markBrokenUnless(err);
                return err;
            } orelse return;
        };
        const status = self.revisions.status(io);
        // The next look, once the requests under the older one have ended.
        if (status.draining) return;
        // Until it is served, this replica serves what was taken back.
        errdefer self.behind.store(true, .release);
        var why: pg_gql.engine.Refusal = .{};
        const candidate = self.compile(io, found.metadata, .{ .arena = arena.allocator(), .into = &why }) catch |err| {
            if (why.message.len != 0) std.log.warn("{f}", .{why});
            return err;
        };
        var published = false;
        defer if (!published) candidate.destroy();
        try self.keep(io, candidate, found.metadata);
        try self.revisions.publish(io, candidate, &status.revision);
        published = true;
        self.followed = found.sequence;
        self.behind.store(false, .release);
        std.log.info("bundle {s} (publication {d})", .{ candidate.manifest.bundle, found.sequence });
    }

    fn followRevisions(self: *Server) void {
        var threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        var waited_ms: u64 = 0;
        while (!self.stopping.load(.acquire)) {
            io.sleep(.fromMilliseconds(200), .awake) catch return;
            waited_ms += 200;
            if (waited_ms < @as(u64, self.sync_seconds) * 1000) continue;
            waited_ms = 0;
            self.follow(io) catch |err| std.log.warn("published revision not taken up: {t}", .{err});
        }
    }

    /// Every activated revision's metadata, beside the metadata file.
    pub fn revisionPath(self: *const Server, arena: std.mem.Allocator, revision: []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}.revisions/{s}.json", .{ self.metadata_path, revision });
    }

    fn remember(self: *Server, io: std.Io, generation: *const pg_gql.engine.revision.Generation) !void {
        const metadata = generation.metadata orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const path = try self.revisionPath(arena.allocator(), &generation.manifest.bundle);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, metadata);
        try file.file.sync(io);
        try file.replace(io);
    }

    /// Stops admitting, finishes the requests in progress, then stops services
    /// and frees the server.
    pub fn stop(self: *Server) void {
        self.drain();
        self.stopServices();
        self.revisions.deinit();
        self.hook_cache.deinit();
        if (self.shared_cache) |*shared| shared.client.deinit(self.threaded.io());
        self.pool.deinit();
        for (self.standbys.items) |standby| standby.pool.deinit();
        self.threaded.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    /// Blocks while the server serves.
    pub fn wait(self: *Server) void {
        if (self.accepting) |thread| {
            thread.join();
            self.accepting = null;
        }
    }

    fn drain(self: *Server) void {
        const io = self.threaded.io();
        self.stopping.store(true, .release);
        self.wait();
        // Has served what has bytes waiting, and closes the idle.
        if (self.dispatching) |thread| thread.join();
        self.dispatching = null;
        for (&self.managing) |*thread| {
            if (thread.*) |running| running.join();
            thread.* = null;
        }
        for (self.watching.items) |thread| thread.join();
        self.watching.items.len = 0;
        if (self.syncing) |thread| thread.join();
        self.syncing = null;
        if (self.reaping) |thread| thread.join();
        self.reaping = null;
        if (self.sharing) |thread| thread.join();
        self.sharing = null;
        if (self.listener) |*listener| listener.deinit(io);
        self.listener = null;
        if (self.management_listener) |*listener| listener.deinit(io);
        self.management_listener = null;
        for (self.crews()) |crew| if (crew.*) |*present| {
            present.finish(io);
            present.deinit();
            crew.* = null;
        };
        if (self.dispatcher) |*dispatcher| dispatcher.deinit();
        self.dispatcher = null;
        // After the crews, which have closed every WebSocket.
        self.live.stop();
        // Calls in flight get a grace to be recorded.
        if (self.delivering) |thread| {
            thread.join();
            self.delivering = null;
        }
        if (self.notifying) |thread| {
            thread.join();
            self.notifying = null;
        }
        // After the last request, and before the services an exporter may use stop.
        for (self.refreshing.items) |thread| thread.join();
        self.refreshing.items.len = 0;
        if (self.refreshing_operators) |thread| {
            thread.join();
            self.refreshing_operators = null;
        }
        if (self.exporting) |thread| {
            self.events.close(io);
            thread.join();
            self.exporting = null;
        }
        // Last, so what was logged while stopping goes too.
        if (self.signals.thread) |thread| {
            self.signals.closed.store(true, .release);
            thread.join();
            self.signals.thread = null;
        }
        logs.keep(null);
    }

    fn crews(self: *Server) [3]*?Crew {
        return .{ &self.alive, &self.ready, &self.crew };
    }

    fn stopServices(self: *Server) void {
        while (self.services_started > 0) {
            self.services_started -= 1;
            const service = self.config.services[self.services_started];
            service.stop(service.context);
        }
    }

    /// The Redis is not waited for: a server serves without it.
    fn openSharedCache(self: *Server, app: Config, a: std.mem.Allocator, io: std.Io) !void {
        const redis = @import("redis.zig");
        const url = app.getOr("PG_GQL_REDIS_URL", "");
        if (url.len == 0) {
            for ([_][:0]const u8{ "PG_GQL_REDIS_KEY", "PG_GQL_REDIS_CA_FILE", "PG_GQL_REDIS_TIMEOUT_MS" }) |name| if (app.get(name) != null) return error.RedisUrlRequired;
            return;
        }
        const address = try redis.Address.parse(a, url);
        const secret = app.getOr("PG_GQL_REDIS_KEY", "");
        if (secret.len < 32) return error.RedisKeyRequired;
        const ca_file = app.get("PG_GQL_REDIS_CA_FILE");
        if (ca_file != null and !address.tls) return error.InvalidRedisUrl;
        const timeout = try app.positive(u32, "PG_GQL_REDIS_TIMEOUT_MS", 25);
        if (timeout > 1000) return error.InvalidPositiveConfiguration;
        if (!address.tls and !address.loopback() and address.password.len != 0)
            std.log.warn("PG_GQL_REDIS_URL sends its password in the clear: use rediss:// outside a private network", .{});
        const workers = try app.positive(u16, "PG_GQL_HTTP_WORKERS", 16);
        self.shared_cache = .{
            .client = try .init(self.allocator, io, address, timeout, workers, if (ca_file) |path| try a.dupe(u8, path) else null),
            .keys = .from(secret),
            .identity = self.identity(app, io),
        };
    }

    /// Names this database among all that might share a Redis. What cannot be
    /// told apart is not shared.
    fn identity(self: *Server, app: Config, io: std.Io) [32]u8 {
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        const tenant: [2][]const u8 = if (self.has_tenancy) .{ self.tenancy.schema, self.tenancy.tenant } else .{ "", "" };
        for ([_][]const u8{
            pg_gql.version,                       app.getOr("PG_GQL_DB_HOST", "127.0.0.1"), app.getOr("PG_GQL_DB_PORT", "15432"),
            app.getOr("PG_GQL_DB_NAME", "pggql"), app.getOr("PG_GQL_DB_USER", "pggql"),     tenant[0],
            tenant[1],
        }) |part| {
            hash.update(part);
            hash.update(&.{0});
        }
        if (self.systemIdentifier(io)) |id| hash.update(&id) else |err| {
            std.log.warn("the database does not say which it is ({t}): this server shares no answers", .{err});
            var alone: [32]u8 = undefined;
            io.random(&alone);
            hash.update(&alone);
        }
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        return digest;
    }

    fn systemIdentifier(self: *Server, io: std.Io) ![20]u8 {
        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        var found = try lease.conn.query("SELECT system_identifier FROM pg_catalog.pg_control_system()", &.{});
        defer found.deinit();
        var id: [20]u8 = @splat(' ');
        const text = found.rows[0].columns[0] orelse return error.Unnamed;
        if (text.len > id.len) return error.Unnamed;
        @memcpy(id[0..text.len], text);
        return id;
    }

    /// Each provider checked, and its keys fetched, before anything listens.
    fn openProviders(self: *Server, app: Config, a: std.mem.Allocator) ![]const @import("jwt_session.zig").Config {
        const jwt = @import("jwt_session.zig");
        const written = try jwtProviders(app, a);
        const providers = try a.alloc(jwt.Config, written.len);
        for (written, providers, 0..) |given, *config, index| {
            const sources = @as(usize, @intFromBool(given.hs256_key != null)) + @intFromBool(given.jwks_url != null) +
                @intFromBool(given.jwks_file != null);
            // One source of keys: a shared one, or one set, by default the issuer's own.
            if (sources > 1 or given.issuer.len == 0 or given.audience.len == 0 or given.audience_claim.len == 0) return error.InvalidJwtConfiguration;
            if (given.hs256_key) |key| if (key.len < 32) return error.InvalidJwtConfiguration;
            // The issuer alone picks the provider.
            for (written[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.issuer, given.issuer)) return error.InvalidJwtConfiguration;
            }
            if (given.allowed_skew > jwt.max_skew_seconds) return error.InvalidJwtConfiguration;
            config.* = .{
                .token = .{
                    .key = given.hs256_key orelse "",
                    .issuer = given.issuer,
                    .audience = given.audience,
                    .audience_claim = given.audience_claim,
                    .skew_seconds = given.allowed_skew,
                },
                .source = try jwt.Source.parse(given.header),
            };
            if (given.claims) |claims| config.claims = try jwt.layout.parse(a, try std.json.Stringify.valueAlloc(a, claims, .{}));
            if (given.hs256_key != null) continue;
            const store = try self.openKeys(a, if (given.jwks_url) |url|
                .{ .url = url }
            else if (given.jwks_file) |path| .{ .file = path } else .{ .issuer = given.issuer });
            try self.jwks.append(a, store);
            config.token.keys = store;
        }
        if (self.jwks.items.len != 0) {
            self.jwks_refresh_seconds = try app.positive(u32, "PG_GQL_JWT_JWKS_REFRESH_SECONDS", 60);
            if (self.jwks_refresh_seconds > @import("jwt").jwks.max_stale_seconds / 2) return error.InvalidJwtConfiguration;
        }
        return providers;
    }

    /// A key set read once, so a provider that cannot be used stops the start.
    fn openKeys(self: *Server, a: std.mem.Allocator, source: @import("jwt").jwks.Source) !*@import("jwt").jwks.Store {
        switch (source) {
            .file => {},
            // Keys fetched in the clear could be replaced on the way.
            .url, .issuer => |url| if (!@import("http_client").secure(url)) return error.InsecureJwkSetUrl,
        }
        const store = try a.create(@import("jwt").jwks.Store);
        store.* = .{ .io = self.threaded.io(), .source = switch (source) {
            inline else => |place, tag| @unionInit(@import("jwt").jwks.Source, @tagName(tag), try a.dupe(u8, place)),
        } };
        store.refresh(self.allocator) catch |err| {
            std.log.err("no signing keys from {s}: {t}", .{ switch (source) {
                inline else => |place| place,
            }, err });
            return err;
        };
        return store;
    }

    fn refreshKeys(self: *Server, store: *@import("jwt").jwks.Store) void {
        const io = self.threaded.io();
        var waited_ms: u64 = 0;
        while (!self.stopping.load(.acquire)) {
            io.sleep(.fromMilliseconds(200), .awake) catch return;
            waited_ms += 200;
            const rotated = store.wanted.load(.acquire) and waited_ms >= @import("jwt").jwks.min_refresh_seconds * 1000;
            if (!rotated and waited_ms < @as(u64, self.jwks_refresh_seconds) * 1000) continue;
            waited_ms = 0;
            store.wanted.store(false, .release);
            store.refresh(self.allocator) catch |err| std.log.warn("JWK set not refreshed: {t}", .{err});
        }
    }

    /// True once a connection waits; false once the server is stopping.
    fn awaitReadable(self: *Server, socket: std.Io.net.Socket.Handle, limit_ms: ?i64) !bool {
        var waited: i64 = 0;
        while (!self.stopping.load(.acquire)) {
            var fds = [_]std.posix.pollfd{.{ .fd = socket, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, stop_check_ms) != 0) return true;
            waited += stop_check_ms;
            if (limit_ms) |limit| if (waited >= limit) return false;
        }
        return false;
    }
};

/// The stock entry point: `--help` lists every setting, `--version` prints
/// the release, and a startup failure is one line on stderr and exit status 1
/// rather than a stack trace. Applications call this from their own `main`.
pub fn main(minimal: std.process.Init.Minimal, app: Config) u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var buffer: [4096]u8 = undefined;
    var arguments = minimal.args.iterate();
    _ = arguments.skip();
    if (arguments.next()) |argument| {
        var out = std.Io.File.stdout().writerStreaming(io, &buffer);
        const ok = if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h"))
            writeHelp(&out.interface)
        else if (std.mem.eql(u8, argument, "--version"))
            out.interface.print("pg-gql-server {s}\n", .{pg_gql.version})
        else {
            std.debug.print("pg-gql-server: unknown argument '{s}'; configuration is by PG_GQL_* environment variables (see --help)\n", .{argument});
            return 2;
        };
        ok catch return 1;
        out.interface.flush() catch return 1;
        return 0;
    }
    run(app) catch |err| {
        std.debug.print("pg-gql-server: cannot start: {t}{s}\n", .{ err, startupHint(err) });
        return 1;
    };
    return 0;
}

pub fn writeHelp(out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.print(
        \\pg-gql-server {s}: GraphQL and REST over PostgreSQL.
        \\
        \\Usage: pg-gql-server [--help | --version]
        \\
        \\Configured entirely by environment variables; an unknown PG_GQL_*
        \\variable is refused at startup. Defaults are in brackets.
        \\
    , .{pg_gql.version});
    for (Config.settings) |setting| {
        const help = setting.help orelse {
            try out.print("\n{s}:\n", .{setting.name});
            continue;
        };
        try out.print("  PG_GQL_{s}", .{setting.name});
        const width = "PG_GQL_".len + setting.name.len;
        if (width >= 38) {
            try out.writeByte('\n');
            try out.splatByteAll(' ', 42);
        } else try out.splatByteAll(' ', 40 - width);
        try out.print("{s}\n", .{help});
    }
}

fn startupHint(err: anyerror) []const u8 {
    return switch (err) {
        error.UnconfiguredAuthentication => " (set PG_GQL_ADMIN_SECRET, or PG_GQL_DEV_MODE=true on a loopback listener)",
        error.UnknownSetting => " (a PG_GQL_* variable is misspelled or retired; see --help)",
        error.ConnectionFailed => " (PostgreSQL unreachable or refused the login; check PG_GQL_DB_*, and docs/operations/scaling.md for a pooler)",
        error.InvalidPositiveConfiguration, error.InvalidCharacter, error.Overflow => " (a numeric PG_GQL_* setting is malformed or zero; see --help)",
        error.AddressInUse => " (PG_GQL_LISTEN_PORT or PG_GQL_MANAGEMENT_PORT is taken)",
        error.InsecureJwkSetUrl => " (an identity provider must be https, or http on this machine's loopback address)",
        error.IssuerMismatch => " (the provider's discovery document names another issuer; the setting must match it exactly)",
        error.InvalidDiscoveryDocument, error.JwkSetUnavailable => " (the provider did not answer with its keys; check the issuer, or set the JWKS URL if it has no OpenID Connect discovery)",
        error.FileNotFound => " (a configured file path does not exist)",
        else => "",
    };
}

/// Serves until the process is stopped. Configuration comes from the
/// `PG_GQL_*` environment variables.
pub fn run(app: Config) !void {
    // Debug builds keep leak and use-after-free detection; release builds
    // must not pay for it on every allocation. Theirs is libc's: what is
    // freed goes back to where it came from. `smp_allocator` keeps it for the
    // freeing thread's slot, and threads change slots when they collide, so
    // the free memory can sit where nobody looks and the process grow.
    const debug = @import("builtin").mode == .debug;
    returnLargeBlocks();
    var gpa: std.heap.DebugAllocator(.{}) = .{};
    defer if (debug) {
        _ = gpa.deinit();
    };
    const server = try Server.start(if (debug) gpa.allocator() else std.heap.c_allocator, app) orelse return;
    stopOnSignal(&server.stopping);
    server.wait();
    server.stop();
}

/// Has glibc map every block of a megabyte or more by itself, so that freeing
/// one gives it back. It raises that limit to 32 MB as such blocks are freed,
/// and keeps what is smaller in each thread's heap.
fn returnLargeBlocks() void {
    if (!@import("builtin").target.isGnuLibC()) return;
    const mallopt = @extern(*const fn (c_int, c_int) callconv(.c) c_int, .{ .name = "mallopt" });
    const mmap_threshold = -3;
    if (mallopt(mmap_threshold, 1024 * 1024) == 0) std.log.warn("large blocks of memory may be kept", .{});
}

var signalled: ?*std.atomic.Value(bool) = null;

fn requestStop(_: std.posix.SIG) callconv(.c) void {
    if (signalled) |stopping| stopping.store(true, .release);
}

/// SIGTERM and SIGINT drain as `Server.stop` does; a second one ends the
/// process as it would have without this.
fn stopOnSignal(stopping: *std.atomic.Value(bool)) void {
    signalled = stopping;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = requestStop },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESETHAND,
    };
    std.posix.sigaction(.TERM, &action, null);
    std.posix.sigaction(.INT, &action, null);
}

fn acceptWorker(self: *Server) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const listener = &self.listener.?;

    while (!self.stopping.load(.acquire)) {
        const ready = self.awaitReadable(listener.socket.handle, null) catch |err| {
            std.log.err("accept failed: {t}", .{err});
            continue;
        };
        if (!ready) return;
        const stream = listener.accept(io) catch |err| {
            std.log.err("accept failed: {t}", .{err});
            // Out of descriptors, the listener stays readable.
            _ = std.c.poll(undefined, 0, 50);
            continue;
        };
        _ = self.metrics.connections.fetchAdd(1, .monotonic);
        if (!self.dispatcher.?.admit(io, stream)) {
            _ = self.metrics.rejected.fetchAdd(1, .monotonic);
            stream.close(io);
        }
    }
}

/// No more connections than leave `reserved` descriptors for the database, the
/// logs and the other listener. Each may need two: its own, and that of a
/// service called for it.
fn connectionLimit(wanted: usize, reserved: usize, workers: usize) usize {
    // It is lower than it may be only for old programs, which use select().
    std.process.raiseFileDescriptorLimit();
    const allowed = std.posix.getrlimit(.NOFILE) catch return wanted;
    const room: usize = @intCast(@min(allowed.cur, std.math.maxInt(u32)));
    const limit = @min(wanted, @max((room -| reserved) / 2, workers + 1));
    if (limit < wanted) std.log.warn("holding at most {d} connections, not {d}: the open file limit is {d}", .{ limit, wanted, room });
    return limit;
}

fn dispatchWorker(self: *Server) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    self.dispatcher.?.run(threaded.io(), &self.stopping);
}

fn deliveryWorker(self: *Server) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    var worker: @import("action_delivery.zig").Worker = .{
        .allocator = self.allocator,
        .pool = &self.pool,
        .revisions = &self.revisions,
        .environment = self.context.environment,
        .stopping = &self.stopping,
    };
    worker.run(threaded.io());
}

fn eventWorker(self: *Server) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    var worker: @import("event_delivery.zig").Worker = .{
        .allocator = self.allocator,
        .pool = &self.pool,
        .revisions = &self.revisions,
        .environment = self.context.environment,
        .tenant = if (self.has_tenancy) self.tenancy.tenant else null,
        .epoch = if (self.has_tenancy) self.tenancy.epoch else 0,
        .stopping = &self.stopping,
        .cleanup_ms = @as(i64, self.event_cleanup_seconds) * std.time.ms_per_s,
    };
    worker.run(threaded.io());
}

fn keepShared(self: *Server) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    self.shared_cache.?.client.keep(threaded.io(), &self.stopping);
}

fn reapIdle(self: *Server) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    while (!self.stopping.load(.acquire)) {
        io.sleep(.fromMilliseconds(200), .awake) catch return;
        self.pool.reap(io);
        for (self.standbys.items) |standby| standby.pool.reap(io);
    }
}

fn watchReplica(self: *Server, standby: *@import("replica.zig").Replica) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    standby.watch(threaded.io(), &self.pool, &self.stopping);
}

fn exportWorker(self: *Server) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    self.events.run(threaded.io());
}

const Signals = struct {
    metrics_url: []const u8 = "",
    logs_url: []const u8 = "",
    metrics_seconds: u32 = 60,
    headers: []const std.http.Header = &.{},
    queue: logs.Queue = undefined,
    thread: ?std.Thread = null,
    closed: std.atomic.Value(bool) = .init(false),
};

/// The content type, then `PG_GQL_OTLP_HEADERS`: a JSON list of names and values.
fn collectorHeaders(a: std.mem.Allocator, given: ?[]const u8) ![]const std.http.Header {
    var out: std.ArrayListUnmanaged(std.http.Header) = .empty;
    try out.append(a, .{ .name = "content-type", .value = "application/json" });
    if (given) |text| {
        const listed = std.json.parseFromSliceLeaky([]const std.http.Header, a, text, .{ .allocate = .alloc_always }) catch return error.InvalidOtlpHeaders;
        for (listed) |header| {
            if (header.name.len == 0 or std.mem.indexOfAny(u8, header.value, "\r\n") != null) return error.InvalidOtlpHeaders;
            for (header.name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidOtlpHeaders;
            try out.append(a, header);
        }
    }
    return out.items;
}

/// Sends log lines each second and metrics each interval, and both once more
/// on the way out. A failure is counted, not logged: the log is what is sent.
fn signalWorker(self: *Server) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const signals = &self.signals;
    const started = unixNs();
    var measured = pg_gql.pg_wire.monotonicMs();
    while (true) {
        const closing = signals.closed.load(.acquire);
        if (signals.logs_url.len != 0) sendLogs(self, io) catch {
            _ = self.metrics.telemetry_failures.fetchAdd(1, .monotonic);
        };
        const now = pg_gql.pg_wire.monotonicMs();
        if (signals.metrics_url.len != 0 and (closing or now - measured >= @as(i64, signals.metrics_seconds) * std.time.ms_per_s)) {
            measured = now;
            sendMetrics(self, io, started) catch {
                _ = self.metrics.telemetry_failures.fetchAdd(1, .monotonic);
            };
        }
        if (closing) return;
        var waited: u32 = 0;
        while (waited < 5 and !signals.closed.load(.acquire)) : (waited += 1) io.sleep(.fromMilliseconds(200), .awake) catch return;
    }
}

fn unixNs() u64 {
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &now);
    return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
}

fn sendLogs(self: *Server, io: std.Io) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const batch = try arena.allocator().alloc(logs.Line, 64);
    // No more than a queue's worth at once, however fast lines arrive.
    var sent: usize = 0;
    while (sent < self.signals.queue.lines.len) {
        const taken = self.signals.queue.take(batch);
        _ = self.metrics.telemetry_dropped.fetchAdd(taken.dropped, .monotonic);
        if (taken.count == 0) return;
        sent += taken.count;
        const otlp = @import("otlp.zig");
        try otlp.post(io, arena.allocator(), self.signals.logs_url, self.signals.headers, try otlp.encodeLogs(arena.allocator(), batch[0..taken.count]));
    }
}

fn sendMetrics(self: *Server, io: std.Io, started: u64) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const otlp = @import("otlp.zig");
    const text = try routes.metricsText(a, io, &self.context);
    try otlp.post(io, a, self.signals.metrics_url, self.signals.headers, try otlp.encodeMetrics(a, text, started, unixNs()));
}

/// Who asked for what, for every write, refusal and failed request. Written
/// by the request's own thread, so unlike an event it cannot be dropped.
fn audit(event: *const Event) void {
    const seen = &routes.observed;
    const refused = event.status == 401 or event.status == 403 or event.status == 429 or event.status >= 500;
    if (!event.write and event.errors == 0 and !refused) return;
    if (event.route == .health) return;
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    std.json.Stringify.value(.{
        .trace_id = @as([]const u8, &event.trace_id),
        .route = event.route,
        .operation = event.operation,
        .role = if (seen.role.len == 0) null else seen.role,
        .user = if (seen.user_len == 0) null else seen.user[0..seen.user_len],
        .tenant = if (seen.tenant_len == 0) null else seen.tenant[0..seen.tenant_len],
        .write = event.write,
        .status = event.status,
        .errors = event.errors,
        .sqlstate = if (event.sqlstate) |*state| @as([]const u8, state) else null,
        .duration_ms = event.duration_ms,
    }, .{}, &writer) catch return;
    std.log.info("audit {s}", .{writer.buffered()});
}

pub fn record(self: *Server, io: std.Io, method: std.http.Method) void {
    const spans = &pg_gql.pg_wire.trace.spans;
    if (spans.has(.sql)) pg_gql.pg_wire.trace.since(.respond);
    const duration_us = pg_gql.pg_wire.trace.nowUs() -| spans.started_us;
    const event: Event = .{
        .trace_id = pg_gql.pg_wire.trace.id()[0..32].*,
        .method = method,
        .route = routes.observed.route,
        .operation = routes.observed.operation,
        .status = routes.observed.status,
        .errors = routes.observed.errors,
        .sqlstate = pg_gql.pg_wire.trace.sqlstate(),
        .duration_ms = duration_us / std.time.us_per_ms,
        .duration_us = duration_us,
        .write = routes.observed.write,
        .parent_span = routes.observed.parent_span,
        .spans = spans.*,
    };
    self.metrics.observe(&event);
    audit(&event);
    if (self.exporting != null) self.events.record(io, event);
}

/// What the crew does with a connection that has something for it.
fn serveConnection(context: *anyopaque, io: std.Io, given: Dispatcher.Conn) void {
    const self: *Server = @ptrCast(@alignCast(context));
    const dispatcher = &self.dispatcher.?;
    var conn = given;
    // The server is stopping, and this client is still reading.
    if (conn.unsent.items.len != 0) {
        dispatcher.deliver(io, &conn);
        return dispatcher.close(io, conn);
    }
    const keep = if (conn.upgraded != null) self.live.serve(io, &conn) else handleConnection(self, io, &conn, &self.context, self.timeouts.max_requests) catch |err| failed: {
        if (err != error.HttpConnectionClosing) std.log.err("request handling failed trace={s}: {t}", .{ pg_gql.pg_wire.trace.id(), err });
        break :failed false;
    };
    if (keep and dispatcher.park(io, conn)) return;
    if (conn.upgraded) |socket| {
        // The server stopped during the turn, so the next one says goodbye.
        if (keep) _ = self.live.serve(io, &conn);
        self.live.close(io, @ptrCast(@alignCast(socket)));
    }
    conn.upgraded = null;
    dispatcher.finish(io, conn);
}

/// A browser opens connections it never uses; one must not hold up the rest.
const management_workers = 4;

/// One request per connection.
fn managementWorker(self: *Server) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const listener = &self.management_listener.?;

    while (!self.stopping.load(.acquire)) {
        const stream = accepted: {
            self.management_turn.lockUncancelable(io);
            defer self.management_turn.unlock(io);
            const ready = self.awaitReadable(listener.socket.handle, null) catch |err| {
                std.log.err("management accept failed: {t}", .{err});
                continue;
            };
            if (!ready) return;
            break :accepted listener.accept(io) catch |err| {
                std.log.err("management accept failed: {t}", .{err});
                continue;
            };
        };
        defer stream.close(io);
        _ = self.metrics.active.fetchAdd(1, .monotonic);
        defer _ = self.metrics.active.fetchSub(1, .monotonic);
        http_transport.setNonblocking(stream.socket.handle) catch continue;
        // Nothing sent within the idle deadline; the next caller is waiting.
        const sent = self.awaitReadable(stream.socket.handle, self.timeouts.idle_ms) catch false;
        if (!sent) continue;
        var conn: Dispatcher.Conn = .{ .stream = stream };
        _ = handleConnection(self, io, &conn, &self.management_context, 1) catch |err| {
            if (err != error.HttpConnectionClosing) std.log.err("management request failed: {t}", .{err});
        };
    }
}

/// Answers what has arrived on `conn`. True where the connection stays open and
/// goes back to wait for the next request.
fn handleConnection(
    self: *Server,
    io: std.Io,
    conn: *Dispatcher.Conn,
    ctx: *const routes.ServerContext,
    max_requests: u16,
) !bool {
    var read_buf: [16 * 1024]u8 = undefined;
    var write_buf: [16 * 1024]u8 = undefined;
    var stream_reader = DeadlineReader.init(io, conn.stream, &read_buf);
    var stream_writer = DeadlineWriter.init(io, conn.stream.socket.handle, &write_buf, self.timeouts.write_ms);
    // What a client does not take at once is the dispatcher's to send.
    var rest: DeadlineWriter.Rest = .{ .allocator = self.allocator };
    defer conn.unsent = rest.bytes;
    if (ctx.surface == .public) stream_writer.rest = &rest;

    var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);
    while (conn.served < max_requests) {
        // Head and body share the deadline, less what arriving has taken.
        stream_reader.begin(@max(self.timeouts.read_ms - conn.spent_ms, 100));
        conn.spent_ms = 0;
        stream_writer.begin();
        var request = http_server.receiveHead() catch |err| {
            if (DeadlineReader.timedOut(&stream_reader.interface)) {
                _ = ctx.metrics.read_timeouts.fetchAdd(1, .monotonic);
                return false;
            }
            // The client's mistake, answered and counted, not logged as ours.
            const refusal: ?[]const u8 = switch (err) {
                error.HttpHeadersInvalid => "400 Bad Request",
                error.HttpHeadersOversize => "431 Request Header Fields Too Large",
                else => null,
            };
            const status = refusal orelse return err;
            _ = ctx.metrics.malformed.fetchAdd(1, .monotonic);
            refuseHead(&stream_writer.interface, status);
            conn.unread = true;
            return false;
        };
        if (!http_transport.wellFormed(request.head_buffer)) {
            _ = ctx.metrics.malformed.fetchAdd(1, .monotonic);
            refuseHead(&stream_writer.interface, "400 Bad Request");
            conn.unread = true;
            return false;
        }
        _ = ctx.metrics.requests.fetchAdd(1, .monotonic);
        routes.beginRequest(io, request.head_buffer);
        routes.client_peer = conn.stream.socket.address;
        const method = request.head.method;
        defer record(self, io, method);
        if (ctx.surface == .public and ctx.graphql and @import("live.zig").asked(&request)) {
            // What follows goes to the socket by another way, and must not
            // overtake this answer.
            stream_writer.rest = null;
            const socket = try self.live.open(io, &request, conn.stream, ctx) orelse return false;
            conn.upgraded = socket;
            return self.live.serve(io, conn);
        }
        conn.served += 1;
        // Nothing in the answer tells a client of HTTP/1.0 that it may stay.
        if (conn.served == max_requests or request.head.version == .@"HTTP/1.0" or self.stopping.load(.acquire)) request.head.keep_alive = false;
        if (request.head.transfer_encoding != .none and request.head.content_length != null) {
            request.head.keep_alive = false;
            try routes.respondJson(&request, "{\"error\":\"ambiguous request body framing\"}", .bad_request);
            conn.unread = true;
            return false;
        }
        serveRequest(self, io, &request, ctx) catch |err| {
            if (stream_writer.timed_out) {
                _ = ctx.metrics.write_timeouts.fetchAdd(1, .monotonic);
                return false;
            }
            return err;
        };
        if (DeadlineReader.timedOut(&stream_reader.interface)) _ = ctx.metrics.read_timeouts.fetchAdd(1, .monotonic);
        if (!request.head.keep_alive or http_server.reader.state != .ready) {
            conn.unread = routes.observed.unread;
            return false;
        }
        // Pipelined requests are already here; anything else is waited for elsewhere.
        if (stream_reader.interface.buffered().len == 0) return true;
        // More is not answered to a client that has yet to read this, nor by a
        // crew that is there for something else.
        if (rest.bytes.items.len != 0 or conn.crew != null) {
            conn.unread = true;
            return false;
        }
    }
    return false;
}

/// Answers a request whose head could not be read, then the connection closes.
fn refuseHead(out: *std.Io.Writer, status: []const u8) void {
    const body = "{\"error\":\"malformed request head\"}";
    out.print("HTTP/1.1 {s}\r\nconnection: close\r\ncontent-type: application/json\r\ncontent-length: {d}\r\n\r\n", .{ status, body.len }) catch return;
    out.writeAll(body) catch return;
    out.flush() catch {};
}

/// `ctx` for one caller of a server whose tenants share tables: what it counts,
/// sends and records is that tenant's. `held` outlives the result.
pub fn forTenant(ctx: *const routes.ServerContext, held: *pg_gql.engine.Tenancy, pinned: ?pg_gql.engine.tenancy.Pinned) routes.ServerContext {
    var own = ctx.*;
    const serving = ctx.tenancy orelse return own;
    const tenant = pinned orelse return own;
    if (serving.rows == null) return own;
    held.* = serving.*;
    held.tenant = tenant.id;
    own.tenancy = held;
    own.environment.tenant = tenant.id;
    return own;
}

/// `ctx` as the pinned revision serves it.
pub fn contextOf(ctx: *const routes.ServerContext, generation: *pg_gql.engine.revision.Generation) routes.ServerContext {
    var pinned = ctx.*;
    pinned.routing = generation.project.routing;
    pinned.schema_model = &generation.project.model;
    pinned.type_system = &generation.project.types;
    pinned.roles = generation.project.roles;
    pinned.commands = generation.project.commands;
    pinned.actions = generation.project.actions;
    pinned.remotes = generation.project.remotes;
    pinned.subscriptions = generation.project.subscriptions;
    pinned.results = &generation.results;
    pinned.shared_scope = &generation.scope;
    pinned.joins = generation.project.joins;
    pinned.entities = generation.project.entities;
    pinned.endpoints = generation.project.endpoints;
    pinned.documents = generation.project.documents;
    pinned.pages = generation.project.pages;
    pinned.anonymous_role = generation.anonymous;
    return pinned;
}

/// One request sees one revision, from routing to the last byte.
fn serveRequest(self: *Server, io: std.Io, request: *std.http.Server.Request, ctx: *const routes.ServerContext) !void {
    // Pins for itself: activation must not wait for its own request.
    const target = request.head.target;
    if (ctx.surface == .management) if (self.console) |*files| if (try files.answer(request)) return;
    if (ctx.surface == .management and (std.mem.eql(u8, target, "/revision") or
        std.mem.startsWith(u8, target, "/revision/") or std.mem.eql(u8, target, "/operations") or
        std.mem.eql(u8, target, "/openapi") or std.mem.startsWith(u8, target, "/openapi?") or
        std.mem.eql(u8, target, "/audit") or std.mem.eql(u8, target, "/explain") or std.mem.eql(u8, target, "/inconsistencies") or std.mem.eql(u8, target, "/events") or std.mem.startsWith(u8, target, "/events/") or std.mem.startsWith(u8, target, "/events?")))
    {
        // A browser manages revisions only from the console served here, or the
        // one an operator named.
        var own_buffer: [startup_policy.max_origin]u8 = undefined;
        const own = if (self.console != null) @import("console_files.zig").ownOrigin(request, &own_buffer) else null;
        if (self.console_origin.len != 0 or own != null) {
            var console = ctx.*;
            var origins: [2 * startup_policy.max_origin + 1]u8 = undefined;
            console.cors_origins = if (self.console_origin.len == 0) own.? else if (own) |first|
                std.fmt.bufPrint(&origins, "{s},{s}", .{ first, self.console_origin }) catch return error.InvalidCorsOrigin
            else
                self.console_origin;
            // Also refuses a Host that is not this machine.
            console.dev_mode = false;
            if (!routes.loopbackHost(request)) return routes.respondJson(request, "{\"error\":\"host not allowed\"}", .forbidden);
            if (try routes.screenOrigin(request, &console)) return;
        }
        return @import("revision_route.zig").handle(self, io, request);
    }
    const generation = self.revisions.pin(io);
    defer self.revisions.unpin(io, generation);
    const pinned = contextOf(ctx, generation);
    return routes.handle(self.allocator, io, request, &pinned);
}

// `run`'s body (where `routes` is actually referenced) isn't analyzed by
// the test runner, so without this, routes.zig -- and transitively
// refused.zig -- would never be analyzed and their test
// blocks would silently never run. Same pattern as every other root.zig in
// this codebase (see e.g. graphql_parser/root.zig).
test {
    std.testing.refAllDecls(@This());
    _ = Dispatcher;
    _ = routes;
    _ = startup_policy;
    _ = logs;
    _ = @import("otlp.zig");
    _ = @import("console_files.zig");
    _ = @import("redis.zig");
    _ = @import("shared_cache.zig");
}

test "every PG_GQL_* name the server reads is a described setting, and --help lists each" {
    const whole = @embedFile("server.zig");
    // The server's own code, not the names the tests spell.
    const source = whole[0 .. std.mem.indexOf(u8, whole, "\ntest \"") orelse whole.len];
    var help: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer help.deinit();
    try writeHelp(&help.writer);
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, source, at, "\"PG_GQL_")) |start| {
        at = start + "\"PG_GQL_".len;
        const end = std.mem.indexOfScalarPos(u8, source, at, '"') orelse break;
        const name = source[at..end];
        // The bare prefix, and names this test itself spells.
        if (name.len == 0 or std.mem.indexOfAny(u8, name, " *") != null) continue;
        if (!Config.known(source[start + 1 .. end])) {
            std.debug.print("undescribed setting PG_GQL_{s}\n", .{name});
            return error.UndescribedSetting;
        }
    }
    for (Config.settings) |setting| if (setting.help != null) {
        var line: [64]u8 = undefined;
        const listed = try std.fmt.bufPrint(&line, "  PG_GQL_{s}", .{setting.name});
        const found = std.mem.indexOf(u8, help.written(), listed) orelse return error.SettingNotListed;
        // The whole name, not a prefix of a longer one.
        try std.testing.expect(std.ascii.isWhitespace(help.written()[found + listed.len]));
    };
    try std.testing.expect(!Config.known("PG_GQL_POOLSIZE"));
    // A section heading is not a setting.
    try std.testing.expect(!Config.known("PG_GQL_Telemetry"));
}
