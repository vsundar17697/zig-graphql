//! External Zig consumer, run by scripts/embedding-test.sh.
const std = @import("std");
const pg_gql = @import("pg_gql");

const Pool = pg_gql.pg_wire.Pool;
const engine = pg_gql.engine;

const callers = 8;
const rounds = 25;

/// One engine: an immutable compiled project and its own connections.
const Engine = struct {
    arena: std.heap.ArenaAllocator,
    pool: Pool,
    project: engine.Project,

    fn init(self: *Engine, allocator: std.mem.Allocator, io: std.Io, metadata_path: []const u8, size: usize) !void {
        self.arena = .init(allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.pool = .init(allocator, options(), size);
        errdefer self.pool.deinit();

        const json = try std.Io.Dir.cwd().readFileAlloc(io, metadata_path, a, .limited(1 << 16));
        const metadata = try pg_gql.schema.metadata.parse(a, json);
        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        const rows = try pg_gql.executor.introspectRowsWithScope(a, lease.conn, true);
        self.project = try engine.compileProject(a, .{ .rows = rows, .metadata = metadata }, null);
    }

    fn deinit(self: *Engine) void {
        self.pool.deinit();
        self.arena.deinit();
    }

    fn session(self: *const Engine, a: std.mem.Allocator, user: u32) !engine.Session {
        var claims: std.json.ObjectMap = .empty;
        try claims.put(a, "x-hasura-user-id", .{ .string = try std.fmt.allocPrint(a, "{d}", .{user}) });
        return .{ .role = self.project.roles.getPtr("owner").?, .claims = .{ .signed = claims } };
    }

    /// Runs a query or mutation document as `user`. The result borrows nothing
    /// from the engine.
    fn run(self: *Engine, io: std.Io, user: u32, document: []const u8) ![]u8 {
        const allocator = std.heap.c_allocator;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const bound = try self.session(a, user);
        const model = &self.project.model;

        if (std.mem.startsWith(u8, document, "mutation")) {
            const request = try engine.planMutationDocument(a, model, &self.project.types, document, bound, null);
            var lease = try self.pool.acquire(io);
            defer lease.release(io);
            var result = pg_gql.executor.runMutation(allocator, lease.conn, &request, model) catch |err| {
                lease.markBrokenUnless(err);
                return err;
            };
            defer result.deinit();
            return std.json.Stringify.valueAlloc(allocator, result.value, .{});
        }
        const query = try engine.planDocument(a, model, &self.project.types, document, bound, null);
        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        var result = pg_gql.executor.run(allocator, lease.conn, &query, model) catch |err| {
            lease.markBrokenUnless(err);
            return err;
        };
        defer result.deinit();
        return std.json.Stringify.valueAlloc(allocator, result.value, .{});
    }

    fn expect(self: *Engine, io: std.Io, user: u32, document: []const u8, wanted: []const u8, unwanted: ?[]const u8) !void {
        const json = try self.run(io, user, document);
        defer std.heap.c_allocator.free(json);
        if (std.mem.indexOf(u8, json, wanted) == null or
            (unwanted != null and std.mem.indexOf(u8, json, unwanted.?) != null))
        {
            std.debug.print("zig-consumer: {s}: unexpected {s}\n", .{ document, json });
            return error.UnexpectedResult;
        }
    }
};

fn env(name: [*:0]const u8, fallback: []const u8) []const u8 {
    const value = std.c.getenv(name) orelse return fallback;
    return std.mem.span(value);
}

fn options() pg_gql.pg_wire.Connection.Options {
    return .{
        .host = env("PGGQL_TEST_HOST", "127.0.0.1"),
        .port = std.fmt.parseInt(u16, env("PGGQL_TEST_PORT", "15432"), 10) catch 15432,
        .user = "pggql",
        .password = "pggql",
        .database = "pggql",
    };
}

/// Shares one engine with the other callers, and sees only its own rows.
fn caller(owner: *Engine, io: std.Io, user: u32) !void {
    var buffer: [128]u8 = undefined;
    const insert = try std.fmt.bufPrint(&buffer, "mutation{{insert_embed_note(objects:[{{body:\"zig-{d}\"}}]){{affected_rows}}}}", .{user});
    for (1..rounds + 1) |round| {
        try owner.expect(io, user, insert, "\"affected_rows\":1", null);
        const json = try owner.run(io, user, "{embed_note{body owner_id}}");
        defer std.heap.c_allocator.free(json);
        try std.testing.expectEqual(round, std.mem.count(u8, json, "\"body\""));
        try std.testing.expectEqual(round, std.mem.count(u8, json, insert[std.mem.indexOf(u8, insert, "zig-").?..std.mem.indexOf(u8, insert, "\"}").?]));
    }
}

/// A write still running when the host decides to stop.
fn slowWrite(owner: *Engine, io: std.Io, lease: *Pool.Lease, finished: *std.atomic.Value(bool)) !void {
    defer finished.store(true, .release);
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = try engine.planMutationDocument(a, &owner.project.model, &owner.project.types, "mutation{insert_embed_note(objects:[{body:\"slow\"}]){affected_rows}}", try owner.session(a, 1), null);
    defer lease.release(io);
    var result = pg_gql.executor.runMutation(std.heap.c_allocator, lease.conn, &request, &owner.project.model) catch |err| {
        lease.markBrokenUnless(err);
        return err;
    };
    result.deinit();
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len != 3) return error.Usage;

    var owner: Engine = undefined;
    try owner.init(allocator, io, arguments[1], 3);
    var open = true;
    defer if (open) owner.deinit();
    var auditor: Engine = undefined;
    try auditor.init(allocator, io, arguments[2], 1);
    defer auditor.deinit();

    try owner.expect(io, 1, "{embed_note{body embed_line_by_note_id{text}}}", "\"first\"", "hidden");
    try owner.expect(io, 1, "{embed_line{text note{body}}}", "\"mine\"", "theirs");
    try owner.expect(io, 1, "mutation{update_embed_note(where:{},_set:{body:\"edited\"}){affected_rows}}", "\"affected_rows\":1", null);
    try owner.expect(io, 2, "{embed_note{body}}", "\"theirs\"", "edited");
    try std.testing.expect(std.meta.isError(owner.run(io, 1, "mutation{insert_embed_note(objects:[{body:\"x\",owner_id:2}]){affected_rows}}")));
    try std.testing.expect(std.meta.isError(auditor.run(io, 1, "{embed_note{body}}")));
    try std.testing.expect(std.meta.isError(auditor.run(io, 1, "mutation{delete_embed_note(where:{}){affected_rows}}")));
    try auditor.expect(io, 1, "{embed_note{embed_note_id}}", "\"embed_note_id\":1", "body");
    try owner.expect(io, 1, "mutation{delete_embed_note(where:{}){affected_rows}}", "\"affected_rows\":1", null);

    // More callers than connections, on one shared engine.
    var group: [callers]std.Io.Future(@typeInfo(@TypeOf(caller)).@"fn".return_type.?) = undefined;
    for (&group, 0..) |*future, index| future.* = try io.concurrent(caller, .{ &owner, io, @as(u32, @intCast(10 + index)) });
    for (&group) |*future| try future.await(io);

    const kept = try owner.run(io, 2, "{embed_note{body}}");
    defer std.heap.c_allocator.free(kept);

    // Early shutdown: cancel what is in flight, join it, then free the engine.
    var lease = try owner.pool.acquire(io);
    var finished: std.atomic.Value(bool) = .init(false);
    const conn = lease.conn;
    var writing = try io.concurrent(slowWrite, .{ &owner, io, &lease, &finished });
    const started = pg_gql.pg_wire.monotonicMs();
    while (!finished.load(.acquire)) {
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
        conn.cancel();
    }
    try std.testing.expectError(error.ServerError, writing.await(io));
    try std.testing.expect(pg_gql.pg_wire.monotonicMs() - started < 10_000);
    try owner.expect(io, 1, "{embed_note(where:{body:{_eq:\"slow\"}}){body}}", "\"rows\":[]", null);

    owner.deinit();
    open = false;
    // The result borrowed nothing from the freed engine.
    try std.testing.expect(std.mem.indexOf(u8, kept, "\"theirs\"") != null);
    std.debug.print("zig-consumer: ok\n", .{});
}
