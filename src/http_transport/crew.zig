//! The threads that answer requests, and the requests that wait for one. A set
//! number work at a time, so what follows from that number holds: the memory
//! that requests take, and how many of them ask the database at once. One that
//! waits for somebody outside, for a service it called or a client that is
//! still sending, gives up its place for as long, and another thread answers
//! somebody else in it. It goes on once it has a place again.
//!
//! So whoever waits must hold nothing that a thread at work may wait for: no
//! lock, and no database connection.

const std = @import("std");
const log = std.log.scoped(.http_transport);
const Conn = @import("dispatcher.zig").Conn;

const Crew = @This();

pub const Settings = struct {
    /// Threads that work at a time.
    places: u32,
    /// Connections there can be, each with one request at most.
    connections: usize,
    /// Bytes that all requests may hold together while they wait outside. One
    /// that would make it more keeps its place.
    outside: usize,
    context: *anyopaque,
    /// Answers a request, on a thread of this crew.
    serve: *const fn (context: *anyopaque, io: std.Io, conn: Conn) void,
};

const Member = struct {
    thread: ?std.Thread = null,
    /// Set last, so whoever joins it then does not wait.
    over: std.atomic.Value(bool) = .init(false),
};

/// Waits for a place, on the stack of its thread.
const Waiter = struct {
    node: std.DoublyLinkedList.Node = .{},
    cond: std.Io.Condition = .init,
    placed: bool = false,
};

/// What this thread is to its crew. Null on a thread that is of none.
threadlocal var mine: ?struct {
    crew: *Crew,
    io: std.Io,
    /// Bytes its request holds.
    holds: usize = 0,
    /// Set while it has given up its place: what it held then.
    outside: ?usize = null,
} = null;

allocator: std.mem.Allocator,
settings: Settings,
mutex: std.Io.Mutex = .init,
/// Requests that no thread has taken, the oldest first.
requests: std.Deque(Conn),
/// Tells threads without a request to look again.
news: std.Io.Condition = .init,
/// No request comes after those that are here.
closed: bool = false,
/// Places nobody works in: none while anybody waits for one.
free: u32,
/// Threads that are back and wait for a place, the first at the head.
line: std.DoublyLinkedList = .{},
members: []Member,
threads: u32 = 0,
/// Threads that have given up their place, and what they hold.
away: u32 = 0,
held: usize = 0,
/// Threads that have no request, with those just started.
idle: u32 = 0,
/// Whether the last try to start a thread failed, which is said once.
refused: bool = false,

pub fn init(allocator: std.mem.Allocator, settings: Settings) !Crew {
    var requests: std.Deque(Conn) = try .initCapacity(allocator, settings.connections);
    errdefer requests.deinit(allocator);
    const members = try allocator.alloc(Member, settings.connections + settings.places);
    @memset(members, .{});
    return .{ .allocator = allocator, .settings = settings, .requests = requests, .free = settings.places, .members = members };
}

/// After `finish`.
pub fn deinit(self: *Crew) void {
    self.requests.deinit(self.allocator);
    self.allocator.free(self.members);
}

/// Starts as many threads as work at a time. More come and go as others wait.
pub fn start(self: *Crew, io: std.Io) !void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    for (0..self.settings.places) |_| try self.add();
}

/// Has a request answered, after those that came before it.
pub fn put(self: *Crew, io: std.Io, conn: Conn) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    self.requests.pushBackAssumeCapacity(conn);
    self.news.signal(io);
    self.reinforce();
}

/// Returns once every request that is here has been answered.
pub fn finish(self: *Crew, io: std.Io) void {
    {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        self.news.broadcast(io);
        // Until then, one that leaves may have another started.
        while (self.threads != 0) self.news.waitUncancelable(io, &self.mutex);
    }
    for (self.members) |*member| if (member.thread) |thread| thread.join();
    @memset(self.members, .{});
}

/// Says where the request of this thread keeps what it holds: in an arena, for
/// anything else is not counted.
pub fn holds(allocator: std.mem.Allocator) void {
    const member = if (mine) |*member| member else return;
    var other: std.heap.ArenaAllocator = .init(.failing);
    if (allocator.vtable != other.allocator().vtable) return;
    const arena: *const std.heap.ArenaAllocator = @ptrCast(@alignCast(allocator.ptr));
    member.holds = arena.queryCapacity();
}

/// This thread is about to wait for somebody outside. On a thread that is of no
/// crew it does nothing, as does `back`.
pub fn leave() void {
    const member = if (mine) |*member| member else return;
    const self = member.crew;
    self.mutex.lockUncancelable(member.io);
    defer self.mutex.unlock(member.io);
    if (self.held + member.holds > self.settings.outside) return;
    member.outside = member.holds;
    self.held += member.holds;
    self.away += 1;
    self.vacate(member.io);
    self.reinforce();
}

/// The wait is over. Returns once this thread has a place to go on in.
pub fn back() void {
    const member = if (mine) |*member| member else return;
    const self = member.crew;
    self.mutex.lockUncancelable(member.io);
    defer self.mutex.unlock(member.io);
    self.held -= member.outside orelse return;
    member.outside = null;
    self.away -= 1;
    // While anybody waits none is free: `vacate` hands it on.
    if (self.free != 0) {
        self.free -= 1;
        return;
    }
    var waiter: Waiter = .{};
    self.line.append(&waiter.node);
    while (!waiter.placed) waiter.cond.waitUncancelable(member.io, &self.mutex);
}

fn run(self: *Crew, member: *Member) void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    const io = threaded.io();
    mine = .{ .crew = self, .io = io };
    while (self.take(io)) |conn| {
        self.settings.serve(self.settings.context, io, conn);
        self.done(io);
    }
    threaded.deinit();
    member.over.store(true, .release);
}

/// The oldest request, and a place to answer it in. Null where this thread is
/// to end: no more will come, or there are enough others to take them.
fn take(self: *Crew, io: std.Io) ?Conn {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    // The others that wait here may end now, and `finish` go on.
    defer if (self.closed) self.news.broadcast(io);
    defer self.idle -= 1;
    while (true) {
        if (self.free != 0) if (self.requests.popFront()) |conn| {
            self.free -= 1;
            return conn;
        };
        if (self.closed and self.requests.len == 0 or self.threads - self.away > self.settings.places) {
            self.threads -= 1;
            return null;
        }
        self.news.waitUncancelable(io, &self.mutex);
    }
}

fn done(self: *Crew, io: std.Io) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    mine.?.holds = 0;
    self.idle += 1;
    self.vacate(io);
}

/// Hands on the place of this thread. Called with the lock held.
fn vacate(self: *Crew, io: std.Io) void {
    if (self.line.popFirst()) |node| {
        const waiter: *Waiter = @fieldParentPtr("node", node);
        waiter.placed = true;
        return waiter.cond.signal(io);
    }
    self.free += 1;
    if (self.requests.len != 0) self.news.signal(io);
}

/// Starts threads where requests wait, places are free, and nobody is there to
/// work in them. Called with the lock held.
fn reinforce(self: *Crew) void {
    while (self.requests.len > self.idle and self.threads - self.away < self.settings.places) {
        self.add() catch |err| {
            // The request waits until a thread is back.
            if (!self.refused) log.err("no thread for a request that waits: {t}", .{err});
            self.refused = true;
            return;
        };
        self.refused = false;
    }
}

fn add(self: *Crew) !void {
    const member = for (self.members) |*member| {
        const thread = member.thread orelse break member;
        if (!member.over.load(.acquire)) continue;
        thread.join();
        member.* = .{};
        break member;
    } else return error.ThreadQuotaExceeded;
    member.thread = try std.Thread.spawn(.{}, run, .{ self, member });
    self.threads += 1;
    self.idle += 1;
}

/// A crew whose requests are numbers in `Conn.served`: how many bytes to hold
/// while waiting outside until told to come back, or 0 to be answered at once.
const Trial = struct {
    crew: Crew = undefined,
    working: std.atomic.Value(u32) = .init(0),
    most: std.atomic.Value(u32) = .init(0),
    answered: std.atomic.Value(u32) = .init(0),
    told: std.Io.Event = .unset,

    fn begin(self: *Trial, places: u32, outside: usize) !void {
        self.crew = try .init(std.testing.allocator, .{ .places = places, .connections = 256, .outside = outside, .context = self, .serve = serve });
        try self.crew.start(std.testing.io);
    }

    fn end(self: *Trial) !void {
        self.crew.finish(std.testing.io);
        defer self.crew.deinit();
        try std.testing.expectEqual(.{ 0, 0, 0, 0 }, .{ self.crew.threads, self.crew.away, self.crew.idle, self.crew.held });
        try std.testing.expectEqual(self.crew.settings.places, self.crew.free);
    }

    fn serve(context: *anyopaque, io: std.Io, conn: Conn) void {
        const self: *Trial = @ptrCast(@alignCast(context));
        self.work();
        if (conn.served != 0) {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            _ = arena.allocator().alloc(u8, conn.served) catch unreachable;
            holds(arena.allocator());
            leave();
            self.told.waitUncancelable(io);
            back();
            self.work();
        }
        _ = self.answered.fetchAdd(1, .release);
    }

    fn work(self: *Trial) void {
        _ = self.most.fetchMax(self.working.fetchAdd(1, .acq_rel) + 1, .acq_rel);
        for (0..100) |_| std.Thread.yield() catch {};
        _ = self.working.fetchSub(1, .acq_rel);
    }

    fn ask(self: *Trial, count: u32, held: u16) void {
        for (0..count) |_| self.crew.put(std.testing.io, .{ .stream = undefined, .served = held });
    }

    /// Waits until so many are answered while so many wait outside, and there are
    /// no more other threads than places. How many fewer there are is chance:
    /// none is started while those that are there keep up.
    fn until(self: *Trial, count: u32, away: u32) !void {
        const io = std.testing.io;
        for (0..5000) |_| {
            self.crew.mutex.lockUncancelable(io);
            const settled = self.crew.away == away and self.crew.threads - away <= self.crew.settings.places;
            self.crew.mutex.unlock(io);
            if (settled and self.answered.load(.acquire) == count) return;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        // Its threads would live on in the memory of the next test.
        std.debug.panic("{d} answered of {d}, {d} outside of {d}, {d} threads", .{ self.answered.load(.acquire), count, self.crew.away, away, self.crew.threads });
    }
};

test "threads that wait outside keep nobody waiting, and no more work at a time" {
    var trial: Trial = .{};
    try trial.begin(4, 1024 * 1024);
    // Ten times as many as there are places wait outside, and the rest go by.
    trial.ask(40, 1);
    trial.ask(100, 0);
    try trial.until(100, 40);
    // They come back all at once, and those that are too many end.
    trial.told.set(std.testing.io);
    try trial.until(140, 0);
    try std.testing.expect(trial.most.load(.acquire) <= 4);
    try trial.end();
}

test "a request that would have too much held outside keeps its place" {
    var trial: Trial = .{};
    // Room for two of these, as an arena takes half as much again.
    try trial.begin(2, 150_000);
    trial.ask(3, 40_000);
    trial.ask(10, 0);
    // Two are outside and one is not: a place is left for the others.
    try trial.until(10, 2);
    trial.ask(1, 40_000);
    trial.ask(10, 0);
    try std.testing.io.sleep(.fromMilliseconds(50), .awake);
    try std.testing.expectEqual(10, trial.answered.load(.acquire));
    trial.told.set(std.testing.io);
    try trial.until(24, 0);
    try trial.end();
}

test "a crew that is to finish answers what it has first" {
    for (0..20) |_| {
        var trial: Trial = .{};
        try trial.begin(3, 100_000);
        trial.ask(50, 10_000);
        trial.ask(50, 0);
        trial.told.set(std.testing.io);
        try trial.end();
        try std.testing.expectEqual(100, trial.answered.load(.acquire));
    }
}
