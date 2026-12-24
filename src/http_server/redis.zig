//! A few commands to a Redis or Valkey that may be slow, wrong or gone. Requests
//! only borrow a connection that is ready: one thread opens them, so a server that
//! is down costs a request nothing, and one that hangs a single short wait.

const std = @import("std");
const transport = @import("http_transport");

const Io = std.Io;
const tls = std.crypto.tls;
const log = std.log.scoped(.redis);

/// Sends more and answers more than a value and its frame never.
pub const max_value = 2 * 1024 * 1024;
const connect_seconds = 3;

pub const Address = struct {
    host: []const u8,
    port: u16 = 6379,
    username: []const u8 = "",
    password: []const u8 = "",
    database: u32 = 0,
    tls: bool = false,

    /// `redis://[user][:password]@host[:port][/database]`, or `rediss` for TLS.
    pub fn parse(a: std.mem.Allocator, url: []const u8) (error{InvalidRedisUrl} || std.mem.Allocator.Error)!Address {
        const uri = std.Uri.parse(url) catch return error.InvalidRedisUrl;
        var found: Address = .{ .host = "" };
        if (std.mem.eql(u8, uri.scheme, "rediss")) found.tls = true else if (!std.mem.eql(u8, uri.scheme, "redis")) return error.InvalidRedisUrl;
        if (uri.query != null or uri.fragment != null) return error.InvalidRedisUrl;
        const host = try (uri.host orelse return error.InvalidRedisUrl).toRawMaybeAlloc(a);
        found.host = try a.dupe(u8, std.mem.trim(u8, host, "[]"));
        if (found.host.len == 0) return error.InvalidRedisUrl;
        if (uri.port) |port| found.port = port;
        if (uri.user) |user| found.username = try a.dupe(u8, try user.toRawMaybeAlloc(a));
        if (uri.password) |password| found.password = try a.dupe(u8, try password.toRawMaybeAlloc(a));
        if (found.username.len != 0 and found.password.len == 0) return error.InvalidRedisUrl;
        const path = std.mem.trim(u8, try uri.path.toRawMaybeAlloc(a), "/");
        if (path.len != 0) found.database = std.fmt.parseInt(u32, path, 10) catch return error.InvalidRedisUrl;
        return found;
    }

    pub fn loopback(self: Address) bool {
        for ([_][]const u8{ "127.0.0.1", "::1", "localhost" }) |name| if (std.mem.eql(u8, self.host, name)) return true;
        return false;
    }
};

pub const Found = struct { value: []const u8, remaining_ms: i64 };

const Connection = struct {
    stream: Io.net.Stream,
    reader: transport.DeadlineReader,
    writer: transport.DeadlineWriter,
    secured: ?tls.Client = null,
    /// What `Client.epoch` was when it was opened.
    epoch: u64,
    buffers: struct {
        in: [tls.Client.min_buffer_len]u8,
        out: [tls.Client.min_buffer_len]u8,
        plain_in: [tls.Client.min_buffer_len]u8,
        plain_out: [tls.Client.min_buffer_len]u8,
    },

    fn input(self: *Connection) *Io.Reader {
        return if (self.secured) |*client| &client.reader else &self.reader.interface;
    }

    fn output(self: *Connection) *Io.Writer {
        return if (self.secured) |*client| &client.writer else &self.writer.interface;
    }

    /// The time for all that follows, both ways.
    fn begin(self: *Connection, timeout_ms: i64) void {
        self.reader.begin(timeout_ms);
        self.writer.begin();
        self.writer.timeout_ms = timeout_ms;
    }

    fn flush(self: *Connection) !void {
        if (self.secured) |*client| try client.writer.flush();
        try self.writer.interface.flush();
    }

    fn destroy(self: *Connection, gpa: std.mem.Allocator, io: Io) void {
        self.stream.close(io);
        gpa.destroy(self);
    }
};

fn send(out: *Io.Writer, parts: []const []const u8) Io.Writer.Error!void {
    try out.print("*{d}\r\n", .{parts.len});
    for (parts) |part| {
        try out.print("${d}\r\n", .{part.len});
        try out.writeAll(part);
        try out.writeAll("\r\n");
    }
}

const Reply = union(enum) { text: []const u8, integer: i64, nil, refused: []const u8 };

/// One reply that is not a list. `arena` keeps a value; short ones are borrowed
/// from the reader until it is read again.
fn receive(in: *Io.Reader, arena: std.mem.Allocator, limit: usize) !Reply {
    const line = std.mem.trimEnd(u8, try in.takeDelimiterInclusive('\n'), "\r\n");
    if (line.len == 0) return error.InvalidReply;
    const rest = line[1..];
    switch (line[0]) {
        '+' => return .{ .text = rest },
        '-' => return .{ .refused = rest },
        ':' => return .{ .integer = std.fmt.parseInt(i64, rest, 10) catch return error.InvalidReply },
        '$' => {
            const length = std.fmt.parseInt(i64, rest, 10) catch return error.InvalidReply;
            if (length == -1) return .nil;
            if (length < 0 or length > limit) return error.InvalidReply;
            const value = try in.readAlloc(arena, @intCast(length));
            if (!std.mem.eql(u8, try in.take(2), "\r\n")) return error.InvalidReply;
            return .{ .text = value };
        },
        else => return error.InvalidReply,
    }
}

pub const Client = struct {
    gpa: std.mem.Allocator,
    address: Address,
    /// The longest one command may take, there and back.
    timeout_ms: i64,
    /// Its own CA, or null for the system's.
    ca_file: ?[]const u8 = null,
    /// As many connections as may be asked at once.
    most: usize,
    mutex: Io.Mutex = .init,
    ready: std.ArrayListUnmanaged(*Connection) = .empty,
    open: usize = 0,
    wanted: usize = 1,
    /// Raised when one fails, so the others that were open then are not tried.
    epoch: u64 = 0,
    failures: std.atomic.Value(u64) = .init(0),
    up: std.atomic.Value(bool) = .init(false),
    authorities: std.crypto.Certificate.Bundle = .empty,
    authorities_lock: Io.RwLock = .init,

    pub fn init(gpa: std.mem.Allocator, io: Io, address: Address, timeout_ms: i64, most: usize, ca_file: ?[]const u8) !Client {
        var self: Client = .{ .gpa = gpa, .address = address, .timeout_ms = timeout_ms, .most = most, .ca_file = ca_file };
        errdefer self.deinit(io);
        try self.ready.ensureTotalCapacity(gpa, most);
        if (address.tls) {
            const now = Io.Clock.real.now(io);
            if (ca_file) |path| try self.authorities.addCertsFromFilePath(gpa, io, now, .cwd(), path) else try self.authorities.rescan(gpa, io, now);
        }
        return self;
    }

    /// After `keep` has returned and the last request is done.
    pub fn deinit(self: *Client, io: Io) void {
        for (self.ready.items) |connection| connection.destroy(self.gpa, io);
        self.ready.deinit(self.gpa);
        self.authorities.deinit(self.gpa);
        self.* = undefined;
    }

    /// Opens connections as they are wanted, until `stopping`. For a thread of its own.
    pub fn keep(self: *Client, io: Io, stopping: *const std.atomic.Value(bool)) void {
        var pause_ms: i64 = 100;
        while (!stopping.load(.acquire)) {
            const more = blk: {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                break :blk self.open < self.wanted;
            };
            var nap: i64 = 20;
            if (more) {
                if (self.connect(io)) |connection| {
                    self.mutex.lockUncancelable(io);
                    self.open += 1;
                    self.ready.appendAssumeCapacity(connection);
                    self.mutex.unlock(io);
                    if (!self.up.swap(true, .acq_rel)) log.info("shared cache reached", .{});
                    pause_ms = 100;
                    continue;
                } else |err| {
                    // The reason once, not at every attempt.
                    if (self.up.swap(false, .acq_rel) or pause_ms == 100) log.warn("shared cache not reached: {t}. Answers are kept by this server alone", .{err});
                    nap = pause_ms;
                    pause_ms = @min(pause_ms * 2, 2_000);
                }
            }
            Io.sleep(io, .fromMilliseconds(nap), .awake) catch return;
        }
    }

    fn connect(self: *Client, io: Io) !*Connection {
        const Outcome = union(enum) { reached: anyerror!Io.net.Stream, expired: Io.Cancelable!void };
        var buffer: [2]Outcome = undefined;
        var select: Io.Select(Outcome) = .init(io, &buffer);
        // One that arrives after its time is closed.
        defer while (select.cancel()) |late| switch (late) {
            .reached => |stream| if (stream) |open| open.close(io) else |_| {},
            .expired => {},
        };
        try select.concurrent(.reached, reach, .{ io, self.address });
        try select.concurrent(.expired, Io.sleep, .{ io, .fromSeconds(connect_seconds), .awake });
        const stream = switch (try select.await()) {
            .reached => |stream| try stream,
            .expired => return error.Timeout,
        };
        const connection = self.gpa.create(Connection) catch |err| {
            stream.close(io);
            return err;
        };
        errdefer connection.destroy(self.gpa, io);
        connection.stream = stream;
        connection.secured = null;
        connection.epoch = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            break :blk self.epoch;
        };
        const socket = stream.socket.handle;
        try transport.setNonblocking(socket);
        // A value's last piece would wait for the one before to be acknowledged.
        const on: c_int = 1;
        _ = std.c.setsockopt(socket, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &on, @sizeOf(c_int));
        connection.reader = .init(io, stream, &connection.buffers.in);
        connection.writer = .init(io, socket, &connection.buffers.out, connect_seconds * 1000);
        connection.begin(connect_seconds * 1000);
        if (self.address.tls) {
            var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
            io.random(&entropy);
            connection.secured = try tls.Client.init(&connection.reader.interface, &connection.writer.interface, .{
                .host = .{ .explicit = self.address.host },
                .ca = .{ .bundle = .{ .gpa = self.gpa, .io = io, .lock = &self.authorities_lock, .bundle = &self.authorities } },
                .read_buffer = &connection.buffers.plain_in,
                .write_buffer = &connection.buffers.plain_out,
                .entropy = &entropy,
                .realtime_now = Io.Clock.real.now(io),
            });
        }
        var scratch: [256]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        const out = connection.output();
        var asked: usize = 1;
        if (self.address.password.len != 0) {
            const parts = [_][]const u8{ "AUTH", self.address.username, self.address.password };
            if (self.address.username.len != 0) try send(out, &parts) else try send(out, &.{ parts[0], parts[2] });
            asked += 1;
        }
        if (self.address.database != 0) {
            var number: [16]u8 = undefined;
            try send(out, &.{ "SELECT", std.fmt.bufPrint(&number, "{d}", .{self.address.database}) catch unreachable });
            asked += 1;
        }
        try send(out, &.{"PING"});
        try connection.flush();
        for (0..asked) |_| switch (try receive(connection.input(), fixed.allocator(), 64)) {
            .text => {},
            // `NOAUTH`, `WRONGPASS`, `LOADING`: its first word says it, the rest may quote.
            .refused => |why| {
                log.warn("shared cache refused: {s}", .{why[0 .. std.mem.indexOfScalar(u8, why, ' ') orelse why.len]});
                return error.RedisRefused;
            },
            else => return error.InvalidReply,
        };
        return connection;
    }

    fn reach(io: Io, address: Address) anyerror!Io.net.Stream {
        if (Io.net.IpAddress.parse(address.host, address.port)) |ip| return ip.connect(io, .{ .mode = .stream }) else |_| {}
        return (try Io.net.HostName.init(address.host)).connect(io, address.port, .{ .mode = .stream });
    }

    /// One that is ready, or null: nobody waits for one.
    fn take(self: *Client, io: Io) ?*Connection {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.ready.pop()) |connection| {
            if (connection.epoch == self.epoch) return connection;
            self.open -= 1;
            connection.destroy(self.gpa, io);
        }
        if (self.open == self.wanted and self.up.load(.monotonic)) self.wanted = @min(self.wanted + 1, self.most);
        return null;
    }

    fn give(self: *Client, io: Io, connection: *Connection) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.ready.appendAssumeCapacity(connection);
    }

    /// What it was in the middle of is unknown, and so is the state of the others.
    fn drop(self: *Client, io: Io, connection: *Connection, err: anyerror) void {
        _ = self.failures.fetchAdd(1, .monotonic);
        const first = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const first = connection.epoch == self.epoch;
            if (first) self.epoch += 1;
            self.open -= 1;
            break :blk first;
        };
        if (first) {
            self.up.store(false, .release);
            log.warn("shared cache lost: {t}", .{err});
        }
        connection.destroy(self.gpa, io);
    }

    /// The value and how long it has left, or null where there is none to be had.
    pub fn get(self: *Client, io: Io, arena: std.mem.Allocator, key: []const u8) ?Found {
        const connection = self.take(io) orelse return null;
        const found = self.ask(connection, arena, key) catch |err| {
            self.drop(io, connection, err);
            return null;
        };
        self.give(io, connection);
        return found;
    }

    fn ask(self: *Client, connection: *Connection, arena: std.mem.Allocator, key: []const u8) !?Found {
        connection.begin(self.timeout_ms);
        const out = connection.output();
        try send(out, &.{ "GET", key });
        try send(out, &.{ "PTTL", key });
        try connection.flush();
        const in = connection.input();
        const value: ?[]const u8 = switch (try receive(in, arena, max_value)) {
            .text => |text| text,
            .nil => null,
            .refused => return error.RedisRefused,
            .integer => return error.InvalidReply,
        };
        const remaining = switch (try receive(in, arena, 0)) {
            .integer => |ms| ms,
            else => return error.InvalidReply,
        };
        // Gone between the two, or kept for ever, which nothing here asks for.
        if (remaining <= 0) return null;
        return .{ .value = value orelse return null, .remaining_ms = remaining };
    }

    /// Whether it was kept. Keeping is never required.
    pub fn put(self: *Client, io: Io, key: []const u8, value: []const u8, ttl_ms: i64) bool {
        if (value.len > max_value or ttl_ms <= 0) return false;
        const connection = self.take(io) orelse return false;
        self.tell(connection, key, value, ttl_ms) catch |err| {
            self.drop(io, connection, err);
            return false;
        };
        self.give(io, connection);
        return true;
    }

    fn tell(self: *Client, connection: *Connection, key: []const u8, value: []const u8, ttl_ms: i64) !void {
        connection.begin(self.timeout_ms);
        var number: [20]u8 = undefined;
        try send(connection.output(), &.{ "SET", key, value, "PX", std.fmt.bufPrint(&number, "{d}", .{ttl_ms}) catch unreachable });
        try connection.flush();
        var none: std.heap.FixedBufferAllocator = .init(&.{});
        switch (try receive(connection.input(), none.allocator(), 0)) {
            .text => {},
            .refused => return error.RedisRefused, // full, or a replica since a failover
            else => return error.InvalidReply,
        }
    }
};

test "an address is read from a URL, and what it cannot mean is refused" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try std.testing.expectEqualDeep(Address{ .host = "cache.internal", .port = 6380, .username = "app", .password = "p@ss:w/d", .database = 2, .tls = true }, try Address.parse(a, "rediss://app:p%40ss%3Aw%2Fd@cache.internal:6380/2"));
    try std.testing.expectEqualDeep(Address{ .host = "::1", .password = "x" }, try Address.parse(a, "redis://:x@[::1]"));
    try std.testing.expect((try Address.parse(a, "redis://localhost/")).loopback());
    for ([_][]const u8{ "", "localhost:6379", "http://localhost", "redis://", "redis://h/one", "redis://h?x=1", "redis://name@h" }) |url|
        try std.testing.expectError(error.InvalidRedisUrl, Address.parse(a, url));
}

test "replies are read whole, bounded, and never guessed at" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var in: Io.Reader = .fixed("$5\r\nab\r\nc\r\n:42\r\n$-1\r\n+OK\r\n-ERR no\r\n$0\r\n\r\n");
    try std.testing.expectEqualStrings("ab\r\nc", (try receive(&in, a, 5)).text);
    try std.testing.expectEqual(42, (try receive(&in, a, 0)).integer);
    try std.testing.expectEqual(.nil, std.meta.activeTag(try receive(&in, a, 0)));
    try std.testing.expectEqualStrings("OK", (try receive(&in, a, 0)).text);
    try std.testing.expectEqualStrings("ERR no", (try receive(&in, a, 0)).refused);
    try std.testing.expectEqualStrings("", (try receive(&in, a, 0)).text);
    for ([_][]const u8{ "\r\n", "*1\r\n", "$6\r\nabcdef\r\n", "$-2\r\n", "$x\r\n", "$3\r\nabcde", ":\r\n", "%0\r\n" }) |text| {
        in = .fixed(text);
        try std.testing.expectError(error.InvalidReply, receive(&in, a, 5));
    }
    for ([_][]const u8{ "", "+OK", "$3\r\nab" }) |text| {
        in = .fixed(text);
        try std.testing.expectError(error.EndOfStream, receive(&in, a, 5));
    }
}
