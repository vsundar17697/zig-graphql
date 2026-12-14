//! `pg-gql sql`: the console's SQL editor. It runs where the migrations are and
//! holds the role that may change the schema, which the server never does.
//! Listens on loopback only; each start has its own token.

const std = @import("std");
const Io = std.Io;
const setup = @import("setup.zig");

pub const Options = struct {
    manifest: []const u8,
    databases: []const u8,
    password: []const u8,
    directory: []const u8,
    port: u16 = 9001,
    /// The one browser origin that may call.
    origin: []const u8 = "http://localhost:5173",
};

const Runner = struct {
    io: Io,
    options: Options,
    token: [64]u8,
    /// One migration at a time: each takes the next number.
    writing: Io.Mutex = .init,
};

const limit = 1024 * 1024;

pub fn run(io: Io, out: *Io.Writer, options: Options) !u8 {
    var bytes: [32]u8 = undefined;
    io.random(&bytes);
    var runner: Runner = .{ .io = io, .options = options, .token = std.fmt.bytesToHex(bytes, .lower) };
    const address = try Io.net.IpAddress.parse("127.0.0.1", options.port);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var url: [32]u8 = undefined;
    try std.json.Stringify.value(.{
        .url = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{options.port}),
        .token = @as([]const u8, &runner.token),
        .origin = options.origin,
        .migrations = options.directory,
    }, .{}, out);
    try out.writeByte('\n');
    try out.flush();

    while (true) {
        const stream = listener.accept(io) catch |err| {
            std.log.warn("accept failed: {t}", .{err});
            try io.sleep(.fromMilliseconds(50), .awake);
            continue;
        };
        // A browser opens connections it never uses; none may hold up another.
        const thread = std.Thread.spawn(.{}, serve, .{ &runner, stream }) catch {
            stream.close(io);
            continue;
        };
        thread.detach();
    }
}

fn serve(runner: *Runner, stream: Io.net.Stream) void {
    const io = runner.io;
    defer stream.close(io);
    var waiting = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((std.posix.poll(&waiting, 10_000) catch 0) == 0) return;

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var read_buffer: [16 * 1024]u8 = undefined;
    var write_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch return;
    handle(runner, arena.allocator(), &request) catch |err| std.log.warn("sql request failed: {t}", .{err});
}

fn handle(runner: *Runner, arena: std.mem.Allocator, request: *std.http.Server.Request) !void {
    var host: []const u8 = "";
    var origin: ?[]const u8 = null;
    var authorization: []const u8 = "";
    var json = false;
    var private_network = false;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "host")) host = header.value;
        if (std.ascii.eqlIgnoreCase(header.name, "origin")) origin = header.value;
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) authorization = header.value;
        if (std.ascii.eqlIgnoreCase(header.name, "content-type")) json = std.ascii.startsWithIgnoreCase(header.value, "application/json");
        if (std.ascii.eqlIgnoreCase(header.name, "access-control-request-private-network")) private_network = true;
    }
    const reply: Reply = .{ .request = request, .origin = runner.options.origin };
    // A name that resolves to this machine is not this address.
    var local: [2][32]u8 = undefined;
    if (!std.mem.eql(u8, host, try std.fmt.bufPrint(&local[0], "127.0.0.1:{d}", .{runner.options.port})) and
        !std.mem.eql(u8, host, try std.fmt.bufPrint(&local[1], "localhost:{d}", .{runner.options.port})))
        return reply.fail(.forbidden, "forbidden");
    if (origin) |value| if (!std.mem.eql(u8, value, runner.options.origin)) return reply.fail(.forbidden, "forbidden");
    if (request.head.method == .OPTIONS) return reply.preflight(private_network);
    if (!authorized(authorization, &runner.token)) return reply.fail(.unauthorized, "unauthorized");
    if (!std.mem.eql(u8, request.head.target, "/migrations")) return reply.fail(.not_found, "not found");

    const options = runner.options;
    const io = runner.io;
    if (request.head.method == .GET) {
        const manifest = try read(arena, io, options.manifest);
        const databases = try read(arena, io, options.databases);
        const state = setup.state(arena, io, manifest, databases, options.password, options.directory) catch |err|
            return reply.fail(.internal_server_error, @errorName(err));
        return reply.send(arena, .ok, state);
    }
    if (request.head.method != .POST or !json) return reply.fail(.method_not_allowed, "send JSON by POST");
    const length = request.head.content_length orelse return reply.fail(.length_required, "length required");
    if (length > 2 * limit) return reply.fail(.payload_too_large, "too large");
    var body_buffer: [4096]u8 = undefined;
    const body = try (try request.readerExpectContinue(&body_buffer)).allocRemaining(arena, .limited(2 * limit + 1));
    const asked = std.json.parseFromSliceLeaky(struct { name: []const u8, sql: []const u8, down: ?[]const u8 = null }, arena, body, .{}) catch
        return reply.fail(.bad_request, "expected name, sql and an optional down");
    if (asked.sql.len > limit or (if (asked.down) |script| script.len else 0) > limit) return reply.fail(.payload_too_large, "too large");

    runner.writing.lockUncancelable(io);
    defer runner.writing.unlock(io);
    const authored = setup.author(arena, io, try read(arena, io, options.manifest), try read(arena, io, options.databases), options.password, options.directory, asked.name, asked.sql, asked.down) catch |err|
        return reply.fail(switch (err) {
            error.InvalidMigrationName, error.EmptyMigration, error.UnsortableMigrationName => .bad_request,
            error.MigrationsPending, error.ChecksumMismatch, error.OutOfOrderMigration, error.OlderRelease, error.PathAlreadyExists => .conflict,
            else => .internal_server_error,
        }, @errorName(err));
    return reply.send(arena, if (authored.@"error" == null) .ok else .unprocessable_entity, authored);
}

fn read(arena: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(limit));
}

fn authorized(header: []const u8, token: *const [64]u8) bool {
    const prefix = "Bearer ";
    if (header.len != prefix.len + token.len or !std.mem.startsWith(u8, header, prefix)) return false;
    return std.crypto.timing_safe.eql([64]u8, header[prefix.len..][0..64].*, token.*);
}

const Reply = struct {
    request: *std.http.Server.Request,
    origin: []const u8,

    fn respond(self: Reply, status: std.http.Status, body: []const u8, extra: []const std.http.Header) !void {
        var headers: [6]std.http.Header = undefined;
        const common = [_]std.http.Header{
            .{ .name = "access-control-allow-origin", .value = self.origin },
            .{ .name = "vary", .value = "Origin" },
            .{ .name = "content-type", .value = "application/json" },
        };
        @memcpy(headers[0..common.len], &common);
        @memcpy(headers[common.len..][0..extra.len], extra);
        try self.request.respond(body, .{ .status = status, .keep_alive = false, .extra_headers = headers[0 .. common.len + extra.len] });
    }

    fn preflight(self: Reply, private_network: bool) !void {
        const allowed = [_]std.http.Header{
            .{ .name = "access-control-allow-methods", .value = "GET, POST" },
            .{ .name = "access-control-allow-headers", .value = "authorization, content-type" },
            .{ .name = "access-control-allow-private-network", .value = "true" },
        };
        try self.respond(.no_content, "", allowed[0..if (private_network) 3 else 2]);
    }

    fn send(self: Reply, arena: std.mem.Allocator, status: std.http.Status, value: anytype) !void {
        try self.respond(status, try std.json.Stringify.valueAlloc(arena, value, .{}), &.{});
    }

    fn fail(self: Reply, status: std.http.Status, why: []const u8) !void {
        var buffer: [256]u8 = undefined;
        var body: Io.Writer = .fixed(&buffer);
        try std.json.Stringify.value(.{ .@"error" = why }, .{}, &body);
        try self.respond(status, body.buffered(), &.{});
    }
};
