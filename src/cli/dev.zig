//! `dev <app>`: a PostgreSQL container, the app's migrations and seed, then the
//! app itself. Data survives restarts; a migration or seed edited after it ran
//! is an error, never silently skipped. `ops` and `call` use the running app.

const std = @import("std");
const pg_gql = @import("pg_gql");
const scaffold = @import("scaffold.zig");
const setup = @import("setup.zig");

const isolation = pg_gql.engine.isolation;
const Manifest = pg_gql.engine.tenancy.Manifest;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;

const image = "postgres@sha256:fe03a7605299a34ddf5e4f285dff78c3d7190a576b3c6b46f2fcff69f4bffd54";
const state_path = ".pg-gql/dev.json";

pub const State = struct {
    container: []const u8,
    password: []const u8,
    admin_secret: []const u8,
    port: u16,
    management_port: u16,

    pub fn url(self: State, arena: Allocator, port: u16) ![]const u8 {
        _ = self;
        return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{port});
    }
};

pub fn load(arena: Allocator, io: Io, app: []const u8) !State {
    const path = try std.fs.path.join(arena, &.{ app, state_path });
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => return error.DevNotStarted,
        else => return err,
    };
    return std.json.parseFromSliceLeaky(State, arena, text, .{});
}

const Runner = struct {
    arena: Allocator,
    io: Io,
    environment: *const std.process.Environ.Map,

    const Result = struct { ok: bool, out: []const u8 };

    fn capture(self: Runner, argv: []const []const u8, environment: ?*const std.process.Environ.Map) !Result {
        const result = try std.process.run(self.arena, self.io, .{ .argv = argv, .environ_map = environment });
        return .{ .ok = result.term.success(), .out = std.mem.trim(u8, result.stdout, " \r\n") };
    }

    fn docker(self: Runner, argv: []const []const u8) !Result {
        return self.capture(try std.mem.concat(self.arena, []const u8, &.{ &.{"docker"}, argv }), null);
    }
};

fn hex(arena: Allocator, bytes: []const u8) ![]const u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return arena.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
}

fn secret(arena: Allocator, io: Io) ![]const u8 {
    var bytes: [32]u8 = undefined;
    io.random(&bytes);
    return arena.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
}

/// Whether something already answers there. A bind probe would also refuse a
/// port that our own last run only just closed.
fn listening(io: Io, port: u16) !bool {
    const address = try Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = address.connect(io, .{ .mode = .stream }) catch |err| switch (err) {
        error.ConnectionRefused => return false,
        else => return err,
    };
    stream.close(io);
    return true;
}

fn sqlFailure(err: anyerror) anyerror {
    return if (err == error.ServerError) error.SqlFailed else err;
}

/// Binds the database to the app's declaration and runs what it lacks, with the
/// lock and ledger `setup` and `migrate` use. The seed runs once.
fn apply(arena: Allocator, io: Io, directory: Io.Dir, manifest: Manifest, port: u16, password: []const u8) !void {
    const connection = try pg_gql.pg_wire.Connection.connect(arena, .{ .host = "127.0.0.1", .port = port, .user = "pggql", .password = password, .database = "pggql" });
    defer connection.close();
    _ = try isolation.lock(arena, connection, .{ .project = manifest.project, .model = .database, .target = manifest.tenants[0].target });
    try setup.placeTenants(arena, connection, manifest, manifest.tenants[0].target);

    const migrations = try setup.migrations(arena, io, directory, "migrations");
    const missing = isolation.pending(arena, connection, "", migrations) catch |err| switch (err) {
        error.ChecksumMismatch, error.OutOfOrderMigration, error.OlderRelease => return error.StaleFixture,
        else => return err,
    };
    for (missing) |migration| {
        _ = isolation.apply(arena, connection, "", migration) catch |err| return sqlFailure(err);
        std.log.info("applied {s}", .{migration.name});
    }
    if (directory.readFileAlloc(io, "dev/seed.sql", arena, .limited(1024 * 1024))) |sql| {
        const applied = isolation.apply(arena, connection, "", .{ .name = "seed", .sql = sql }) catch |err| switch (err) {
            error.ChecksumMismatch => return error.StaleFixture,
            else => return sqlFailure(err),
        };
        if (applied) std.log.info("applied seed", .{});
    } else |err| if (err != error.FileNotFound) return err;
}

pub const Options = struct { port: u16 = 8080, management_port: u16 = 9000, reset: bool = false };

/// Replaces this process with the app, so signals reach it directly.
pub fn run(arena: Allocator, io: Io, environment: *const std.process.Environ.Map, out: *Io.Writer, app: []const u8, options: Options) !u8 {
    const runner: Runner = .{ .arena = arena, .io = io, .environment = environment };
    var directory = try Io.Dir.cwd().openDir(io, app, .{});
    defer directory.close(io);
    directory.access(io, "build.zig.zon", .{}) catch return error.NotAnApp;
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const absolute = path_buffer[0..try directory.realPath(io, &path_buffer)];
    const declared = directory.readFileAlloc(io, scaffold.declaration, arena, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.MissingIsolation,
        else => return err,
    };
    const manifest = try Manifest.decode(arena, declared);
    // One local database, with no tenants to tell apart.
    if (manifest.isolation.? != .database) return error.UnsupportedDevIsolation;
    // One database per app directory.
    const container = try std.fmt.allocPrint(arena, "pg-gql-dev-{s}", .{(try hex(arena, absolute))[0..12]});

    if (options.reset) {
        _ = try runner.docker(&.{ "rm", "-f", "-v", container });
        directory.deleteFile(io, state_path) catch |err| if (err != error.FileNotFound) return err;
    }
    // Before anything starts, so a conflict leaves nothing behind.
    if (options.port == options.management_port or try listening(io, options.port) or try listening(io, options.management_port))
        return error.PortInUse;

    const previous: ?State = load(arena, io, app) catch |err| if (err == error.DevNotStarted) null else return err;
    const existing = (try runner.docker(&.{ "inspect", "--format", "{{.State.Running}}", container }));
    // A database whose password is lost cannot be used again.
    if (existing.ok and previous == null) return error.StaleFixture;
    const state: State = .{
        .container = container,
        .password = if (previous) |value| value.password else try secret(arena, io),
        .admin_secret = if (previous) |value| value.admin_secret else try secret(arena, io),
        .port = options.port,
        .management_port = options.management_port,
    };
    try directory.createDirPath(io, ".pg-gql");
    var file = try directory.createFileAtomic(io, state_path, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, try std.json.Stringify.valueAlloc(arena, state, .{}));
    try file.replace(io);

    if (!existing.ok) {
        var child = try environment.clone(arena);
        // By name, so the password is not in the process list.
        try child.put("POSTGRES_PASSWORD", state.password);
        const started = try runner.capture(&.{ "docker", "run", "-d", "--name", container, "-p", "127.0.0.1::5432", "-e", "POSTGRES_USER=pggql", "-e", "POSTGRES_PASSWORD", image }, &child);
        if (!started.ok) return error.DockerFailed;
    } else if (!std.mem.eql(u8, existing.out, "true")) {
        if (!(try runner.docker(&.{ "start", container })).ok) return error.DockerFailed;
    }
    var attempts: usize = 0;
    while (!(try runner.docker(&.{ "exec", container, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "pggql" })).ok) : (attempts += 1) {
        if (attempts == 300) return error.DatabaseNotReady;
        try io.sleep(.fromMilliseconds(200), .awake);
    }
    const mapping = try runner.docker(&.{ "port", container, "5432/tcp" });
    const database_port = mapping.out[(std.mem.lastIndexOfScalar(u8, mapping.out, ':') orelse return error.DockerFailed) + 1 ..];
    try apply(arena, io, directory, manifest, try std.fmt.parseInt(u16, database_port, 10), state.password);

    var build = try std.process.spawn(io, .{ .argv = &.{ "zig", "build" }, .cwd = .{ .path = absolute } });
    if (!(try build.wait(io)).success()) return error.BuildFailed;
    var binaries = try directory.openDir(io, "zig-out/bin", .{ .iterate = true });
    defer binaries.close(io);
    var entries = binaries.iterate();
    const binary = (try entries.next(io)) orelse return error.NoExecutable;
    const executable = try std.fs.path.join(arena, &.{ absolute, "zig-out/bin", binary.name });
    if (try entries.next(io) != null) return error.AmbiguousExecutable;

    // Nothing from the caller's database or server settings leaks in.
    var served: std.process.Environ.Map = .init(arena);
    var inherited = environment.iterator();
    while (inherited.next()) |entry| {
        if (!std.mem.startsWith(u8, entry.key_ptr.*, "PG")) try served.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    for ([_][2][]const u8{
        .{ "PG_GQL_DB_HOST", "127.0.0.1" },
        .{ "PG_GQL_DB_PORT", database_port },
        .{ "PG_GQL_DB_USER", "pggql" },
        .{ "PG_GQL_DB_NAME", "pggql" },
        .{ "PG_GQL_DB_PASSWORD", state.password },
        .{ "PG_GQL_ADMIN_SECRET", state.admin_secret },
        // Absolute: `replace` starts the app in `absolute` on macOS only, not on Linux.
        .{ "PG_GQL_METADATA_FILE", try std.fs.path.join(arena, &.{ absolute, "project/metadata.json" }) },
        .{ "PG_GQL_LISTEN_HOST", "127.0.0.1" },
        .{ "PG_GQL_LISTEN_PORT", try std.fmt.allocPrint(arena, "{d}", .{state.port}) },
        .{ "PG_GQL_MANAGEMENT_PORT", try std.fmt.allocPrint(arena, "{d}", .{state.management_port}) },
    }) |setting| try served.put(setting[0], setting[1]);

    try std.json.Stringify.value(.{
        .url = try state.url(arena, state.port),
        .management = try state.url(arena, state.management_port),
        .state = state_path,
    }, .{}, out);
    try out.writeByte('\n');
    try out.flush();
    return std.process.replace(io, .{ .argv = &.{executable}, .cwd = .{ .path = absolute }, .environ_map = &served });
}

const Operation = struct {
    id: []const u8,
    module: []const u8,
    kind: []const u8,
    arguments: []const struct { name: []const u8, type: []const u8 },
    result: []const []const u8,
    roles: []const []const u8,
    claims: []const []const u8,
    rest: ?struct { method: []const u8, path: []const u8 } = null,
};

fn send(arena: Allocator, io: Io, url: []const u8, headers: []const std.http.Header, payload: ?[]const u8) !struct { status: std.http.Status, body: []const u8 } {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var body: Io.Writer.Allocating = .init(arena);
    const result = client.fetch(.{
        .location = .{ .url = url },
        .payload = payload,
        .response_writer = &body.writer,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .extra_headers = headers,
    }) catch |err| switch (err) {
        error.ConnectionRefused => return error.DevNotRunning,
        else => return err,
    };
    return .{ .status = result.status, .body = body.written() };
}

pub fn operations(arena: Allocator, io: Io, state: State) ![]const u8 {
    const response = try send(arena, io, try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/operations", .{state.management_port}), &.{.{ .name = "x-hasura-admin-secret", .value = state.admin_secret }}, null);
    if (response.status != .ok) return error.StatusRefused;
    return response.body;
}

/// The GraphQL document that calls `operation` with `arguments`.
fn document(arena: Allocator, operation: Operation, arguments: Value) ![]const u8 {
    if (arguments != .object) return error.InvalidArguments;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.print(arena, "{s}{{{s}", .{ if (std.mem.eql(u8, operation.kind, "query")) "query" else "mutation", operation.id });
    if (operation.arguments.len != 0) try out.append(arena, '(');
    for (operation.arguments, 0..) |argument, index| {
        const value = arguments.object.get(argument.name) orelse return error.MissingArgument;
        const fits = switch (value) {
            .integer => std.mem.eql(u8, argument.type, "Int"),
            .string => std.mem.eql(u8, argument.type, "String"),
            .bool => std.mem.eql(u8, argument.type, "Boolean"),
            else => false,
        };
        if (!fits) return error.InvalidArguments;
        if (index != 0) try out.append(arena, ',');
        try out.print(arena, "{s}:{s}", .{ argument.name, try std.json.Stringify.valueAlloc(arena, value, .{}) });
    }
    if (operation.arguments.len != 0) try out.append(arena, ')');
    if (arguments.object.count() != operation.arguments.len) return error.UnknownArgument;
    try out.append(arena, '{');
    for (operation.result) |field| try out.print(arena, "{s} ", .{field});
    try out.appendSlice(arena, "}}");
    return out.items;
}

pub const Caller = struct { arguments: []const u8 = "{}", role: ?[]const u8 = null, session: []const u8 = "{}" };

pub fn call(arena: Allocator, io: Io, state: State, id: []const u8, caller: Caller) !struct { ok: bool, body: []const u8 } {
    // A newer server may describe more than this reads.
    const listing = try std.json.parseFromSliceLeaky([]const Operation, arena, try operations(arena, io, state), .{ .ignore_unknown_fields = true });
    const operation = for (listing) |candidate| {
        if (std.mem.eql(u8, candidate.id, id)) break candidate;
    } else return error.UnknownOperation;
    const query = try document(arena, operation, try std.json.parseFromSliceLeaky(Value, arena, caller.arguments, .{}));

    var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    try headers.append(arena, .{ .name = "content-type", .value = "application/json" });
    try headers.append(arena, .{ .name = "x-hasura-admin-secret", .value = state.admin_secret });
    if (caller.role) |role| try headers.append(arena, .{ .name = "x-hasura-role", .value = role });
    const session = try std.json.parseFromSliceLeaky(std.json.ArrayHashMap([]const u8), arena, caller.session, .{});
    for (session.map.keys(), session.map.values()) |name, value| {
        // Claims only: nothing that changes who is asking.
        if (!std.ascii.startsWithIgnoreCase(name, "x-hasura-") or std.ascii.eqlIgnoreCase(name, "x-hasura-role") or
            std.ascii.eqlIgnoreCase(name, "x-hasura-admin-secret")) return error.InvalidSession;
        for (value) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidSession;
        try headers.append(arena, .{ .name = name, .value = value });
    }
    const response = try send(arena, io, try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/v1/graphql", .{state.port}), headers.items, try std.json.Stringify.valueAlloc(arena, .{ .query = query }, .{}));
    const parsed = std.json.parseFromSliceLeaky(Value, arena, response.body, .{}) catch return .{ .ok = false, .body = response.body };
    const ok = response.status == .ok and parsed == .object and !parsed.object.contains("errors");
    return .{ .ok = ok, .body = response.body };
}
