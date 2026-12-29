//! G1.07: deterministic simulation of the connection pool and the mutation
//! transaction. The pool and `runMutation` are the production code; only the
//! database and clock are fake. One seed fixes every choice and fault, so a
//! failure replays with `zig build sim -Dsim-seed=N`.
//!
//! The oracle counts connections and committed values itself, from what the
//! fake database saw, never from the pool's bookkeeping.

const std = @import("std");
const pg_gql = @import("pg_gql");
const options = @import("sim_options");

const pg_wire = pg_gql.pg_wire;
const Pool = pg_wire.PoolOf(FakeConn);

/// Part of the replay input: change it when the meaning of a seed changes.
const sim_version = 2;
const pool_size = 3;
const borrower_count = 6;
const ticks = 600;

const Fault = enum {
    connect_refused,
    ping_failed,
    statement_rejected,
    statement_lost,
    statement_deadline,
    commit_rejected,
    commit_lost_before,
    commit_lost_after,
    rollback_lost,
};

const World = struct {
    prng: std.Random.DefaultPrng,
    clock: i64 = 0,
    faults_enabled: bool = true,
    injected: std.EnumArray(Fault, usize) = .initFill(0),
    /// Every connection ever dialed, so use after close is detectable.
    dialed: std.ArrayListUnmanaged(*FakeConn) = .empty,
    open: usize = 0,
    committed: std.AutoHashMapUnmanaged(u32, void) = .empty,
    digest: std.hash.Wyhash = .init(sim_version),
    verbose: bool = false,

    fn random(self: *World) std.Random {
        return self.prng.random();
    }

    fn fault(self: *World, which: Fault, percent: u8) bool {
        if (!self.faults_enabled or self.random().uintLessThan(u8, 100) >= percent) return false;
        self.injected.getPtr(which).* += 1;
        self.log("fault {t}", .{which});
        return true;
    }

    /// Records a state transition: logical time and no payloads.
    fn log(self: *World, comptime format: []const u8, args: anytype) void {
        var buffer: [160]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "{d} " ++ format, .{self.clock} ++ args) catch unreachable;
        self.digest.update(line);
        if (self.verbose) std.debug.print("{s}\n", .{line});
    }
};

var world: *World = undefined;

/// Stands in for `pg_wire.Connection`, with the same states the server has:
/// idle, or inside a transaction holding writes no one else can see.
const FakeConn = struct {
    pub const Options = struct {};

    id: usize,
    created_ms: i64,
    deadline_ms: ?i64 = null,
    row_budget: ?usize = null,
    byte_budget: ?usize = null,
    max_answer_bytes: usize = 1 << 20,
    max_result_rows: usize = 100,
    max_written_rows: usize = 100,
    closed: bool = false,
    /// The socket is gone; the server has discarded any open transaction.
    dead: bool = false,
    in_transaction: bool = false,
    pending: ?u32 = null,
    borrower: ?usize = null,

    pub fn now() i64 {
        return world.clock;
    }

    pub fn connect(_: std.mem.Allocator, _: Options) pg_wire.Error!*FakeConn {
        if (world.fault(.connect_refused, 8)) return error.ConnectionFailed;
        const self = try std.testing.allocator.create(FakeConn);
        self.* = .{ .id = world.dialed.items.len, .created_ms = world.clock };
        try world.dialed.append(std.testing.allocator, self);
        world.open += 1;
        return self;
    }

    pub fn close(self: *FakeConn) void {
        std.debug.assert(!self.closed);
        std.debug.assert(self.borrower == null);
        self.closed = true;
        self.pending = null;
        world.open -= 1;
        world.log("close c{d}", .{self.id});
    }

    pub fn ping(self: *FakeConn) bool {
        std.debug.assert(!self.closed and self.borrower == null);
        return !self.dead and !world.fault(.ping_failed, 20);
    }

    /// A socket closed from the other end is sometimes seen before it is used;
    /// one that only went quiet is not.
    pub fn dropped(self: *FakeConn) bool {
        std.debug.assert(!self.closed and self.borrower == null);
        return self.dead and world.random().boolean();
    }

    pub fn isIdle(self: *FakeConn) bool {
        std.debug.assert(!self.closed);
        return !self.dead and !self.in_transaction;
    }

    pub fn swollen(_: *const FakeConn, _: i64) bool {
        return false;
    }

    pub fn expired(self: *const FakeConn) bool {
        return if (self.deadline_ms) |deadline| world.clock >= deadline else false;
    }

    /// As the real connection: nothing is sent on a closed or dead socket or
    /// after the deadline.
    fn send(self: *FakeConn) pg_wire.Error!void {
        std.debug.assert(!self.closed);
        if (self.dead) return error.ConnectionLost;
        if (self.expired()) return error.DeadlineExceeded;
        world.clock += world.random().uintLessThan(u8, 5);
    }

    fn drop(self: *FakeConn) pg_wire.Error {
        self.dead = true;
        self.pending = null;
        return error.ConnectionLost;
    }

    pub fn begin(self: *FakeConn) pg_wire.Error!void {
        try self.ahead("BEGIN", &.{});
        std.debug.assert(!self.in_transaction);
        self.in_transaction = true;
    }

    /// As the real connection: it goes with the next statement, and is lost with it.
    pub fn ahead(self: *FakeConn, _: []const u8, _: []const pg_wire.QueryParam) pg_wire.Error!void {
        std.debug.assert(!self.closed);
        if (self.dead) return error.ConnectionLost;
        if (self.expired()) return error.DeadlineExceeded;
    }

    pub fn query(self: *FakeConn, _: []const u8, params: []const pg_wire.QueryParam) pg_wire.Error!pg_wire.QueryResult {
        try self.send();
        std.debug.assert(self.in_transaction);
        if (world.fault(.statement_rejected, 6)) return error.ServerError;
        if (world.fault(.statement_lost, 5)) return self.drop();
        if (world.fault(.statement_deadline, 5)) {
            // Still running on the server: never usable again.
            world.clock = @max(world.clock, self.deadline_ms orelse world.clock);
            self.dead = true;
            self.pending = null;
            return error.DeadlineExceeded;
        }
        self.pending = std.fmt.parseInt(u32, params[0].text, 10) catch unreachable;

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const columns = try a.alloc(?[]const u8, 1);
        columns[0] = "{\"affected_rows\":1}";
        const rows = try a.alloc(pg_wire.Row, 1);
        rows[0] = .{ .columns = columns };
        return .{ .arena = arena, .fields = &.{}, .rows = rows };
    }

    fn apply(self: *FakeConn) pg_wire.Error!void {
        if (self.pending) |value| try world.committed.put(std.testing.allocator, value, {});
        self.pending = null;
        self.in_transaction = false;
    }

    pub fn commit(self: *FakeConn) pg_wire.Error!void {
        try self.send();
        std.debug.assert(self.in_transaction);
        if (world.fault(.commit_rejected, 5)) {
            self.pending = null;
            self.in_transaction = false;
            return error.ServerError;
        }
        if (world.fault(.commit_lost_before, 5)) return self.drop();
        if (world.fault(.commit_lost_after, 5)) {
            try self.apply();
            return self.drop();
        }
        try self.apply();
    }

    pub fn rollback(self: *FakeConn) pg_wire.Error!void {
        try self.send();
        if (world.fault(.rollback_lost, 25)) return self.drop();
        self.pending = null;
        self.in_transaction = false;
    }
};

const Outcome = enum { committed, rejected, unknown, abandoned };

const Sim = struct {
    io: std.Io,
    pool: Pool,
    model: pg_gql.schema.SchemaModel,
    leases: [borrower_count]?Pool.Lease = @splat(null),
    /// What each written value's caller was told.
    told: std.ArrayListUnmanaged(Outcome) = .empty,

    fn acquire(self: *Sim, borrower: usize) !void {
        const lease = self.pool.acquireIfAvailable(self.io) catch |err| {
            try std.testing.expectEqual(error.ConnectionFailed, err);
            world.log("b{d} connect failed", .{borrower});
            return;
        } orelse return world.log("b{d} waits", .{borrower});
        const conn = lease.conn;
        // One borrower per connection, and only a clean one.
        try std.testing.expectEqual(@as(?usize, null), conn.borrower);
        try std.testing.expect(!conn.closed and !conn.in_transaction and conn.pending == null);
        try std.testing.expectEqual(@as(?i64, null), conn.deadline_ms);
        conn.borrower = borrower;
        conn.deadline_ms = world.clock + if (world.faults_enabled)
            world.random().intRangeAtMost(i64, 1, 200)
        else
            1000;
        self.leases[borrower] = lease;
        world.log("b{d} holds c{d}", .{ borrower, conn.id });
    }

    fn release(self: *Sim, borrower: usize) void {
        const lease = &self.leases[borrower].?;
        lease.conn.borrower = null;
        world.log("b{d} releases c{d}", .{ borrower, lease.conn.id });
        lease.release(self.io);
        // A duplicate completion must not hand the connection out twice.
        if (world.faults_enabled and world.random().uintLessThan(u8, 100) < 20) {
            world.log("b{d} releases again", .{borrower});
            lease.release(self.io);
        }
        self.leases[borrower] = null;
    }

    fn mutate(self: *Sim, borrower: usize) !Outcome {
        const allocator = std.testing.allocator;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const value: u32 = @intCast(self.told.items.len);

        var object: std.json.ObjectMap = .empty;
        try object.put(a, "note", .{ .string = try std.fmt.allocPrint(a, "{d}", .{value}) });
        var operation = pg_gql.ndc_ir.MutationOperation{ .name = "insert_probe" };
        try operation.arguments.put(a, "object", .{ .object = object });
        var operations = [_]pg_gql.ndc_ir.MutationOperation{operation};
        const request = pg_gql.ndc_ir.MutationRequest{ .operations = &operations };

        const lease = &self.leases[borrower].?;
        const outcome: Outcome = if (pg_gql.executor.runMutation(allocator, lease.conn, &request, &self.model)) |response| done: {
            var owned = response;
            owned.deinit();
            break :done .committed;
        } else |err| failed: {
            lease.markBrokenUnless(err);
            break :failed switch (err) {
                error.CommitUnknown => .unknown,
                error.ServerError, error.ConnectionLost, error.DeadlineExceeded => .rejected,
                else => return err,
            };
        };
        try self.told.append(allocator, outcome);
        world.log("b{d} write {d} {t}", .{ borrower, value, outcome });
        return outcome;
    }

    /// The borrower goes away mid-transaction without ending it.
    fn abandon(self: *Sim, borrower: usize) !void {
        const conn = self.leases[borrower].?.conn;
        if (conn.begin()) |_| {
            var buffer: [16]u8 = undefined;
            const text = try std.fmt.bufPrint(&buffer, "{d}", .{self.told.items.len});
            if (conn.query("INSERT", &.{.{ .text = text }})) |result| {
                var owned = result;
                owned.deinit();
                try self.told.append(std.testing.allocator, .abandoned);
            } else |_| {}
        } else |_| {}
        world.log("b{d} abandons", .{borrower});
        self.release(borrower);
    }

    /// Safety, checked after every step.
    fn check(self: *Sim) !void {
        var held: usize = 0;
        for (self.leases) |lease| held += @intFromBool(lease != null);
        const stats = try self.pool.stats(self.io);
        try std.testing.expectEqual(held, stats.reserved);
        try std.testing.expectEqual(world.open, stats.idle + stats.reserved);
        try std.testing.expect(world.open <= pool_size);
    }

    fn step(self: *Sim) !void {
        const random = world.random();
        const borrower = random.uintLessThan(usize, borrower_count);
        // Mostly small steps; sometimes past the ping age or the lifetime.
        world.clock += switch (random.uintLessThan(u8, 50)) {
            0 => 31 * std.time.ms_per_s,
            1 => 31 * std.time.ms_per_min,
            else => random.uintLessThan(u8, 20),
        };
        if (self.leases[borrower] == null) return self.acquire(borrower);
        switch (random.uintLessThan(u8, 10)) {
            0...4 => _ = try self.mutate(borrower),
            5 => try self.abandon(borrower),
            else => self.release(borrower),
        }
    }

    /// Liveness: once faults stop, leases return and every client is served.
    fn recover(self: *Sim) !void {
        world.faults_enabled = false;
        // The pool may be pausing between dials; it is back within one pause.
        world.clock += self.pool.redial_pause_ms;
        for (0..borrower_count) |borrower| if (self.leases[borrower] != null) self.release(borrower);
        try self.check();
        for (0..borrower_count) |borrower| {
            // A connection that died while idle costs one request, not more.
            var served = false;
            for (0..pool_size + 1) |_| {
                try self.acquire(borrower);
                served = try self.mutate(borrower) == .committed;
                self.release(borrower);
                if (served) break;
            }
            try std.testing.expect(served);
            try self.check();
        }
        const stats = try self.pool.stats(self.io);
        try std.testing.expectEqual(@as(usize, 0), stats.reserved);
        try std.testing.expectEqual(@as(usize, 0), stats.waiting);
    }

    /// Transaction certainty: what the caller heard matches the database.
    fn audit(self: *Sim) !void {
        for (self.told.items, 0..) |outcome, value| {
            const durable = world.committed.contains(@intCast(value));
            switch (outcome) {
                .committed => try std.testing.expect(durable),
                .rejected, .abandoned => try std.testing.expect(!durable),
                .unknown => {},
            }
        }
    }
};

fn probeModel(a: std.mem.Allocator) !pg_gql.schema.SchemaModel {
    var model = pg_gql.schema.SchemaModel{};
    var probe = pg_gql.schema.ObjectType{};
    try probe.fields.put(a, "note", .{ .scalar_type = "String", .nullable = false });
    try model.object_types.put(a, "probe", probe);
    try model.collections.put(a, "probe", .{ .db_schema = "public", .db_table = "probe", .object_type = "probe" });
    return model;
}

const Report = struct {
    digest: u64,
    injected: std.EnumArray(Fault, usize),
    outcomes: std.EnumArray(Outcome, usize),
};

fn simulate(seed: u64, verbose: bool) !Report {
    const allocator = std.testing.allocator;
    var state = World{ .prng = .init(seed), .verbose = verbose };
    world = &state;
    defer {
        for (state.dialed.items) |conn| allocator.destroy(conn);
        state.dialed.deinit(allocator);
        state.committed.deinit(allocator);
    }
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var sim = Sim{ .io = threaded.io(), .pool = .init(allocator, .{}, pool_size), .model = try probeModel(arena.allocator()) };
    defer sim.told.deinit(allocator);
    {
        defer sim.pool.deinit();
        errdefer std.debug.print("simulator failed: zig build sim -Dsim-seed={d} (version {d})\n", .{ seed, sim_version });
        for (0..ticks) |_| {
            try sim.step();
            try sim.check();
        }
        try sim.recover();
        try sim.audit();
    }
    try std.testing.expectEqual(@as(usize, 0), state.open);

    var report = Report{ .digest = state.digest.final(), .injected = state.injected, .outcomes = .initFill(0) };
    for (sim.told.items) |outcome| report.outcomes.getPtr(outcome).* += 1;
    return report;
}

test "every seed keeps one borrower per connection, honest outcomes and recovery" {
    // Injected rollback failures are logged by design.
    std.testing.log_level = .err;
    if (options.seed) |seed| {
        const report = try simulate(seed, true);
        std.debug.print("seed {d} digest {x}\n", .{ seed, report.digest });
        return;
    }
    var injected: std.EnumArray(Fault, usize) = .initFill(0);
    var outcomes: std.EnumArray(Outcome, usize) = .initFill(0);
    for (0..300) |seed| {
        const report = try simulate(seed, false);
        for (std.enums.values(Fault)) |fault| injected.getPtr(fault).* += report.injected.get(fault);
        for (std.enums.values(Outcome)) |outcome| outcomes.getPtr(outcome).* += report.outcomes.get(outcome);
    }
    // A sweep that never reaches a fault or outcome proves nothing about it.
    for (std.enums.values(Fault)) |fault| try std.testing.expect(injected.get(fault) > 0);
    for (std.enums.values(Outcome)) |outcome| try std.testing.expect(outcomes.get(outcome) > 0);
}

test "a recorded seed replays the same run" {
    std.testing.log_level = .err;
    for ([_]u64{ 1, 42, 299 }) |seed| {
        const first = try simulate(seed, false);
        const second = try simulate(seed, false);
        try std.testing.expectEqual(first.digest, second.digest);
    }
    try std.testing.expect((try simulate(1, false)).digest != (try simulate(2, false)).digest);
}

test "a cancelled waiter leaves no reservation behind" {
    var state = World{ .prng = .init(0), .faults_enabled = false };
    world = &state;
    const allocator = std.testing.allocator;
    defer {
        for (state.dialed.items) |conn| allocator.destroy(conn);
        state.dialed.deinit(allocator);
    }
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var pool = Pool.init(allocator, .{}, 1);
    defer pool.deinit();

    var held = try pool.acquire(io);
    var waiter = try io.concurrent(Pool.acquire, .{ &pool, io });
    while ((try pool.stats(io)).waiting == 0) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    try std.testing.expectError(error.Canceled, waiter.cancel(io));
    try std.testing.expectEqual(@as(usize, 0), (try pool.stats(io)).waiting);
    try std.testing.expectEqual(@as(usize, 1), (try pool.stats(io)).reserved);

    held.release(io);
    var next = try pool.acquire(io);
    next.release(io);
    try std.testing.expectEqual(@as(usize, 1), state.open);
}
