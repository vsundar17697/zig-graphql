//! Holds every public connection that is not being served. A crew is given one
//! only when a request has arrived, and hands it back with whatever the client
//! has not taken of the answer. So clients that are idle, or that send or read
//! slowly, cost a file descriptor and not a thread.

const std = @import("std");
const log = std.log.scoped(.http_transport);
const deadline = @import("socket_deadline.zig");
const DeadlineWriter = @import("deadline_writer.zig");
const Crew = @import("crew.zig");

/// A connection on its way to a thread, or back.
pub const Conn = struct {
    stream: std.Io.net.Stream,
    /// Requests answered on it so far.
    served: u16 = 0,
    /// Of the read deadline, what the request took to arrive.
    spent_ms: i64 = 0,
    /// Answered before its body was read, so the client may still be sending.
    unread: bool = false,
    /// What its client has yet to take of an answer, and how much of that it has.
    unsent: std.ArrayList(u8) = .empty,
    sent: usize = 0,
    /// Closed once the client has taken everything.
    last: bool = false,
    /// Who answers it, where that is not the crew that answers the others.
    crew: ?*Crew = null,
    /// Set once the connection speaks another protocol: what it is to those who
    /// serve it, whenever bytes arrive and at `due_ms`.
    upgraded: ?*anyopaque = null,
    due_ms: i64 = 0,
};

/// What a request's head and body may take up and still be waited for here;
/// a larger body is read by who serves it, under the same deadline.
const peek_size = 16 * 1024;
/// How often a half-arrived request is looked at again. Polling it would spin.
const partial_ms = 20;
/// A client that sends a byte at a time has them all read again for each, and
/// one that closed its side ends every poll at once. After this many, a request
/// is only looked at every `partial_ms`.
const max_told = 8;
const stop_check_ms = 200;
/// Connections taken beyond `limit` while idle ones make room for them.
pub const margin = 32;
/// One that has just come, or been answered, is not idle yet: its next request
/// may be on the way.
const recent_ms = 200;
/// How long the rest of an unread body is thrown away before closing. Closing
/// on a client that is still sending resets it, and it may lose the answer.
const linger_ms = 2000;

const Parked = struct {
    conn: Conn,
    state: State,
    /// When it was parked while idle or ending, its first byte came while
    /// partial, or its client last took something while sending.
    since_ms: i64,
    /// Whether the poll tells when a partial request has more. If not, it is
    /// looked at every `partial_ms`.
    waited_on: bool = false,
    /// How often it told, for one request.
    told: u8 = 0,

    const State = enum { idle, partial, sending, ending };

    fn polled(self: *const Parked) bool {
        return self.state != .partial or self.waited_on;
    }
};

/// What becomes of a connection that has been looked at.
const Next = enum { hold, serve, close };

pub const Dispatcher = @This();

pub const Outcome = struct {
    /// Connections open on every listener, for the gauge only.
    active: *std.atomic.Value(u64),
    read_timeouts: *std.atomic.Value(u64),
    write_timeouts: *std.atomic.Value(u64),
};

pub const Settings = struct {
    /// Connections held. One more has the one that is idle longest closed.
    limit: usize,
    idle_ms: i64,
    read_ms: i64,
    /// How long a client may go without taking anything of its answer.
    write_ms: i64,
    /// What clients have yet to take, over all connections. Past this, the one
    /// that has taken nothing for longest is closed.
    unsent: usize,
    lanes: []const Lane = &.{},
};

/// A GET that a crew of its own answers. Whatever keeps the others busy must
/// not get the server taken for dead.
pub const Lane = struct {
    path: []const u8,
    crew: *Crew,

    /// Whether these are the bytes of such a request and nothing after it.
    fn takes(self: Lane, bytes: []const u8) bool {
        const target = std.mem.cutPrefix(u8, bytes, "GET ") orelse return false;
        const rest = std.mem.cutPrefix(u8, target, self.path) orelse return false;
        return std.mem.startsWith(u8, rest, " ") and std.mem.endsWith(u8, rest, "\r\n\r\n");
    }
};

allocator: std.mem.Allocator,
crew: *Crew,
settings: Settings,
outcome: Outcome,
/// Connections open, held here or being served. Not the management listener's:
/// a scrape must not take a client's place.
open: std.atomic.Value(usize) = .init(0),
/// Written to wake the poll: a new or returned connection waits in `incoming`.
wake: [2]std.c.fd_t,
mutex: std.Io.Mutex = .init,
incoming: std.ArrayList(Conn) = .empty,
closed: bool = false,
parked: std.ArrayList(Parked) = .empty,
/// Bytes held in `parked` for clients to take.
unsent: usize = 0,
fds: std.ArrayList(std.posix.pollfd) = .empty,

pub fn init(allocator: std.mem.Allocator, crew: *Crew, settings: Settings, outcome: Outcome) !Dispatcher {
    var self: Dispatcher = .{
        .allocator = allocator,
        .crew = crew,
        .settings = settings,
        .outcome = outcome,
        .wake = undefined,
    };
    if (std.c.pipe(&self.wake) != 0) return error.SystemResources;
    errdefer self.deinit();
    for (self.wake) |fd| try deadline.setNonblocking(fd);
    // Never grows, so holding a connection cannot fail for memory.
    const most = settings.limit + margin;
    try self.incoming.ensureTotalCapacity(allocator, most);
    try self.parked.ensureTotalCapacity(allocator, most);
    try self.fds.ensureTotalCapacity(allocator, most + 1);
    return self;
}

pub fn deinit(self: *Dispatcher) void {
    for (self.wake) |fd| _ = std.c.close(fd);
    self.incoming.deinit(self.allocator);
    self.parked.deinit(self.allocator);
    self.fds.deinit(self.allocator);
}

/// Takes a new connection, or says there is no room for it.
pub fn admit(self: *Dispatcher, io: std.Io, stream: std.Io.net.Stream) bool {
    if (self.open.load(.acquire) >= self.settings.limit + margin) return false;
    deadline.setNonblocking(stream.socket.handle) catch return false;
    _ = self.open.fetchAdd(1, .acq_rel);
    _ = self.outcome.active.fetchAdd(1, .monotonic);
    const conn: Conn = .{ .stream = stream };
    if (!self.park(io, conn)) self.close(io, conn);
    return true;
}

/// Hands back a connection that has been answered on. False once stopped: it is
/// then the caller's to close.
pub fn park(self: *Dispatcher, io: std.Io, conn: Conn) bool {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.closed) return false;
    // Every open connection is counted, so there is room.
    self.incoming.appendAssumeCapacity(conn);
    // A full pipe already wakes the poll.
    _ = std.c.write(self.wake[1], "w", 1);
    return true;
}

pub fn close(self: *Dispatcher, io: std.Io, conn: Conn) void {
    var unsent = conn.unsent;
    unsent.deinit(self.allocator);
    // Its place first: a client that sees the end and connects again at once
    // must not find it still taken.
    _ = self.open.fetchSub(1, .acq_rel);
    _ = self.outcome.active.fetchSub(1, .monotonic);
    conn.stream.close(io);
}

/// Closes once the client has taken its answer and, if it may still be sending,
/// has closed too: what else it sends is discarded unread.
pub fn finish(self: *Dispatcher, io: std.Io, conn: Conn) void {
    var ending = conn;
    ending.last = true;
    if (ending.unsent.items.len == 0 and !saidGoodbye(&ending)) return self.close(io, ending);
    if (self.park(io, ending)) return;
    // Nobody is left to send it later.
    self.deliver(io, &ending);
    self.close(io, ending);
}

/// Ends our side of a connection whose client may still be sending. False where
/// it can be closed at once.
fn saidGoodbye(conn: *const Conn) bool {
    return conn.unread and std.c.shutdown(conn.stream.socket.handle, std.c.SHUT.WR) == 0;
}

/// Sends what a client has yet to take, waiting for it.
pub fn deliver(self: *Dispatcher, io: std.Io, conn: *Conn) void {
    while (conn.sent < conn.unsent.items.len) {
        const handle = conn.stream.socket.handle;
        _ = deadline.wait(io, handle, std.posix.POLL.OUT, self.settings.write_ms) catch |err| {
            if (err == error.Timeout) _ = self.outcome.write_timeouts.fetchAdd(1, .monotonic);
            return;
        };
        conn.sent += DeadlineWriter.offer(handle, conn.unsent.items[conn.sent..]) catch return;
    }
}

/// Sends a client more of its answer.
fn send(self: *Dispatcher, entry: *Parked, now: i64) Next {
    const conn = &entry.conn;
    // Bounded, so one fast reader does not hold up the others.
    const left = conn.unsent.items[conn.sent..];
    const taken = DeadlineWriter.offer(conn.stream.socket.handle, left[0..@min(left.len, 1024 * 1024)]) catch return .close;
    if (taken != 0) entry.since_ms = now;
    conn.sent += taken;
    if (taken < left.len) {
        if (now - entry.since_ms < self.settings.write_ms) return .hold;
        _ = self.outcome.write_timeouts.fetchAdd(1, .monotonic);
        return .close;
    }
    self.unsent -= conn.unsent.items.len;
    conn.unsent.clearAndFree(self.allocator);
    conn.sent = 0;
    if (conn.last and !saidGoodbye(conn)) return .close;
    entry.state = if (conn.last) .ending else .idle;
    return .hold;
}

/// Closes a held connection and forgets it.
fn drop(self: *Dispatcher, io: std.Io, index: usize) void {
    self.release(io, self.parked.swapRemove(index).conn);
}

/// Closes a connection that is no longer held.
fn release(self: *Dispatcher, io: std.Io, conn: Conn) void {
    self.unsent -= conn.unsent.items.len;
    self.close(io, conn);
}

/// Of the connections in this state that speak HTTP, the one longest in it.
fn longest(self: *const Dispatcher, state: Parked.State) ?usize {
    var found: ?usize = null;
    for (self.parked.items, 0..) |entry, index| {
        if (entry.state != state or entry.conn.upgraded != null) continue;
        if (found == null or entry.since_ms < self.parked.items[found.?].since_ms) found = index;
    }
    return found;
}

/// Closes what is in the way: idle connections where there are too many, and
/// clients that do not read where too much is kept for them.
fn makeRoom(self: *Dispatcher, io: std.Io) void {
    while (self.open.load(.acquire) > self.settings.limit) {
        const index = self.longest(.idle) orelse break;
        if (deadline.nowMs(io) - self.parked.items[index].since_ms < recent_ms) break;
        self.drop(io, index);
    }
    while (self.unsent > self.settings.unsent) {
        self.drop(io, self.longest(.sending) orelse break);
        _ = self.outcome.write_timeouts.fetchAdd(1, .monotonic);
    }
}

/// Throws away what has arrived. False when the client has closed.
fn discard(conn: Conn, buffer: []u8) bool {
    // Bounded, so one fast sender does not hold up the others.
    for (0..16) |_| {
        const count = std.c.recv(conn.stream.socket.handle, buffer.ptr, buffer.len, std.c.MSG.DONTWAIT);
        if (count < 0) return std.posix.errno(count) == .AGAIN or std.posix.errno(count) == .INTR;
        if (count == 0) return false;
    }
    return true;
}

/// Bytes waiting, without taking them: null when the peer has gone.
fn peek(conn: Conn, buffer: []u8) ?[]u8 {
    const count = std.c.recv(conn.stream.socket.handle, buffer.ptr, buffer.len, std.c.MSG.PEEK | std.c.MSG.DONTWAIT);
    if (count > 0) return buffer[0..@intCast(count)];
    if (count < 0 and (std.posix.errno(count) == .AGAIN or std.posix.errno(count) == .INTR)) return buffer[0..0];
    return null;
}

/// Has the poll leave a connection alone until this many bytes wait on it, or
/// its client has closed. False where the system cannot.
fn wakeAt(conn: Conn, bytes: usize) bool {
    const count: c_int = @intCast(bytes);
    return std.c.setsockopt(conn.stream.socket.handle, std.c.SOL.SOCKET, std.c.SO.RCVLOWAT, &count, @sizeOf(c_int)) == 0;
}

const Arrived = struct {
    head: bool,
    whole: bool,
    /// How many bytes make it whole, once the head has said so.
    size: usize = 0,
};

/// How much of the first request in `bytes` is there. Framing is only guessed
/// at, to know when to start work; the server parses it again.
fn arrived(bytes: []const u8) Arrived {
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return .{ .head = false, .whole = bytes.len == peek_size };
    var length: ?usize = null;
    var lines = std.mem.splitSequence(u8, bytes[0..end], "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        // A client that waits to be told to go on, or one whose end only the
        // parser can find, is served from here.
        if (std.ascii.eqlIgnoreCase(name, "expect") or std.ascii.eqlIgnoreCase(name, "transfer-encoding"))
            return .{ .head = true, .whole = true };
        // So is a length that does not parse or is given twice: the parser
        // refuses those, and should say so now rather than after waiting for
        // a body framed by a guess.
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (length != null) return .{ .head = true, .whole = true };
            length = std.fmt.parseInt(usize, value, 10) catch return .{ .head = true, .whole = true };
        }
    }
    const head = end + 4;
    const body = length orelse 0;
    if (body > peek_size - head or bytes.len >= head + body) return .{ .head = true, .whole = true };
    return .{ .head = true, .whole = false, .size = head + body };
}

/// Looks at a connection with news.
fn examine(self: *Dispatcher, entry: *Parked, buffer: []u8, now: i64) Next {
    // This look, and whoever serves it after, read whatever there is.
    if (entry.told != 0) _ = wakeAt(entry.conn, 1);
    const bytes = peek(entry.conn, buffer) orelse return .close;
    if (bytes.len == 0) return .hold;
    if (entry.state == .idle) {
        entry.state = .partial;
        entry.since_ms = now;
    }
    const found = arrived(bytes);
    if (found.whole) {
        entry.conn.spent_ms = now - entry.since_ms;
        entry.conn.crew = for (self.settings.lanes) |lane| {
            if (lane.takes(bytes)) break lane.crew;
        } else null;
        return .serve;
    }
    if (now - entry.since_ms >= self.settings.read_ms) {
        entry.conn.spent_ms = self.settings.read_ms;
        // A stalled body is answered; a stalled head is just closed.
        if (found.head) return .serve;
        _ = self.outcome.read_timeouts.fetchAdd(1, .monotonic);
        // Taken, so that closing says goodbye and does not reset.
        _ = std.c.recv(entry.conn.stream.socket.handle, buffer.ptr, buffer.len, std.c.MSG.DONTWAIT);
        return .close;
    }
    entry.waited_on = entry.told < max_told and wakeAt(entry.conn, @max(found.size, bytes.len + 1));
    entry.told +|= 1;
    return .hold;
}

fn takeIncoming(self: *Dispatcher, io: std.Io, now: i64) void {
    var drained: [64]u8 = undefined;
    while (std.c.read(self.wake[0], &drained, drained.len) > 0) {}
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    for (self.incoming.items) |conn| {
        self.unsent += conn.unsent.items.len;
        self.parked.appendAssumeCapacity(.{
            .conn = conn,
            .state = if (conn.unsent.items.len != 0) .sending else if (conn.unread) .ending else .idle,
            .since_ms = now,
        });
    }
    self.incoming.clearRetainingCapacity();
}

/// Runs until `stopping`, then has served what has bytes waiting and closes the
/// rest.
pub fn run(self: *Dispatcher, io: std.Io, stopping: *const std.atomic.Value(bool)) void {
    var buffer: [peek_size]u8 = undefined;
    while (!stopping.load(.acquire)) {
        self.takeIncoming(io, deadline.nowMs(io));
        self.makeRoom(io);
        self.fds.clearRetainingCapacity();
        self.fds.appendAssumeCapacity(.{ .fd = self.wake[0], .events = std.posix.POLL.IN, .revents = 0 });
        var wait_ms: i64 = stop_check_ms;
        var now = deadline.nowMs(io);
        for (self.parked.items) |*entry| {
            if (entry.polled()) self.fds.appendAssumeCapacity(.{
                .fd = entry.conn.stream.socket.handle,
                .events = if (entry.state == .sending) std.posix.POLL.OUT else std.posix.POLL.IN,
                .revents = 0,
            });
            const until = switch (entry.state) {
                .idle => if (entry.conn.upgraded != null) entry.conn.due_ms else entry.since_ms + self.settings.idle_ms,
                .partial => if (entry.waited_on) entry.since_ms + self.settings.read_ms else now + partial_ms,
                .sending => entry.since_ms + self.settings.write_ms,
                .ending => entry.since_ms + linger_ms,
            };
            wait_ms = @max(@min(wait_ms, until - now), 0);
        }
        _ = std.posix.poll(self.fds.items, @intCast(wait_ms)) catch |err| {
            log.err("connection poll failed: {t}", .{err});
        };
        now = deadline.nowMs(io);
        var polled: usize = 1;
        var held: usize = 0;
        for (self.parked.items) |*entry| {
            const news = entry.polled() and self.fds.items[polled].revents != 0;
            if (entry.polled()) polled += 1;
            const passed = now - entry.since_ms;
            const next: Next = switch (entry.state) {
                .idle => if (entry.conn.upgraded != null)
                    (if (news or now >= entry.conn.due_ms) .serve else .hold)
                else if (news)
                    self.examine(entry, &buffer, now)
                else if (passed < self.settings.idle_ms) .hold else .close,
                .partial => if (news or !entry.waited_on or passed >= self.settings.read_ms) self.examine(entry, &buffer, now) else .hold,
                // The poll only tells once there is room for a good deal more.
                .sending => if (news or passed >= self.settings.write_ms) self.send(entry, now) else .hold,
                .ending => if (passed < linger_ms and (!news or discard(entry.conn, &buffer))) .hold else .close,
            };
            switch (next) {
                .hold => {
                    self.parked.items[held] = entry.*;
                    held += 1;
                },
                .serve => (entry.conn.crew orelse self.crew).put(io, entry.conn),
                .close => self.release(io, entry.conn),
            }
        }
        self.parked.shrinkRetainingCapacity(held);
    }
    {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
    }
    self.takeIncoming(io, deadline.nowMs(io));
    // A stop ends an idle connection. One with bytes waiting is served, one that
    // is still reading its answer gets the rest, and an upgraded one is told.
    for (self.parked.items) |entry| {
        if (entry.told != 0) _ = wakeAt(entry.conn, 1);
        const waiting = switch (entry.state) {
            .sending => true,
            .ending => false,
            .idle, .partial => entry.conn.upgraded != null or if (peek(entry.conn, &buffer)) |bytes| bytes.len != 0 else false,
        };
        if (waiting) self.crew.put(io, entry.conn) else self.close(io, entry.conn);
    }
    self.parked.clearRetainingCapacity();
}

test "a lane takes its request alone" {
    const lane: Lane = .{ .path = "/healthz", .crew = undefined };
    try std.testing.expect(lane.takes("GET /healthz HTTP/1.1\r\nHost: x\r\n\r\n"));
    for ([_][]const u8{
        "GET /healthzz HTTP/1.1\r\n\r\n",
        "GET /healthz?x=1 HTTP/1.1\r\n\r\n",
        "POST /healthz HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}",
        "GET /healthz HTTP/1.1\r\n\r\nGET /v1/graphql HTTP/1.1\r\n",
    }) |bytes| try std.testing.expect(!lane.takes(bytes));
}

test "a request is whole when its head and declared body are there" {
    try std.testing.expectEqual(Arrived{ .head = false, .whole = false }, arrived("GET / HTTP/1.1\r\nHost: x\r\n"));
    try std.testing.expectEqual(Arrived{ .head = true, .whole = true }, arrived("GET / HTTP/1.1\r\nHost: x\r\n\r\n"));
    try std.testing.expectEqual(Arrived{ .head = true, .whole = false, .size = 43 }, arrived("POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\nab"));
    try std.testing.expectEqual(Arrived{ .head = true, .whole = true }, arrived("POST / HTTP/1.1\r\ncontent-length: 2\r\n\r\nab"));
    try std.testing.expectEqual(Arrived{ .head = true, .whole = true }, arrived("POST / HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n"));
    try std.testing.expectEqual(Arrived{ .head = true, .whole = true }, arrived("POST / HTTP/1.1\r\nContent-Length: 999999\r\n\r\n"));
    // Two lengths are the parser's to refuse at once, whichever is larger.
    try std.testing.expectEqual(Arrived{ .head = true, .whole = true }, arrived("POST / HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 30\r\n\r\nab"));
    try std.testing.expectEqual(Arrived{ .head = true, .whole = true }, arrived("POST / HTTP/1.1\r\nContent-Length: x\r\n\r\n"));
}
