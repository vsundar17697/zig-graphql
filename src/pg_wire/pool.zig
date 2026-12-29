const std = @import("std");
const connection_mod = @import("connection.zig");
const trace = @import("trace.zig");

pub const Pool = PoolOf(connection_mod.Connection);

/// A fixed-size pool of `*Connection`, matching `Connection.connect`'s
/// heap-allocated handle API -- a stable address keeps outstanding leases
/// valid no matter how the idle list reallocates. See
/// docs/decisions/0015-connection-pool.md.
///
/// A connection idle past `validate_after_idle_ms` gets one
/// cheap ping on acquire, and one older than `max_lifetime_ms` is recycled
/// outright -- both failures cost the caller nothing but the fresh dial that
/// replaces the connection. Recently-used connections still skip the ping
/// entirely (the ping-per-checkout tax ADR 0015 declines to pay).
///
/// Locking uses `std.Io.Mutex` and `std.Io.Condition`, which take an explicit `Io` on every call; `pg-gql-server` runs one OS
/// thread per accepted connection, each with its own `std.Io.Threaded`
/// instance, so every `acquire`/lease-`release` call passes whichever `io`
/// belongs to the calling thread. The underlying futex-based state is shared
/// across all of them regardless of which `Io` instance issued a given call.
///
/// Generic over the connection so the deterministic simulator
/// (test/sim) runs this code against a fake database and clock.
pub fn PoolOf(comptime Conn: type) type {
    return struct {
        const Self = @This();

        const ping_timeout_ms = 2 * std.time.ms_per_s;
        allocator: std.mem.Allocator,
        options: Conn.Options,
        max: usize,
        /// Recycle a connection older than this on acquire, regardless of
        /// health, which bounds what a long session accumulates. Overridable after `init`.
        max_lifetime_ms: i64 = 30 * std.time.ms_per_min,
        /// Ping a connection on acquire only if it has sat idle longer than
        /// this; fresher connections are handed out unpinged. Overridable
        /// after `init`.
        validate_after_idle_ms: i64 = 30 * std.time.ms_per_s,
        /// `reap` closes a connection idle longer than this; zero keeps them
        /// all. Set before the pool is shared.
        max_idle_ms: i64 = 0,
        /// Run on every new connection; one it refuses is closed and reported
        /// as a failed connection. Set before the pool is shared.
        check: ?struct { context: *anyopaque, run: *const fn (*anyopaque, *Conn) bool } = null,
        /// Longest a caller waits for a slot before `error.PoolTimeout`.
        acquire_timeout_ms: i64 = 5 * std.time.ms_per_s,
        /// After two failed dials in a row and with no connection alive,
        /// callers fail at once for this long: a database that is down or coming back is asked a few
        /// times a second, not once per request. Zero dials every time.
        redial_pause_ms: i64 = 250,
        /// When dialing may resume, by `Conn.now`.
        redial_at_ms: ?i64 = null,
        /// Dials failed since one last succeeded.
        failed_dials: usize = 0,
        /// Places of `open_count` with no connection in them yet.
        dialing: usize = 0,
        mutex: std.Io.Mutex = .init,
        idle: std.ArrayListUnmanaged(Idle) = .empty,
        open_count: usize = 0,
        /// Who waits, the one that came first at the head. While anybody does,
        /// nothing is idle and no place is free: `give` hands what comes free to
        /// the first, so a later caller finds nothing to take.
        line: std.DoublyLinkedList = .{},
        waiting: usize = 0,
        /// When a caller last gave back a connection that worked, by `Conn.now`.
        proven_ms: ?i64 = null,

        pub const Stats = struct {
            capacity: usize,
            idle: usize,
            reserved: usize,
            waiting: usize,
        };

        /// Counts checked-out connections and in-progress connection setup as reserved.
        pub fn stats(self: *Self, io: std.Io) std.Io.Cancelable!Stats {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            return .{
                .capacity = self.max,
                .idle = self.idle.items.len,
                .reserved = self.open_count - self.idle.items.len,
                .waiting = self.waiting,
            };
        }

        const Idle = struct {
            conn: *Conn,
            idle_since_ms: i64,
        };

        /// What a caller goes on with.
        const Turn = union(enum) {
            idle: Idle,
            /// A place to dial into, counted in `open_count` and in `dialing`.
            place,
        };

        /// A caller in line, on its own stack.
        const Waiter = struct {
            node: std.DoublyLinkedList.Node = .{},
            cond: std.Io.Condition = .init,
            turn: ?Turn = null,
        };

        pub fn init(allocator: std.mem.Allocator, options: Conn.Options, max: usize) Self {
            return .{ .allocator = allocator, .options = options, .max = max };
        }

        /// Gives back to the database what has sat idle past `max_idle_ms`, and
        /// the memory of what no longer needs it.
        pub fn reap(self: *Self, io: std.Io) void {
            const now = Conn.now();
            while (true) {
                const found: *Conn = found: {
                    self.mutex.lockUncancelable(io);
                    defer self.mutex.unlock(io);
                    for (self.idle.items, 0..) |entry, index| {
                        const unused = self.max_idle_ms != 0 and now - entry.idle_since_ms > self.max_idle_ms;
                        if (!unused and !entry.conn.swollen(now)) continue;
                        const removed = self.idle.orderedRemove(index);
                        self.open_count -= 1;
                        break :found removed.conn;
                    }
                    return;
                };
                found.close();
            }
        }

        /// Closes every idle connection. Leases still outstanding when this is
        /// called are the caller's bug, not something this guards against --
        /// matches every other resource in this codebase (e.g. `Connection`
        /// itself has no use-after-close protection).
        pub fn deinit(self: *Self) void {
            // Join every caller first: a lease returned later would use freed memory.
            std.debug.assert(self.open_count == self.idle.items.len);
            for (self.idle.items) |entry| entry.conn.close();
            self.idle.deinit(self.allocator);
        }

        /// A checked-out connection. The caller must call `release` exactly
        /// once, setting `broken = true` first if any operation on `conn`
        /// returned a transport-level error -- see `markBrokenUnless`'s doc
        /// comment for exactly which errors count.
        pub const Lease = struct {
            pool: *Self,
            conn: *Conn,
            broken: bool = false,
            released: bool = false,

            /// A connection is safe to return to the idle pool after an
            /// `error.ServerError` (a healthy connection correctly reporting a
            /// SQL-level failure -- libpq resyncs after errors, which is exactly
            /// what makes this true) but not after anything else: a
            /// transport-level error means the connection's protocol state is
            /// unknown, so this pool deliberately does not attempt to
            /// distinguish "probably still fine" from "definitely broken"
            /// beyond that one case -- closing and reconnecting is cheap;
            /// silently reusing a corrupted connection for the next request is
            /// not. `error.WriteCheckFailed` is the executor's: the database
            /// answered in full and the write was rolled back. OR's into `broken` rather than overwriting it -- safe to
            /// call once per operation on a lease shared across several
            /// operations (e.g. one `/graphql` request's several root fields);
            /// once broken, stays broken regardless of what a later, unrelated
            /// operation on the same lease reports.
            pub fn markBrokenUnless(self: *Lease, err: anyerror) void {
                self.broken = self.broken or switch (err) {
                    error.ServerError, error.ResultTooLarge, error.TooManyValues, error.CommandRejected, error.WriteCheckFailed => false,
                    else => true,
                };
            }

            /// A repeated completion for the same lease does nothing: the
            /// connection may already belong to another borrower.
            pub fn release(self: *Lease, io: std.Io) void {
                if (self.released) return;
                self.released = true;
                self.pool.releaseConnection(io, self.conn, self.broken);
            }
        };

        /// Blocks (without holding the pool lock across the blocking I/O) until
        /// a connection is available: an idle one is handed out immediately --
        /// after passing the staleness policy above -- otherwise, if
        /// `open_count < max`, a new one is dialed; otherwise this waits in line,
        /// and those who wait are served in the order they came.
        pub fn acquire(self: *Self, io: std.Io) (std.Io.Cancelable || connection_mod.Error || error{PoolTimeout})!Lease {
            // Everything between authentication and the first connection is planning.
            if (!trace.spans.has(.pool_wait)) trace.since(.plan);
            const began = trace.nowUs();
            defer trace.add(.pool_wait, .none, began);
            return (try self.acquireInternal(io, true)).?;
        }

        /// Whether the database has answered in the last `within_ms`. A pool whose
        /// every connection is busy says so without one to ask.
        pub fn provenWithin(self: *Self, io: std.Io, within_ms: i64) std.Io.Cancelable!bool {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            return Conn.now() - (self.proven_ms orelse return false) <= within_ms;
        }

        /// Returns null when all slots are in use. A reserved slot can still
        /// require connection validation or a new connection.
        pub fn acquireIfAvailable(self: *Self, io: std.Io) (std.Io.Cancelable || connection_mod.Error || error{PoolTimeout})!?Lease {
            return self.acquireInternal(io, false);
        }

        fn acquireInternal(self: *Self, io: std.Io, wait: bool) (std.Io.Cancelable || connection_mod.Error || error{PoolTimeout})!?Lease {
            var turn = try self.takeTurn(io, wait) orelse return null;
            while (turn == .idle) {
                if (self.validateOutsideLock(turn.idle)) return Lease{ .pool = self, .conn = turn.idle.conn };
                // Stale or dead, and already closed: on with another idle one,
                // or with a new one in its place.
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                self.dialing += 1;
                turn = if (self.idle.pop()) |entry| .{ .idle = entry } else .place;
                if (turn == .idle) self.give(io, .place);
            }
            return Lease{ .pool = self, .conn = try self.dialInPlace(io) };
        }

        /// An idle connection or a free place, in line if there is none. Null
        /// if there is none and the caller does not wait.
        fn takeTurn(self: *Self, io: std.Io, wait: bool) (std.Io.Cancelable || error{PoolTimeout})!?Turn {
            const deadline = (std.Io.Timeout{ .duration = .{
                .raw = .fromMilliseconds(self.acquire_timeout_ms),
                .clock = .awake,
            } }).toDeadline(io);
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            if (self.idle.pop()) |entry| return .{ .idle = entry };
            if (self.open_count < self.max) {
                self.open_count += 1;
                self.dialing += 1;
                return .place;
            }
            if (!wait) return null;
            var waiter: Waiter = .{};
            self.line.append(&waiter.node);
            self.waiting += 1;
            while (waiter.turn == null) waiter.cond.waitTimeout(io, &self.mutex, deadline) catch |err| {
                // Its turn may have come just as it stopped waiting.
                if (waiter.turn) |turn| {
                    if (err == error.Timeout) return turn;
                    self.give(io, turn);
                } else {
                    self.line.remove(&waiter.node);
                    self.waiting -= 1;
                }
                return switch (err) {
                    error.Timeout => error.PoolTimeout,
                    error.Canceled => error.Canceled,
                };
            };
            return waiter.turn;
        }

        /// Hands what has come free to the first in line. With nobody there it
        /// is kept for whoever comes next. Called with the lock held.
        fn give(self: *Self, io: std.Io, turn: Turn) void {
            if (self.line.popFirst()) |node| {
                const waiter: *Waiter = @fieldParentPtr("node", node);
                self.waiting -= 1;
                waiter.turn = turn;
                return waiter.cond.signal(io);
            }
            switch (turn) {
                .idle => |entry| self.idle.append(self.allocator, entry) catch {
                    // Can't grow the idle list -- closing rather than leaking
                    // the connection is the safe default under OOM.
                    entry.conn.close();
                    self.open_count -= 1;
                },
                .place => {
                    self.open_count -= 1;
                    self.dialing -= 1;
                },
            }
        }

        /// Dials into the place the caller has, or gives the place up.
        fn dialInPlace(self: *Self, io: std.Io) connection_mod.Error!*Conn {
            {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.redial_at_ms) |at| if (self.open_count == self.dialing and Conn.now() < at) {
                    // Whoever has the place next is told the same.
                    self.give(io, .place);
                    return error.ConnectionFailed;
                };
            }
            const dialed = self.dial();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const conn = dialed catch |err| {
                if (err == error.ConnectionFailed) {
                    // One failure may be a blip, and holds nobody else back.
                    self.failed_dials +|= 1;
                    if (self.failed_dials > 1) self.redial_at_ms = Conn.now() + self.redial_pause_ms;
                }
                self.give(io, .place);
                return err;
            };
            self.dialing -= 1;
            self.redial_at_ms = null;
            self.failed_dials = 0;
            return conn;
        }

        fn dial(self: *Self) connection_mod.Error!*Conn {
            const conn = try Conn.connect(self.allocator, self.options);
            const check = self.check orelse return conn;
            if (check.run(check.context, conn)) return conn;
            conn.close();
            return error.ConnectionFailed;
        }

        /// True if the idle connection may be handed out; closes it and returns
        /// false otherwise. Runs without the pool lock -- the ping is a network
        /// round trip.
        fn validateOutsideLock(self: *Self, entry: Idle) bool {
            const now = Conn.now();
            const expired = now - entry.conn.created_ms > self.max_lifetime_ms;
            const needs_ping = now - entry.idle_since_ms > self.validate_after_idle_ms;
            entry.conn.deadline_ms = now + ping_timeout_ms;
            const usable = !expired and !entry.conn.dropped() and (!needs_ping or entry.conn.ping());
            entry.conn.deadline_ms = null;
            if (usable) return true;
            entry.conn.close();
            return false;
        }

        fn releaseConnection(self: *Self, io: std.Io, conn: *Conn, broken: bool) void {
            // A lease returned mid-transaction or with a dead socket is never
            // reused, whatever error the borrower reported.
            const works = !broken and conn.isIdle();
            const discard = !works or conn.swollen(Conn.now());
            conn.deadline_ms = null;
            conn.row_budget = null;
            conn.byte_budget = null;
            if (discard) conn.close();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (works) self.proven_ms = Conn.now();
            if (!discard) return self.give(io, .{ .idle = .{ .conn = conn, .idle_since_ms = Conn.now() } });
            // Its place is free, with nothing in it.
            self.dialing += 1;
            self.give(io, .place);
        }
    };
}

const FakeConn = struct {
    var clock: i64 = 0;
    var dials: usize = 0;
    var up = true;

    const Options = struct {};
    allocator: std.mem.Allocator,
    created_ms: i64,
    deadline_ms: ?i64 = null,
    row_budget: ?*u32 = null,
    byte_budget: ?*u32 = null,
    large: bool = false,

    fn now() i64 {
        return clock;
    }
    fn connect(allocator: std.mem.Allocator, _: Options) connection_mod.Error!*FakeConn {
        dials += 1;
        if (!up) return error.ConnectionFailed;
        const self = try allocator.create(FakeConn);
        self.* = .{ .allocator = allocator, .created_ms = clock };
        return self;
    }
    fn close(self: *FakeConn) void {
        self.allocator.destroy(self);
    }
    fn dropped(_: *FakeConn) bool {
        return false;
    }
    fn ping(_: *FakeConn) bool {
        return true;
    }
    fn isIdle(_: *FakeConn) bool {
        return true;
    }
    fn swollen(self: *const FakeConn, _: i64) bool {
        return self.large;
    }
};

test "a refused write keeps its connection, a lost one does not" {
    var lease: Pool.Lease = .{ .pool = undefined, .conn = undefined };
    lease.markBrokenUnless(error.WriteCheckFailed);
    try std.testing.expect(!lease.broken);
    lease.markBrokenUnless(error.ConnectionLost);
    try std.testing.expect(lease.broken);
}

test "an unreachable database is redialed after a pause, not by every caller" {
    const io = std.testing.io;
    var pool: PoolOf(FakeConn) = .init(std.testing.allocator, .{}, 2);
    defer pool.deinit();
    FakeConn.up = false;
    for (0..50) |_| try std.testing.expectError(error.ConnectionFailed, pool.acquire(io));
    // The second try finds out whether the first was a blip.
    try std.testing.expectEqual(2, FakeConn.dials);
    FakeConn.clock += pool.redial_pause_ms;
    try std.testing.expectError(error.ConnectionFailed, pool.acquire(io));
    try std.testing.expectEqual(3, FakeConn.dials);

    // Back within one pause of the database's return, and no pause is left.
    FakeConn.up = true;
    FakeConn.clock += pool.redial_pause_ms;
    var first = try pool.acquire(io);
    // While a connection lives, a failure to add another holds nobody back.
    FakeConn.up = false;
    try std.testing.expectError(error.ConnectionFailed, pool.acquire(io));
    FakeConn.up = true;
    var second = try pool.acquire(io);
    second.release(io);
    first.release(io);
}

test "a pool that is all in use has proof of its database for a while" {
    const io = std.testing.io;
    FakeConn.up = true;
    var pool: PoolOf(FakeConn) = .init(std.testing.allocator, .{}, 1);
    defer pool.deinit();
    var lease = try pool.acquire(io);
    try std.testing.expect(try pool.acquireIfAvailable(io) == null and !try pool.provenWithin(io, 100));
    lease.release(io);
    lease = try pool.acquire(io);
    FakeConn.clock += 100;
    try std.testing.expect(try pool.provenWithin(io, 100));
    FakeConn.clock += 1;
    try std.testing.expect(!try pool.provenWithin(io, 100));
    // One that failed proves nothing.
    lease.broken = true;
    lease.release(io);
    try std.testing.expect(!try pool.provenWithin(io, 100));
}

test "a connection holding a large buffer is not kept" {
    const io = std.testing.io;
    var pool: PoolOf(FakeConn) = .init(std.testing.allocator, .{}, 1);
    defer pool.deinit();
    for ([_]bool{ false, true }) |large| {
        var lease = try pool.acquire(io);
        lease.conn.large = large;
        lease.release(io);
        try std.testing.expectEqual(@as(usize, if (large) 0 else 1), pool.idle.items.len);
    }
    // Its place is free for a new one.
    var next = try pool.acquire(io);
    try std.testing.expect(!next.conn.large);
    next.release(io);
    // Nor while nobody asks for one.
    pool.reap(io);
    try std.testing.expectEqual(1, pool.idle.items.len);
    pool.idle.items[0].conn.large = true;
    pool.reap(io);
    try std.testing.expectEqual(0, pool.open_count);
}

/// Asks for a connection, notes how many were served before, and gives it back.
const Asker = struct {
    pool: *PoolOf(FakeConn),
    served: *std.atomic.Value(u32),
    before: u32 = 0,

    fn run(self: *Asker, io: std.Io) anyerror!void {
        var lease = try self.pool.acquire(io);
        self.before = self.served.fetchAdd(1, .acq_rel);
        lease.release(io);
    }
};

test "callers are served in the order they came, and nobody goes ahead of them" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    FakeConn.up = true;
    var pool: PoolOf(FakeConn) = .init(std.testing.allocator, .{}, 1);
    defer pool.deinit();
    var held = try pool.acquire(io);
    var served: std.atomic.Value(u32) = .init(0);
    var askers: [8]Asker = @splat(.{ .pool = &pool, .served = &served });
    var running: [askers.len]std.Io.Future(anyerror!void) = undefined;
    for (&askers, &running, 0..) |*asker, *future, before| {
        future.* = try io.concurrent(Asker.run, .{ asker, io });
        // The next one comes only once this one stands in line.
        while ((try pool.stats(io)).waiting == before) try io.sleep(.fromMilliseconds(1), .awake);
    }
    held.release(io);
    var ahead: usize = 0;
    for (0..1000) |_| {
        var lease = try pool.acquireIfAvailable(io) orelse continue;
        // Nobody is served while this one has it, so whoever is not yet was passed over.
        ahead += @intFromBool(served.load(.acquire) < askers.len);
        lease.release(io);
    }
    for (&running) |*future| try future.await(io);
    try std.testing.expectEqual(0, ahead);
    for (askers, 0..) |asker, before| try std.testing.expectEqual(before, asker.before);
}

/// Connections that fail now and then, for callers on threads of their own.
const ShakyConn = struct {
    var open: std.atomic.Value(u32) = .init(0);
    var most_open: std.atomic.Value(u32) = .init(0);
    var throws: std.atomic.Value(u32) = .init(0);

    const Options = struct {};
    allocator: std.mem.Allocator,
    created_ms: i64 = 0,
    deadline_ms: ?i64 = null,
    row_budget: ?*u32 = null,
    byte_budget: ?*u32 = null,
    borrowed: std.atomic.Value(bool) = .init(false),

    fn oneIn(count: u32) bool {
        return std.hash.int(throws.fetchAdd(1, .monotonic)) % count == 0;
    }
    fn now() i64 {
        return 0;
    }
    fn connect(allocator: std.mem.Allocator, _: Options) connection_mod.Error!*ShakyConn {
        if (oneIn(8)) return error.ConnectionFailed;
        const self = try allocator.create(ShakyConn);
        self.* = .{ .allocator = allocator };
        _ = most_open.fetchMax(open.fetchAdd(1, .acq_rel) + 1, .acq_rel);
        return self;
    }
    fn close(self: *ShakyConn) void {
        _ = open.fetchSub(1, .acq_rel);
        self.allocator.destroy(self);
    }
    fn dropped(_: *ShakyConn) bool {
        return oneIn(8);
    }
    fn ping(_: *ShakyConn) bool {
        return true;
    }
    fn isIdle(_: *ShakyConn) bool {
        return !oneIn(8);
    }
    fn swollen(_: *const ShakyConn, _: i64) bool {
        return oneIn(16);
    }
};

/// Borrows again and again, and sometimes gives up while it waits.
const Borrower = struct {
    pool: *PoolOf(ShakyConn),
    late: std.atomic.Value(u32) = .init(0),

    fn run(self: *Borrower, io: std.Io) anyerror!void {
        for (0..500) |_| self.use(io, self.pool.acquire(io)) catch |err| switch (err) {
            error.ConnectionFailed => {},
            error.PoolTimeout => _ = self.late.fetchAdd(1, .monotonic),
            else => return err,
        };
    }
    fn giveUp(self: *Borrower, io: std.Io) anyerror!void {
        for (0..500) |_| {
            var asked = try io.concurrent(PoolOf(ShakyConn).acquire, .{ self.pool, io });
            self.use(io, asked.cancel(io)) catch |err| switch (err) {
                error.ConnectionFailed, error.Canceled => {},
                error.PoolTimeout => _ = self.late.fetchAdd(1, .monotonic),
                else => return err,
            };
        }
    }
    fn use(_: *Borrower, io: std.Io, acquired: anytype) !void {
        var lease = try acquired;
        if (lease.conn.borrowed.swap(true, .acq_rel)) return error.LentTwice;
        std.Thread.yield() catch {};
        lease.conn.borrowed.store(false, .release);
        lease.release(io);
    }
};

test "no turn is lost when connections fail and callers give up" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var pool: PoolOf(ShakyConn) = .init(std.testing.allocator, .{}, 3);
    pool.redial_pause_ms = 0;
    defer pool.deinit();
    // With time to spare a lost turn shows as a caller who waited in vain. With
    // none, a turn often comes just as the caller stops waiting for it.
    for ([_]i64{ 5 * std.time.ms_per_s, 0 }) |timeout| {
        pool.acquire_timeout_ms = timeout;
        var borrower: Borrower = .{ .pool = &pool };
        var running: [12]std.Io.Future(anyerror!void) = undefined;
        for (&running, 0..) |*future, index| future.* = if (index % 4 == 0)
            try io.concurrent(Borrower.giveUp, .{ &borrower, io })
        else
            try io.concurrent(Borrower.run, .{ &borrower, io });
        for (&running) |*future| try future.await(io);
        try std.testing.expectEqual(timeout == 0, borrower.late.load(.monotonic) != 0);
        const stats = try pool.stats(io);
        try std.testing.expectEqual(.{ 0, 0 }, .{ stats.reserved, stats.waiting });
        try std.testing.expectEqual(ShakyConn.open.load(.acquire), stats.idle);
    }
    try std.testing.expectEqual(3, ShakyConn.most_open.load(.acquire));
}
