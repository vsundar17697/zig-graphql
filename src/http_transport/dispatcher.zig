//! Holds every public connection that is not being served. A worker is given
//! one only when a request has arrived, so idle keep-alive clients and clients
//! that send slowly cost a file descriptor and not a worker.

const std = @import("std");
const log = std.log.scoped(.http_transport);
const deadline = @import("socket_deadline.zig");

/// A connection on its way to a worker, or back.
pub const Conn = struct {
    stream: std.Io.net.Stream,
    /// Requests answered on it so far.
    served: u16 = 0,
    /// Of the read deadline, what the request took to arrive.
    spent_ms: i64 = 0,
    /// Answered before its body was read, so the client may still be sending.
    unread: bool = false,
    /// Set once the connection speaks another protocol: what it is to the
    /// worker, which is given it whenever bytes arrive, and at `due_ms`.
    upgraded: ?*anyopaque = null,
    due_ms: i64 = 0,
};

pub const Queue = std.Io.Queue(Conn);

/// What a request's head and body may take up and still be waited for here;
/// a larger body is read by the worker, under the same deadline.
const peek_size = 16 * 1024;
/// How often a half-arrived request is looked at again. Polling it would spin.
const partial_ms = 20;
/// A client that sends a byte at a time has them all read again for each, and
/// one that closed its side ends every poll at once. After this many, a request
/// is only looked at every `partial_ms`.
const max_told = 8;
const stop_check_ms = 200;
/// How long the rest of an unread body is thrown away before closing. Closing
/// on a client that is still sending resets it, and it may lose the answer.
const linger_ms = 2000;

const Parked = struct {
    conn: Conn,
    state: enum { idle, partial, ready, ending } = .idle,
    /// When it was parked while idle or ending, or its first byte came while partial.
    since_ms: i64,
    head_complete: bool = false,
    /// Whether the poll tells when a partial request has more. If not, it is
    /// looked at every `partial_ms`.
    waited_on: bool = false,
    /// How often it told, for one request.
    told: u8 = 0,

    fn polled(self: *const Parked) bool {
        return switch (self.state) {
            .idle, .ending => true,
            .partial => self.waited_on,
            .ready => false,
        };
    }
};

pub const Dispatcher = @This();

pub const Outcome = struct {
    /// Connections open on every listener, for the gauge only.
    active: *std.atomic.Value(u64),
    read_timeouts: *std.atomic.Value(u64),
};

allocator: std.mem.Allocator,
queue: *Queue,
limit: usize,
idle_ms: i64,
read_ms: i64,
outcome: Outcome,
/// Connections open, held here or with a worker. Not the management
/// listener's: a scrape must not take a client's place.
open: std.atomic.Value(usize) = .init(0),
/// Written to wake the poll: a new or returned connection waits in `incoming`.
wake: [2]std.c.fd_t,
mutex: std.Io.Mutex = .init,
incoming: std.ArrayList(Conn) = .empty,
closed: bool = false,
parked: std.ArrayList(Parked) = .empty,
fds: std.ArrayList(std.posix.pollfd) = .empty,

pub fn init(
    allocator: std.mem.Allocator,
    queue: *Queue,
    limit: usize,
    idle_ms: i64,
    read_ms: i64,
    outcome: Outcome,
) !Dispatcher {
    var self: Dispatcher = .{
        .allocator = allocator,
        .queue = queue,
        .limit = limit,
        .idle_ms = idle_ms,
        .read_ms = read_ms,
        .outcome = outcome,
        .wake = undefined,
    };
    if (std.c.pipe(&self.wake) != 0) return error.SystemResources;
    errdefer self.deinit();
    for (self.wake) |fd| try deadline.setNonblocking(fd);
    // Never grows, so holding a connection cannot fail for memory.
    try self.incoming.ensureTotalCapacity(allocator, limit);
    try self.parked.ensureTotalCapacity(allocator, limit);
    try self.fds.ensureTotalCapacity(allocator, limit + 1);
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
    if (self.open.load(.acquire) >= self.limit) return false;
    deadline.setNonblocking(stream.socket.handle) catch return false;
    _ = self.open.fetchAdd(1, .acq_rel);
    _ = self.outcome.active.fetchAdd(1, .monotonic);
    const conn: Conn = .{ .stream = stream };
    if (!self.park(io, conn)) self.close(io, conn);
    return true;
}

/// Hands back a connection a worker has answered on. False once stopped: it is
/// then the caller's to close.
pub fn park(self: *Dispatcher, io: std.Io, conn: Conn) bool {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.closed) return false;
    // Every open connection is counted against `limit`, so there is room.
    self.incoming.appendAssumeCapacity(conn);
    // A full pipe already wakes the poll.
    _ = std.c.write(self.wake[1], "w", 1);
    return true;
}

pub fn close(self: *Dispatcher, io: std.Io, conn: Conn) void {
    // Its place first: a client that sees the end and connects again at once
    // must not find it still taken.
    _ = self.open.fetchSub(1, .acq_rel);
    _ = self.outcome.active.fetchSub(1, .monotonic);
    conn.stream.close(io);
}

/// Closes once the client has: the answer is whole, and what else it sends is
/// discarded unread.
pub fn finish(self: *Dispatcher, io: std.Io, conn: Conn) void {
    if (!conn.unread or std.c.shutdown(conn.stream.socket.handle, std.c.SHUT.WR) != 0) return self.close(io, conn);
    if (!self.park(io, conn)) self.close(io, conn);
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
        // parser can find, is the worker's from here.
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

/// Looks at a connection with news. False when it is finished with.
fn examine(self: *Dispatcher, entry: *Parked, buffer: []u8, now: i64) bool {
    // This look, and the worker after it, read whatever there is.
    if (entry.told != 0) _ = wakeAt(entry.conn, 1);
    const bytes = peek(entry.conn, buffer) orelse return false;
    if (bytes.len == 0) return true;
    if (entry.state == .idle) {
        entry.state = .partial;
        entry.since_ms = now;
    }
    const found = arrived(bytes);
    entry.head_complete = found.head;
    if (found.whole) {
        entry.state = .ready;
        entry.conn.spent_ms = now - entry.since_ms;
    } else if (now - entry.since_ms >= self.read_ms) {
        // A worker answers a stalled body; a stalled head is just closed.
        if (!found.head) {
            _ = self.outcome.read_timeouts.fetchAdd(1, .monotonic);
            // Taken, so that closing says goodbye and does not reset.
            _ = std.c.recv(entry.conn.stream.socket.handle, buffer.ptr, buffer.len, std.c.MSG.DONTWAIT);
            return false;
        }
        entry.state = .ready;
        entry.conn.spent_ms = self.read_ms;
    } else {
        entry.waited_on = entry.told < max_told and wakeAt(entry.conn, @max(found.size, bytes.len + 1));
        entry.told +|= 1;
        return true;
    }
    return true;
}

/// Gives a worker everything that is ready, oldest first, as far as it takes.
fn dispatch(self: *Dispatcher, io: std.Io) void {
    var index: usize = 0;
    while (index < self.parked.items.len) {
        const entry = self.parked.items[index];
        if (entry.state != .ready) {
            index += 1;
            continue;
        }
        const taken = self.queue.put(io, &.{entry.conn}, 0) catch 0;
        if (taken == 0) return;
        _ = self.parked.orderedRemove(index);
    }
}

fn takeIncoming(self: *Dispatcher, io: std.Io, now: i64) void {
    var drained: [64]u8 = undefined;
    while (std.c.read(self.wake[0], &drained, drained.len) > 0) {}
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    for (self.incoming.items) |conn| self.parked.appendAssumeCapacity(.{
        .conn = conn,
        .state = if (conn.unread) .ending else .idle,
        .since_ms = now,
    });
    self.incoming.clearRetainingCapacity();
}

/// Runs until `stopping`, then gives workers what has bytes waiting and closes
/// the rest.
pub fn run(self: *Dispatcher, io: std.Io, stopping: *const std.atomic.Value(bool)) void {
    var buffer: [peek_size]u8 = undefined;
    while (!stopping.load(.acquire)) {
        self.takeIncoming(io, deadline.nowMs(io));
        self.fds.clearRetainingCapacity();
        self.fds.appendAssumeCapacity(.{ .fd = self.wake[0], .events = std.posix.POLL.IN, .revents = 0 });
        var wait_ms: i64 = stop_check_ms;
        var now = deadline.nowMs(io);
        for (self.parked.items) |*entry| {
            if (entry.polled()) self.fds.appendAssumeCapacity(.{ .fd = entry.conn.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 });
            switch (entry.state) {
                .idle, .ending => {
                    const until = if (entry.state == .ending) entry.since_ms + linger_ms else if (entry.conn.upgraded != null) entry.conn.due_ms else entry.since_ms + self.idle_ms;
                    wait_ms = @max(@min(wait_ms, until - now), 0);
                },
                .partial => wait_ms = @max(@min(wait_ms, if (entry.waited_on) entry.since_ms + self.read_ms - now else partial_ms), 0),
                .ready => wait_ms = @min(wait_ms, partial_ms),
            }
        }
        _ = std.posix.poll(self.fds.items, @intCast(wait_ms)) catch |err| {
            log.err("connection poll failed: {t}", .{err});
        };
        now = deadline.nowMs(io);
        var polled: usize = 1;
        var index: usize = 0;
        while (index < self.parked.items.len) {
            const entry = &self.parked.items[index];
            const news = entry.polled() and self.fds.items[polled].revents != 0;
            if (entry.polled()) polled += 1;
            const keep = switch (entry.state) {
                .idle => blk: {
                    if (entry.conn.upgraded != null) {
                        if (news or now >= entry.conn.due_ms) entry.state = .ready;
                        break :blk true;
                    }
                    if (news) break :blk self.examine(entry, &buffer, now);
                    break :blk now - entry.since_ms < self.idle_ms;
                },
                .ending => now - entry.since_ms < linger_ms and (!news or discard(entry.conn, &buffer)),
                .partial => if (news or !entry.waited_on or now - entry.since_ms >= self.read_ms) self.examine(entry, &buffer, now) else true,
                .ready => true,
            };
            if (keep) {
                index += 1;
            } else {
                self.close(io, entry.conn);
                _ = self.parked.orderedRemove(index);
            }
        }
        self.dispatch(io);
    }
    {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
    }
    self.takeIncoming(io, deadline.nowMs(io));
    // A stop ends an idle connection; one with bytes waiting is served, and an
    // upgraded one is its worker's to end.
    for (self.parked.items) |entry| {
        if (entry.told != 0) _ = wakeAt(entry.conn, 1);
        const waiting = if (entry.state == .ending) false else if (entry.conn.upgraded != null) true else if (peek(entry.conn, &buffer)) |bytes| bytes.len != 0 else false;
        if (!waiting) {
            self.close(io, entry.conn);
        } else if ((self.queue.put(io, &.{entry.conn}, 1) catch 0) == 0) {
            self.close(io, entry.conn);
        }
    }
    self.parked.clearRetainingCapacity();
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
