//! GraphQL over WebSocket, as the `graphql-transport-ws` protocol, and the
//! subscriptions held on it. A connection waits with the others in the
//! dispatcher and takes a worker only to read what it sent. A subscription is
//! its query read again at an interval, and sent when the answer changes;
//! subscriptions that read the same for the same permissions are read once, and
//! those that differ only in their parameters are asked about together. A
//! stream is read from its cursor on, and each batch sent once. See
//! docs/decisions/0034 and 0036.

const std = @import("std");
const pg_gql = @import("pg_gql");
const http_transport = @import("http_transport");
const engine = pg_gql.engine;
const websocket = http_transport.websocket;
const routes = @import("routes.zig");
const graphql_route = @import("graphql_route.zig");
const Server = @import("server.zig").Server;
const ServerContext = routes.ServerContext;

const protocol = "graphql-transport-ws";
/// One message, as large as an HTTP request's body may be.
const max_message = 64 * 1024;
/// Subscriptions on one connection.
const max_subscriptions = 100;
/// Threads that read subscriptions again, so the connections they can hold.
const readers = 2;
/// Every subscription that failed is read again, but ever less often.
const max_pause_ms = 30_000;
/// Reads asked about in one statement.
const max_together = 100;
/// How long all of those may have taken by themselves.
const max_together_us = std.time.us_per_s;
const max_answer_ms = 5_000;
/// Watches looked at to find them.
const max_looked_at = 1000;
/// How long a statement that failed or was slower than its reads is not used.
const alone_ms = 30_000;
/// How long a client may take to say who it is.
const init_ms = 10_000;
const ping_ms = 25_000;
/// How long a caller is served on one proof of who it is, unless the proof
/// itself ends sooner. A caller refused after that is disconnected.
const trusted_ms = 30_000;
/// What slow clients have yet to take, over all connections. Past this they
/// miss updates until some of it has gone.
const max_unsent = 64 * 1024 * 1024;

/// Close codes the protocol names, and those of RFC 6455.
const Code = enum(u16) {
    going_away = 1001,
    protocol_error = 1002,
    too_large = 1009,
    /// Connect again: what identified the caller now says something else.
    restart = 1012,
    bad_message = 4400,
    unauthorized = 4401,
    forbidden = 4403,
    init_timeout = 4408,
    duplicate_id = 4409,
    too_many_inits = 4429,
};

/// Who a connection speaks for, in memory of its own.
const Caller = struct {
    /// Empty for the administrator.
    role: []const u8 = "",
    /// The role as a trusted backend has it.
    backend: bool = false,
    claims: std.json.ObjectMap = .empty,
    tenant: ?engine.tenancy.Pinned = null,

    fn access(self: *const Caller, ctx: *const ServerContext) error{RoleGone}!?graphql_route.Access {
        if (self.role.len == 0) return null;
        const found = ctx.roles.getPtr(self.role) orelse return error.RoleGone;
        return .{
            .role = if (self.backend) found.backend orelse found else found,
            .signed_claims = self.claims,
            .tenant = self.tenant,
        };
    }

    fn copy(self: *const Caller, arena: std.mem.Allocator) !Caller {
        return .{
            .role = try arena.dupe(u8, self.role),
            .backend = self.backend,
            .claims = (try copied(arena, .{ .object = self.claims })).object,
            .tenant = if (self.tenant) |pinned| .{ .id = try arena.dupe(u8, pinned.id), .epoch = pinned.epoch, .valid_ms = pinned.valid_ms } else null,
        };
    }
};

fn isBackend(ctx: *const ServerContext, role: *const engine.Role) bool {
    return ctx.roles.getPtr(role.name).? != role;
}

fn copied(arena: std.mem.Allocator, value: std.json.Value) !std.json.Value {
    const text = try std.json.Stringify.valueAlloc(arena, value, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .allocate = .alloc_always });
}

/// Taken by the route in place of an answer, once it knows who asks.
pub const Identify = struct {
    arena: std.mem.Allocator,
    caller: ?Caller = null,
    expires: ?i64 = null,

    pub fn take(self: *Identify, ctx: *const ServerContext, request: *const std.http.Server.Request, access: ?graphql_route.Access) !void {
        const scoped = access orelse {
            self.caller = .{};
            return;
        };
        var claims = scoped.signed_claims orelse blk: {
            var named: std.json.ObjectMap = .empty;
            var sent = (try @import("session_headers.zig").collectHeaders(self.arena, request, scoped.role)).iterator();
            while (sent.next()) |entry| try named.put(self.arena, entry.key_ptr.*, .{ .string = entry.value_ptr.* });
            break :blk named;
        };
        // One caller has one description, whatever order it came in.
        claims = try claims.clone(self.arena);
        claims.sort(Ordered{ .names = claims.keys() });
        self.caller = try (Caller{
            .role = scoped.role.name,
            .backend = isBackend(ctx, scoped.role),
            .claims = claims,
            .tenant = scoped.tenant,
        }).copy(self.arena);
        self.expires = scoped.expires;
    }
};

const Ordered = struct {
    names: []const []const u8,
    pub fn lessThan(self: @This(), x: usize, y: usize) bool {
        return std.mem.lessThan(u8, self.names[x], self.names[y]);
    }
};

const Key = [std.crypto.hash.sha2.Sha256.digest_length]u8;

/// An operation as it is read again.
const Asked = struct {
    parameters: []const u8,
    /// What sets it apart from others: a stream's cursor does so by itself.
    asks: []const u8,
    /// How far a stream has got, as JSON.
    cursor: ?[]const u8 = null,

    fn copy(self: Asked, a: std.mem.Allocator) !Asked {
        return .{
            .parameters = try a.dupe(u8, self.parameters),
            .asks = try a.dupe(u8, self.asks),
            .cursor = if (self.cursor) |cursor| try a.dupe(u8, cursor) else null,
        };
    }
};

/// One query read again for everyone subscribed to it.
const Watch = struct {
    arena: std.heap.ArenaAllocator,
    key: Key,
    node: std.DoublyLinkedList.Node = .{},
    due_ms: i64,
    /// With a reader, and so in no list and not to be freed by others.
    reading: bool = false,
    failures: u4 = 0,
    /// The first subscriber's; the others' would answer the same.
    caller: Caller,
    head: []const u8,
    peer: std.Io.net.IpAddress,
    asked: Asked,
    /// Of the last answer.
    seen: u64,
    /// That answer was no news, and every subscriber has it: until something
    /// changes there is nothing to read, only to ask whether it has.
    settled: bool = false,
    /// How that is asked.
    probe: ?Probe = null,
    took_us: i64 = 0,
    subscribers: std.ArrayListUnmanaged(Subscriber) = .empty,

    fn askable(self: *const Watch, now: i64) bool {
        const probe = self.probe orelse return false;
        return self.settled and now >= probe.statement.alone_until_ms;
    }
};

const Probe = struct {
    arena: std.heap.ArenaAllocator,
    statement: *Statement,
    /// Its SQL is the statement's.
    read: pg_gql.executor.probe.Probe,
    standby: ?*@import("replica.zig").Replica,
    revision: engine.bundle.Digest,
};

/// SQL that watches have in common. Guarded by `Live.mutex`.
const Statement = struct {
    key: Key,
    watches: usize = 0,
    /// Of one read. Once there have been two, what asks about many.
    sql: []const u8,
    ready: bool = false,
    alone_until_ms: i64 = 0,
};

const Subscriber = struct {
    socket: *Socket,
    id: []const u8,
    /// Of the answer it has.
    seen: u64,
};

pub const Socket = struct {
    stream: std.Io.net.Stream,
    peer: std.Io.net.IpAddress,
    /// Names who asks, as a request head: the upgrade's own headers, and then
    /// those of the client's first message.
    head: []const u8,
    /// Read but not yet a whole frame.
    unread: std.ArrayListUnmanaged(u8) = .empty,
    /// The parts so far of a message sent in parts.
    parts: std.ArrayListUnmanaged(u8) = .empty,
    in_parts: bool = false,
    arena: std.heap.ArenaAllocator,
    /// Null until the client has said who it is.
    caller: ?Caller = null,
    /// When to answer for something without being sent anything.
    check_ms: i64,
    ping_ms: i64,
    /// Whether anything has arrived since the last ping.
    heard: bool = true,

    // Guarded by `Live.mutex`.
    /// Nothing read for the caller is sent after this.
    until_ms: i64 = 0,
    subscriptions: std.StringHashMapUnmanaged(*Watch) = .empty,
    /// What the client has not taken, from `sent` on.
    unsent: std.ArrayListUnmanaged(u8) = .empty,
    sent: usize = 0,
    /// When it last took any.
    taken_ms: i64 = 0,
    /// It took too long, and its worker has yet to hear of it.
    given_up: bool = false,
};

/// Whether a request asks for a WebSocket to the GraphQL endpoint.
pub fn asked(request: *const std.http.Server.Request) bool {
    const target = request.head.target;
    const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
    return std.mem.eql(u8, path, "/v1/graphql") and request.upgradeRequested() == .websocket;
}

fn nowMs() i64 {
    return pg_gql.pg_wire.monotonicMs();
}

pub const Live = struct {
    server: *Server,
    interval_ms: u32,
    mutex: std.Io.Mutex = .init,
    watches: std.AutoHashMapUnmanaged(Key, *Watch) = .empty,
    statements: std.AutoHashMapUnmanaged(Key, *Statement) = .empty,
    /// Those not being read, soonest first.
    due: std.DoublyLinkedList = .{},
    /// Sockets whose client has yet to take something.
    behind: std.ArrayListUnmanaged(*Socket) = .empty,
    unsent: usize = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    threads: [readers]?std.Thread = @splat(null),

    pub fn start(self: *Live) !void {
        for (&self.threads) |*thread| thread.* = try std.Thread.spawn(.{}, read, .{self});
    }

    /// Once no worker has a socket.
    pub fn stop(self: *Live) void {
        self.stopping.store(true, .release);
        for (&self.threads) |*thread| if (thread.*) |running| {
            running.join();
            thread.* = null;
        };
        std.debug.assert(self.watches.count() == 0);
        std.debug.assert(self.statements.count() == 0);
        self.watches.deinit(self.server.allocator);
        self.statements.deinit(self.server.allocator);
        self.behind.deinit(self.server.allocator);
        self.watches = .empty;
        self.statements = .empty;
        self.behind = .empty;
    }

    /// Answers an upgrade request. Null where it was refused.
    pub fn open(self: *Live, io: std.Io, request: *std.http.Server.Request, stream: std.Io.net.Stream, ctx: *const ServerContext) !?*Socket {
        routes.observed.route = .graphql;
        if (try routes.screenOrigin(request, ctx)) return null;
        var offered = false;
        var version = false;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-version")) version = std.mem.eql(u8, header.value, "13");
            if (!std.ascii.eqlIgnoreCase(header.name, "sec-websocket-protocol")) continue;
            var names = std.mem.splitScalar(u8, header.value, ',');
            while (names.next()) |name| offered = offered or std.mem.eql(u8, std.mem.trim(u8, name, " \t"), protocol);
        }
        const key = request.upgradeRequested().websocket orelse "";
        if (!version or key.len != 24) {
            try routes.respond(request, "{\"error\":\"unsupported WebSocket request\"}", .{ .status = .bad_request, .keep_alive = false, .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" }, .{ .name = "sec-websocket-version", .value = "13" },
            } });
            return null;
        }
        if (!offered) {
            try routes.respondJson(request, "{\"error\":\"the WebSocket subprotocol must be " ++ protocol ++ "\"}", .bad_request);
            return null;
        }
        const gpa = self.server.allocator;
        const now = nowMs();
        const socket = try gpa.create(Socket);
        errdefer gpa.destroy(socket);
        socket.* = .{
            .stream = stream,
            .peer = stream.socket.address,
            .head = undefined,
            .arena = .init(gpa),
            .check_ms = now + init_ms,
            .ping_ms = now + ping_ms,
        };
        errdefer socket.arena.deinit();
        socket.head = try carried(socket.arena.allocator(), request.head_buffer);
        errdefer socket.unread.deinit(gpa);
        var upgraded = try request.respondWebSocket(.{ .key = key, .extra_headers = &.{.{ .name = "sec-websocket-protocol", .value = protocol }} });
        try upgraded.flush();
        // A client need not wait to be answered before it speaks.
        try socket.unread.appendSlice(gpa, request.server.reader.in.buffered());
        routes.observed.status = 101;
        _ = self.server.metrics.websockets.fetchAdd(1, .monotonic);
        _ = io;
        return socket;
    }

    /// Reads what the client sent, on a worker. False once the connection is
    /// over; its close frame is then sent, and `close` is next.
    pub fn serve(self: *Live, io: std.Io, conn: *http_transport.Dispatcher.Conn) bool {
        const socket: *Socket = @ptrCast(@alignCast(conn.upgraded.?));
        // Whoever closes must let the client read why.
        conn.unread = true;
        const over: anyerror = if (self.turn(io, socket)) |due| {
            conn.due_ms = due;
            conn.unread = false;
            return true;
        } else |err| err;
        const code: Code = switch (over) {
            error.GoingAway => .going_away,
            error.Malformed => .protocol_error,
            error.TooLarge => .too_large,
            error.CallerChanged => .restart,
            error.BadMessage => .bad_message,
            error.Unauthorized => .unauthorized,
            error.Forbidden => .forbidden,
            error.InitTimeout => .init_timeout,
            error.DuplicateId => .duplicate_id,
            error.TooManyInits => .too_many_inits,
            // The client has gone, or said goodbye.
            error.Closed => return false,
            else => blk: {
                std.log.err("websocket failed: {t}", .{over});
                break :blk .going_away;
            },
        };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Behind what it has not taken, a frame would land inside another.
        if (socket.unsent.items.len != 0) return false;
        var body: [64]u8 = undefined;
        std.mem.writeInt(u16, body[0..2], @backingInt(code), .big);
        const reason = @tagName(code);
        @memcpy(body[2..][0..reason.len], reason);
        self.send(socket, .close, &.{body[0 .. 2 + reason.len]}) catch {};
        return false;
    }

    /// When to look at the socket next.
    fn turn(self: *Live, io: std.Io, socket: *Socket) !i64 {
        const gpa = self.server.allocator;
        if (self.server.stopping.load(.acquire)) return error.GoingAway;
        // Bounded, so one client does not keep a worker.
        const more = for (0..16) |_| {
            try self.take(io, socket);
            try socket.unread.ensureUnusedCapacity(gpa, 4096);
            const room = socket.unread.unusedCapacitySlice();
            const count = std.c.recv(socket.stream.socket.handle, room.ptr, room.len, std.c.MSG.DONTWAIT);
            if (count == 0) return error.Closed;
            if (count < 0) switch (std.posix.errno(count)) {
                .INTR => continue,
                .AGAIN => break false,
                else => return error.Closed,
            };
            socket.unread.items.len += @intCast(count);
            socket.heard = true;
        } else true;
        if (socket.unread.items.len == 0) socket.unread.clearAndFree(gpa);

        const now = nowMs();
        if (now >= socket.check_ms) {
            if (socket.caller == null) return error.InitTimeout;
            try self.identify(io, socket);
        }
        if (now >= socket.ping_ms) {
            // Nothing since the last one: the client is gone and cannot say so.
            if (!socket.heard) return error.Closed;
            socket.heard = false;
            socket.ping_ms = now + ping_ms;
            try self.say(io, socket, .ping, &.{});
        }
        return if (more) now else @min(socket.check_ms, socket.ping_ms);
    }

    /// Handles every whole frame that has arrived.
    fn take(self: *Live, io: std.Io, socket: *Socket) !void {
        const gpa = self.server.allocator;
        var used: usize = 0;
        defer {
            const left = socket.unread.items.len - used;
            std.mem.copyForwards(u8, socket.unread.items[0..left], socket.unread.items[used..]);
            socket.unread.shrinkRetainingCapacity(left);
        }
        while (try websocket.next(socket.unread.items[used..], max_message)) |frame| {
            used += frame.size;
            switch (frame.opcode) {
                .ping => try self.say(io, socket, .pong, &.{frame.payload}),
                .pong => {},
                .close => {
                    self.say(io, socket, .close, &.{frame.payload[0..@min(frame.payload.len, 2)]}) catch {};
                    return error.Closed;
                },
                .binary => return error.BadMessage,
                .text, .continuation => {
                    if ((frame.opcode == .continuation) != socket.in_parts) return error.Malformed;
                    if (frame.last and !socket.in_parts) {
                        try self.message(io, socket, frame.payload);
                        continue;
                    }
                    if (socket.parts.items.len + frame.payload.len > max_message) return error.TooLarge;
                    try socket.parts.appendSlice(gpa, frame.payload);
                    socket.in_parts = !frame.last;
                    if (!frame.last) continue;
                    defer socket.parts.clearAndFree(gpa);
                    try self.message(io, socket, socket.parts.items);
                },
                _ => unreachable,
            }
        }
    }

    fn message(self: *Live, io: std.Io, socket: *Socket, text: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(self.server.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // Numbers keep their digits, as in a request's body.
        if (!routes.withinBounds(text)) return error.BadMessage;
        var parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .parse_numbers = false }) catch |err|
            return if (err == error.OutOfMemory) err else error.BadMessage;
        pg_gql.ndc_ir.numbers.restore(&parsed);
        if (parsed != .object) return error.BadMessage;
        const sent = parsed.object;
        const kinds = enum { connection_init, ping, pong, subscribe, complete };
        const named = sent.get("type") orelse return error.BadMessage;
        if (named != .string) return error.BadMessage;
        const payload = sent.get("payload");
        switch (std.meta.stringToEnum(kinds, named.string) orelse return error.BadMessage) {
            .connection_init => {
                if (socket.caller != null) return error.TooManyInits;
                try add(socket, self.server.context.client_ip_header, payload);
                try self.identify(io, socket);
                try self.say(io, socket, .text, &.{"{\"type\":\"connection_ack\"}"});
            },
            .ping => try self.say(io, socket, .text, &.{"{\"type\":\"pong\"}"}),
            .pong => {},
            .subscribe => {
                if (socket.caller == null) return error.Unauthorized;
                const id = try identifier(sent);
                const wanted = payload orelse return error.BadMessage;
                if (wanted != .object) return error.BadMessage;
                try self.subscribe(io, a, socket, id, wanted.object);
            },
            .complete => {
                const id = try identifier(sent);
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                self.leave(socket, id);
            },
        }
    }

    /// Asks the routes who the socket's head speaks for, as they would for a
    /// request that carried it, and holds the socket to the answer.
    fn identify(self: *Live, io: std.Io, socket: *Socket) !void {
        var arena: std.heap.ArenaAllocator = .init(self.server.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var in: std.Io.Reader = .fixed(socket.head);
        var discarded: [1024]u8 = undefined;
        var out: std.Io.Writer.Discarding = .init(&discarded);
        var http: std.http.Server = .init(&in, &out.writer);
        var request = http.receiveHead() catch return error.Forbidden;
        routes.beginRequest(io, socket.head);
        routes.client_peer = socket.peer;
        var found: Identify = .{ .arena = a };
        {
            const generation = self.server.revisions.pin(io);
            defer self.server.revisions.unpin(io, generation);
            var ctx = @import("server.zig").contextOf(&self.server.context, generation);
            ctx.identify = &found;
            // What cannot be read of the headers names nobody.
            routes.handle(self.server.allocator, io, &request, &ctx) catch |err|
                if (err == error.OutOfMemory) return err;
        }
        const now = nowMs();
        const caller = found.caller orelse {
            @import("server.zig").record(self.server, io, .POST);
            // Whoever would say is unavailable. Nothing is sent meanwhile.
            if (socket.caller != null and routes.observed.status >= 500) {
                socket.check_ms = now + 5_000;
                return;
            }
            return error.Forbidden;
        };
        if (socket.caller) |*known| {
            if (!std.mem.eql(u8, try described(a, known), try described(a, &caller))) return error.CallerChanged;
        } else socket.caller = try caller.copy(socket.arena.allocator());

        var trusted: i64 = trusted_ms;
        if (caller.tenant) |pinned| trusted = @min(trusted, pinned.valid_ms);
        socket.check_ms = now + @divTrunc(trusted * 3, 4);
        if (found.expires) |at| {
            const left = (at *| std.time.ms_per_s) -| std.Io.Clock.real.now(io).toMilliseconds();
            trusted = @min(trusted, left);
            socket.check_ms = @min(socket.check_ms, now + left);
        }
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        socket.until_ms = now + trusted;
    }

    /// Runs one operation, and keeps it where it is a subscription.
    fn subscribe(self: *Live, io: std.Io, a: std.mem.Allocator, socket: *Socket, id: []const u8, payload: std.json.ObjectMap) !void {
        if (nowMs() >= socket.until_ms) try self.identify(io, socket);
        if (nowMs() >= socket.until_ms) return error.Forbidden;
        try self.settle(io, socket);
        const held = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (socket.subscriptions.contains(id)) return error.DuplicateId;
            break :blk socket.subscriptions.count();
        };

        // As the reader will have them, whatever order they came in.
        var parameters: std.json.ObjectMap = .empty;
        for ([_][]const u8{ "query", "operationName", "variables", "extensions" }) |name| {
            if (payload.get(name)) |value| if (value != .null) try parameters.put(a, name, value);
        }
        const quoted = try std.json.Stringify.valueAlloc(a, id, .{});

        routes.beginRequest(io, socket.head);
        routes.client_peer = socket.peer;
        routes.observed.route = .graphql;
        defer @import("server.zig").record(self.server, io, .POST);
        const caller = &socket.caller.?;
        const user = caller.claims.get("x-hasura-user-id");
        routes.observed.actor(if (caller.role.len == 0) "admin" else caller.role, if (user) |value| if (value == .string) value.string else null else null, if (caller.tenant) |pinned| pinned.id else null);

        const generation = self.server.revisions.pin(io);
        defer self.server.revisions.unpin(io, generation);
        const served = @import("server.zig").contextOf(&self.server.context, generation);
        var tenancy: engine.Tenancy = undefined;
        const ctx = @import("server.zig").forTenant(&served, &tenancy, caller.tenant);
        const access = caller.access(&ctx) catch return error.Forbidden;
        var subscribed: graphql_route.Subscribed = .{};
        const envelope = try graphql_route.answerNow(a, io, &ctx, access, parameters, null, &subscribed);
        if (refusal(&envelope)) |errors|
            return self.say(io, socket, .text, &.{ "{\"type\":\"error\",\"id\":", quoted, ",\"payload\":", try std.json.Stringify.valueAlloc(a, errors, .{}), "}" });
        const text = try std.json.Stringify.valueAlloc(a, envelope, .{});
        if (!subscribed.is) {
            try self.say(io, socket, .text, &.{ "{\"type\":\"next\",\"id\":", quoted, ",\"payload\":", text, "}" });
            return self.say(io, socket, .text, &.{ "{\"type\":\"complete\",\"id\":", quoted, "}" });
        }
        if (held >= max_subscriptions)
            return self.say(io, socket, .text, &.{ "{\"type\":\"error\",\"id\":", quoted, ",\"payload\":[{\"message\":\"a connection holds 100 subscriptions\"}]}" });

        const sent = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = parameters }, .{});
        const asked_for: Asked = if (subscribed.stream) |stream|
            .{ .parameters = sent, .asks = stream.asks, .cursor = stream.cursor }
        else
            .{ .parameters = sent, .asks = sent };
        const key = try watchKey(a, &ctx, access, socket.head, asked_for);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Together, so that no reader answers in between.
        try self.join(socket, id, key, asked_for, digest(text), nowMs() + self.interval_ms);
        if (subscribed.stream) |stream| if (stream.rows == 0 and envelope.object.get("errors") == null) return;
        try self.send(socket, .text, &.{ "{\"type\":\"next\",\"id\":", quoted, ",\"payload\":", text, "}" });
    }

    /// Adds a subscriber to the watch of `key`, made for it if there is none.
    /// `id` is copied. Holds `mutex`.
    fn join(self: *Live, socket: *Socket, id: []const u8, key: Key, asked_for: Asked, seen: u64, due_ms: i64) !void {
        const gpa = self.server.allocator;
        const own = try gpa.dupe(u8, id);
        errdefer gpa.free(own);
        try socket.subscriptions.ensureUnusedCapacity(gpa, 1);
        try self.watches.ensureUnusedCapacity(gpa, 1);
        const watch = self.watches.get(key) orelse blk: {
            const made = try gpa.create(Watch);
            errdefer gpa.destroy(made);
            made.* = .{ .arena = .init(gpa), .key = key, .due_ms = due_ms, .caller = undefined, .head = undefined, .peer = socket.peer, .asked = undefined, .seen = seen };
            errdefer made.arena.deinit();
            const a = made.arena.allocator();
            made.caller = try socket.caller.?.copy(a);
            made.head = try a.dupe(u8, socket.head);
            made.asked = try asked_for.copy(a);
            try made.subscribers.ensureUnusedCapacity(gpa, 1);
            self.watches.putAssumeCapacityNoClobber(key, made);
            self.schedule(made);
            _ = self.server.metrics.subscription_queries.fetchAdd(1, .monotonic);
            break :blk made;
        };
        try watch.subscribers.append(gpa, .{ .socket = socket, .id = own, .seen = seen });
        if (seen != watch.seen) watch.settled = false;
        socket.subscriptions.putAssumeCapacityNoClobber(own, watch);
        _ = self.server.metrics.subscriptions.fetchAdd(1, .monotonic);
    }

    /// Ends one subscription, if there is one. Holds `mutex`.
    fn leave(self: *Live, socket: *Socket, id: []const u8) void {
        const watch = (socket.subscriptions.fetchRemove(id) orelse return).value;
        for (watch.subscribers.items, 0..) |entry, index| {
            if (entry.socket != socket or !std.mem.eql(u8, entry.id, id)) continue;
            _ = watch.subscribers.swapRemove(index);
            self.server.allocator.free(entry.id);
            break;
        } else unreachable;
        _ = self.server.metrics.subscriptions.fetchSub(1, .monotonic);
        if (watch.subscribers.items.len == 0 and !watch.reading) {
            self.due.remove(&watch.node);
            self.discard(watch);
        }
    }

    /// Frees a watch nobody is subscribed to, that is in no list. Holds `mutex`.
    fn discard(self: *Live, watch: *Watch) void {
        const gpa = self.server.allocator;
        // Another may have taken its place.
        if (self.watches.get(watch.key) == watch) _ = self.watches.remove(watch.key);
        self.dropProbe(watch);
        watch.subscribers.deinit(gpa);
        watch.arena.deinit();
        gpa.destroy(watch);
        _ = self.server.metrics.subscription_queries.fetchSub(1, .monotonic);
    }

    /// Holds `mutex`.
    fn dropProbe(self: *Live, watch: *Watch) void {
        const probe = watch.probe orelse return;
        watch.probe = null;
        probe.arena.deinit();
        const statement = probe.statement;
        statement.watches -= 1;
        if (statement.watches != 0) return;
        _ = self.statements.remove(statement.key);
        self.server.allocator.free(statement.sql);
        self.server.allocator.destroy(statement);
    }

    /// Keeps how to ask whether the answer just read has changed.
    fn keepProbe(self: *Live, io: std.Io, watch: *Watch, found: graphql_route.Subscribed.Probe, revision: engine.bundle.Digest) !void {
        const gpa = self.server.allocator;
        if (watch.probe) |*held| {
            if (held.standby == found.standby and std.mem.eql(u8, &held.read.answer, &found.read.answer) and std.mem.eql(u8, &held.revision, &revision)) return;
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const params = try arena.allocator().alloc(?[]const u8, found.read.params.len);
        for (found.read.params, params) |param, *copy| copy.* = if (param) |text| try arena.allocator().dupe(u8, text) else null;
        var key: Key = undefined;
        std.crypto.hash.sha2.Sha256.hash(found.read.sql, &key, .{});

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const statement = self.statements.get(key) orelse blk: {
            try self.statements.ensureUnusedCapacity(gpa, 1);
            const made = try gpa.create(Statement);
            errdefer gpa.destroy(made);
            made.* = .{ .key = key, .sql = try gpa.dupe(u8, found.read.sql) };
            self.statements.putAssumeCapacityNoClobber(key, made);
            break :blk made;
        };
        statement.watches += 1;
        self.dropProbe(watch);
        watch.probe = .{
            .arena = arena,
            .statement = statement,
            .read = .{ .sql = "", .params = params, .answer = found.read.answer },
            .standby = found.standby,
            .revision = revision,
        };
    }

    /// Puts a watch where it is due. Nearly always last, so it is looked for
    /// from there. Holds `mutex`.
    fn schedule(self: *Live, watch: *Watch) void {
        var earlier = self.due.last;
        while (earlier) |node| : (earlier = node.prev) {
            const other: *Watch = @fieldParentPtr("node", node);
            if (other.due_ms <= watch.due_ms) return self.due.insertAfter(node, &watch.node);
        }
        self.due.prepend(&watch.node);
    }

    /// Frees a socket its worker is done with. The stream is the dispatcher's.
    pub fn close(self: *Live, io: std.Io, socket: *Socket) void {
        const gpa = self.server.allocator;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            while (true) {
                var ids = socket.subscriptions.keyIterator();
                self.leave(socket, (ids.next() orelse break).*);
            }
            self.caughtUp(socket);
        }
        socket.subscriptions.deinit(gpa);
        socket.unread.deinit(gpa);
        socket.parts.deinit(gpa);
        socket.arena.deinit();
        gpa.destroy(socket);
        _ = self.server.metrics.websockets.fetchSub(1, .monotonic);
    }

    /// Sends one frame made of `parts`, or keeps what the client does not take
    /// now. Holds `mutex`.
    fn send(self: *Live, socket: *Socket, opcode: websocket.Opcode, parts: []const []const u8) error{ OutOfMemory, Closed }!void {
        var length: usize = 0;
        for (parts) |part| length += part.len;
        var buffer: [10]u8 = undefined;
        const header = websocket.header(&buffer, opcode, length);
        var small: [2048]u8 = undefined;
        var gathered: std.Io.Writer = .fixed(&small);
        // One packet for a small message, and no copy of a large one.
        gathered.writeAll(header) catch unreachable;
        for (parts) |part| {
            if (part.len <= small.len - gathered.end) {
                gathered.writeAll(part) catch unreachable;
                continue;
            }
            try self.push(socket, gathered.buffered());
            gathered.end = 0;
            try self.push(socket, part);
        }
        try self.push(socket, gathered.buffered());
    }

    fn push(self: *Live, socket: *Socket, bytes: []const u8) error{ OutOfMemory, Closed }!void {
        const gpa = self.server.allocator;
        var left = bytes;
        if (socket.unsent.items.len == 0) left = left[try offer(socket, left)..];
        if (left.len == 0) return;
        if (socket.unsent.items.len == 0) {
            try self.behind.append(gpa, socket);
            socket.taken_ms = nowMs();
        }
        socket.unsent.appendSlice(gpa, left) catch |err| {
            // Half a frame is no use to anyone.
            _ = std.c.shutdown(socket.stream.socket.handle, std.c.SHUT.RDWR);
            if (socket.unsent.items.len == 0) _ = self.behind.pop();
            return err;
        };
        self.unsent += left.len;
    }

    /// What the client takes of `bytes` without being waited for.
    fn offer(socket: *Socket, bytes: []const u8) error{Closed}!usize {
        var taken: usize = 0;
        while (taken < bytes.len) {
            const count = std.c.send(socket.stream.socket.handle, bytes[taken..].ptr, bytes.len - taken, std.c.MSG.NOSIGNAL);
            if (count >= 0) {
                taken += @intCast(count);
                continue;
            }
            switch (std.posix.errno(count)) {
                .INTR => {},
                .AGAIN => break,
                else => return error.Closed,
            }
        }
        return taken;
    }

    fn say(self: *Live, io: std.Io, socket: *Socket, opcode: websocket.Opcode, parts: []const []const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.send(socket, opcode, parts);
    }

    /// Offers a client what it is behind by. True once it has everything.
    /// Holds `mutex`.
    fn catchUp(self: *Live, socket: *Socket) error{Closed}!bool {
        if (socket.unsent.items.len == 0) return true;
        const taken = try offer(socket, socket.unsent.items[socket.sent..]);
        socket.sent += taken;
        self.unsent -= taken;
        if (taken != 0) socket.taken_ms = nowMs();
        if (socket.sent != socket.unsent.items.len) return false;
        self.caughtUp(socket);
        return true;
    }

    /// Forgets what a socket has not sent. Holds `mutex`.
    fn caughtUp(self: *Live, socket: *Socket) void {
        if (socket.unsent.items.len == 0) return;
        self.unsent -= socket.unsent.items.len - socket.sent;
        socket.unsent.clearAndFree(self.server.allocator);
        socket.sent = 0;
        const index = std.mem.indexOfScalar(*Socket, self.behind.items, socket).?;
        _ = self.behind.swapRemove(index);
    }

    /// Waits until a client has taken what it was sent, as long as one may take
    /// over a response, before it is answered anything else.
    fn settle(self: *Live, io: std.Io, socket: *Socket) !void {
        while (true) {
            const left_ms = blk: {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (try self.catchUp(socket)) return;
                if (self.giveUp(socket)) return error.Closed;
                break :blk socket.taken_ms + self.server.timeouts.write_ms - nowMs();
            };
            _ = http_transport.waitForPeer(io, socket.stream.socket.handle, std.posix.POLL.OUT, left_ms) catch |err| {
                if (err != error.Timeout) return error.Closed;
            };
        }
    }

    /// Whether a client has taken nothing for as long as it may, counted once.
    /// Holds `mutex`.
    fn giveUp(self: *Live, socket: *Socket) bool {
        if (nowMs() - socket.taken_ms < self.server.timeouts.write_ms) return false;
        if (!socket.given_up) _ = self.server.metrics.write_timeouts.fetchAdd(1, .monotonic);
        socket.given_up = true;
        return true;
    }

    /// One reader's loop.
    fn read(self: *Live) void {
        var threaded: std.Io.Threaded = .init(self.server.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        while (!self.stopping.load(.acquire)) {
            var wait_ms: i64 = 100;
            var together: [max_together]*Watch = undefined;
            const taken: []const *Watch = blk: {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                const now = nowMs();
                var index = self.behind.items.len;
                while (index > 0) {
                    index -= 1;
                    const socket = self.behind.items[index];
                    if (self.catchUp(socket) catch false) continue;
                    wait_ms = 20;
                    // Its worker is told the connection has ended.
                    if (self.giveUp(socket)) _ = std.c.shutdown(socket.stream.socket.handle, std.c.SHUT.RDWR);
                }
                const node = self.due.first orelse break :blk &.{};
                const soonest: *Watch = @fieldParentPtr("node", node);
                if (soonest.due_ms > now) {
                    wait_ms = @min(wait_ms, soonest.due_ms - now);
                    break :blk &.{};
                }
                break :blk self.gather(soonest, now, &together);
            };
            if (taken.len > 1) self.askAbout(io, taken) else if (taken.len == 1) self.refresh(io, taken[0]) else io.sleep(.fromMilliseconds(wait_ms), .awake) catch return;
        }
    }

    /// Takes a watch that is due and, if it can be asked about with others,
    /// those due soon. They are due together from then on. Holds `mutex`.
    fn gather(self: *Live, soonest: *Watch, now: i64, together: *[max_together]*Watch) []const *Watch {
        together[0] = soonest;
        var count: usize = 1;
        if (soonest.askable(now)) {
            const soon = now + self.interval_ms / 4;
            var took_us = soonest.took_us;
            var looked_at: usize = 0;
            var next = soonest.node.next;
            while (next) |node| : (next = node.next) {
                const other: *Watch = @fieldParentPtr("node", node);
                looked_at += 1;
                if (count == together.len or looked_at > max_looked_at or other.due_ms > soon or took_us > max_together_us) break;
                if (!other.askable(now) or other.probe.?.statement != soonest.probe.?.statement or other.probe.?.standby != soonest.probe.?.standby) continue;
                together[count] = other;
                count += 1;
                took_us += other.took_us;
            }
        }
        for (together[0..count]) |watch| {
            self.due.remove(&watch.node);
            watch.reading = true;
        }
        return together[0..count];
    }

    /// Asks which of the watches have changed. Those that have are due at once.
    fn askAbout(self: *Live, io: std.Io, watches: []const *Watch) void {
        var arena: std.heap.ArenaAllocator = .init(self.server.allocator);
        defer arena.deinit();
        var same: [max_together]bool = @splat(false);
        const began = nowMs();
        var alone = false;
        self.compare(io, arena.allocator(), watches, same[0..watches.len]) catch |err| {
            std.log.warn("subscriptions are read one by one for {d} s: {t}", .{ alone_ms / 1000, err });
            @memset(&same, false);
            alone = true;
        };
        var took_us: i64 = 0;
        for (watches) |watch| took_us += watch.took_us;

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const now = nowMs();
        // One plan for all may be a bad one.
        if (alone or now - began > 100 + @divFloor(took_us, 1000)) watches[0].probe.?.statement.alone_until_ms = now + alone_ms;
        for (watches, same[0..watches.len]) |watch, is_same| {
            watch.reading = false;
            if (watch.subscribers.items.len == 0) {
                self.discard(watch);
                continue;
            }
            watch.settled = watch.settled and is_same;
            watch.due_ms = if (is_same) now + self.interval_ms else now;
            self.schedule(watch);
        }
    }

    fn compare(self: *Live, io: std.Io, a: std.mem.Allocator, watches: []const *Watch, same: []bool) !void {
        const first = &watches[0].probe.?;
        routes.beginRequest(io, watches[0].head);
        const generation = self.server.revisions.pin(io);
        defer self.server.revisions.unpin(io, generation);
        const probes = try a.alloc(*const pg_gql.executor.probe.Probe, watches.len);
        for (watches, probes) |watch, *probe| {
            // All are read again: the revision has only just changed.
            if (!std.mem.eql(u8, &watch.probe.?.revision, &generation.manifest.bundle)) return;
            probe.* = &watch.probe.?.read;
        }
        if (first.standby) |standby| if (!standby.usable.load(.monotonic)) return;
        var lease = try (if (first.standby) |standby| &standby.pool else self.server.context.pool).acquire(io);
        defer lease.release(io);
        lease.conn.deadline_ms = nowMs() + @min(max_answer_ms, self.server.context.request_timeout_ms);
        _ = self.server.metrics.subscription_reads.fetchAdd(1, .monotonic);
        if (first.standby != null) _ = self.server.metrics.replica_reads.fetchAdd(1, .monotonic);
        const asking = self.prepared(io, a, lease.conn, first.statement) catch |err| {
            lease.markBrokenUnless(err);
            return err;
        };
        pg_gql.executor.probe.compare(a, lease.conn, asking, probes, same) catch |err| {
            lease.markBrokenUnless(err);
            return err;
        };
    }

    /// The SQL that asks about many reads of a statement, made the first time.
    fn prepared(self: *Live, io: std.Io, a: std.mem.Allocator, conn: *pg_gql.pg_wire.Connection, statement: *Statement) ![]const u8 {
        const gpa = self.server.allocator;
        const sql = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const held = try a.dupe(u8, statement.sql);
            if (statement.ready) return held;
            break :blk held;
        };
        const asking = try pg_gql.executor.probe.statement(a, conn, sql);
        const kept = try gpa.dupe(u8, asking);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // The other reader may have been first.
        if (statement.ready) {
            gpa.free(kept);
            return asking;
        }
        gpa.free(statement.sql);
        statement.sql = kept;
        statement.ready = true;
        return asking;
    }

    /// Reads one watch again, and tells its subscribers what has changed.
    fn refresh(self: *Live, io: std.Io, watch: *Watch) void {
        var arena: std.heap.ArenaAllocator = .init(self.server.allocator);
        defer arena.deinit();
        const began = pg_gql.pg_wire.trace.nowUs();
        const kept = self.reread(io, arena.allocator(), watch) catch |err| kept: {
            std.log.err("subscription failed: {t}", .{err});
            watch.failures +|= 1;
            break :kept true;
        };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        watch.reading = false;
        watch.took_us = @intCast(pg_gql.pg_wire.trace.nowUs() - began);
        if (watch.failures != 0) watch.settled = false;
        if (!kept or watch.subscribers.items.len == 0) return self.discard(watch);
        watch.due_ms = nowMs() + @min(@as(i64, self.interval_ms) << watch.failures, @max(max_pause_ms, self.interval_ms));
        self.schedule(watch);
    }

    /// False where nothing is to be read for it again.
    fn reread(self: *Live, io: std.Io, a: std.mem.Allocator, watch: *Watch) !bool {
        _ = self.server.metrics.subscription_reads.fetchAdd(1, .monotonic);
        routes.beginRequest(io, watch.head);
        routes.client_peer = watch.peer;
        const generation = self.server.revisions.pin(io);
        defer self.server.revisions.unpin(io, generation);
        const served = @import("server.zig").contextOf(&self.server.context, generation);
        var tenancy: engine.Tenancy = undefined;
        const ctx = @import("server.zig").forTenant(&served, &tenancy, watch.caller.tenant);
        const parameters = (try pg_gql.ndc_ir.numbers.parse(a, watch.asked.parameters)).object;
        const access = watch.caller.access(&ctx) catch {
            try self.end(io, watch, "[{\"message\":\"requested role is unavailable\",\"extensions\":{\"path\":\"$\",\"code\":\"access-denied\"}}]");
            return false;
        };
        var subscribed: graphql_route.Subscribed = .{};
        const envelope = try graphql_route.answerNow(a, io, &ctx, access, parameters, .{ .cursor = watch.asked.cursor }, &subscribed);
        // Another revision may tell apart callers this one did not. Asked
        // before anything is sent, and after the read has named its operation.
        if (!std.mem.eql(u8, &watch.key, &try watchKey(a, &ctx, access, watch.head, watch.asked))) {
            try self.separate(io, a, &ctx, watch);
            return false;
        }
        // Refused as a query is: what it asks for is no longer to be had.
        if (refusal(&envelope)) |errors| if (routes.observed.status < 500) {
            try self.end(io, watch, try std.json.Stringify.valueAlloc(a, errors, .{}));
            return false;
        };
        watch.failures = if (envelope.object.get("errors") == null) 0 else watch.failures +| 1;
        const text = try std.json.Stringify.valueAlloc(a, envelope, .{});
        const seen = digest(text);
        const stream = if (envelope.object.get("errors") == null) subscribed.stream else null;
        var further = watch.asked;
        if (stream) |found| further.cursor = found.cursor;
        const next_key = try watchKey(a, &ctx, access, watch.head, further);
        const news = seen != watch.seen or watch.failures != 0 or (if (stream) |found| found.rows != 0 else false);
        if (!news) if (subscribed.probe) |probe| try self.keepProbe(io, watch, probe, generation.manifest.bundle);

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const now = nowMs();
        var index: usize = 0;
        while (index < watch.subscribers.items.len) {
            const entry = &watch.subscribers.items[index];
            index += 1;
            if (stream) |found| if (found.rows == 0) {
                entry.seen = seen;
                continue;
            };
            // One that is behind gets the newest once it has caught up, or of a
            // stream the same rows: it stays at this cursor.
            if ((entry.seen == seen and stream == null) or now >= entry.socket.until_ms or entry.socket.unsent.items.len != 0 or self.unsent > max_unsent) continue;
            const quoted = try std.json.Stringify.valueAlloc(a, entry.id, .{});
            // A client that has gone is its worker's to close.
            self.send(entry.socket, .text, &.{ "{\"type\":\"next\",\"id\":", quoted, ",\"payload\":", text, "}" }) catch continue;
            entry.seen = seen;
            _ = self.server.metrics.subscription_updates.fetchAdd(1, .monotonic);
            if (stream == null) continue;
            // On to the read of those that have got as far.
            const socket = entry.socket;
            const id = try a.dupe(u8, entry.id);
            index -= 1;
            self.leave(socket, id);
            try self.join(socket, id, next_key, further, seen, now + self.interval_ms);
        }
        watch.seen = seen;
        watch.settled = !news and subscribed.probe != null and for (watch.subscribers.items) |entry| {
            if (entry.seen != seen) break false;
        } else true;
        return true;
    }

    /// Ends every subscription to a watch, with the reason.
    fn end(self: *Live, io: std.Io, watch: *Watch, errors: []const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (watch.subscribers.items.len != 0) {
            const entry = watch.subscribers.items[0];
            const quoted = try std.json.Stringify.valueAlloc(self.server.allocator, entry.id, .{});
            defer self.server.allocator.free(quoted);
            self.send(entry.socket, .text, &.{ "{\"type\":\"error\",\"id\":", quoted, ",\"payload\":", errors, "}" }) catch {};
            self.leave(entry.socket, entry.id);
        }
    }

    /// Gives each subscriber the watch its own caller now has.
    fn separate(self: *Live, io: std.Io, a: std.mem.Allocator, ctx: *const ServerContext, watch: *Watch) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Not to be joined again: it is one caller's, and maybe no longer theirs.
        if (self.watches.get(watch.key) == watch) _ = self.watches.remove(watch.key);
        while (watch.subscribers.items.len != 0) {
            const entry = watch.subscribers.items[0];
            const id = try a.dupe(u8, entry.id);
            // Its role is there: it is the watch's.
            const key = try watchKey(a, ctx, entry.socket.caller.?.access(ctx) catch unreachable, entry.socket.head, watch.asked);
            self.leave(entry.socket, entry.id);
            try self.join(entry.socket, id, key, watch.asked, entry.seen, nowMs());
        }
    }
};

/// The errors of an operation that was refused, and so has no data.
fn refusal(envelope: *const std.json.Value) ?std.json.Value {
    if (envelope.object.get("data") != null) return null;
    return envelope.object.get("errors").?;
}

fn digest(text: []const u8) u64 {
    return std.hash.Wyhash.hash(0, text);
}

fn identifier(sent: std.json.ObjectMap) error{BadMessage}![]const u8 {
    const id = sent.get("id") orelse return error.BadMessage;
    if (id != .string or id.string.len == 0) return error.BadMessage;
    return id.string;
}

fn described(a: std.mem.Allocator, caller: *const Caller) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{ caller.role, caller.backend, std.json.Value{ .object = caller.claims }, if (caller.tenant) |pinned| pinned.id else "", if (caller.tenant) |pinned| pinned.epoch else 0 }, .{});
}

/// What an answer depends on: the operation, the role and tenant, where it is
/// read, and the claims the role's rules name. A claim no rule names, such as
/// the user's ID where rows are not the user's, lets others share the read.
/// A service a row is joined to is told every claim, and may be sent the
/// caller's own headers: what it answers is for that caller alone.
fn watchKey(a: std.mem.Allocator, ctx: *const ServerContext, access: ?graphql_route.Access, head: []const u8, asked_for: Asked) !Key {
    var claims: std.json.ObjectMap = .empty;
    var role: []const u8 = "";
    var session: ?engine.Session = null;
    if (access) |scoped| {
        role = scoped.role.name;
        for (scoped.signed_claims.?.keys(), scoped.signed_claims.?.values()) |name, value| {
            // A function that takes the session may read any of it.
            if (scoped.role.takes_session or scoped.role.joins_remotes or scoped.role.claim_names.contains(name)) try claims.put(a, name, value);
        }
        session = .{ .role = scoped.role, .tenant = scoped.tenant, .claims = .{ .signed = scoped.signed_claims.? } };
    }
    const text = try std.json.Stringify.valueAlloc(a, .{
        .role = role,
        .backend = if (access) |scoped| isBackend(ctx, scoped.role) else false,
        .claims = std.json.Value{ .object = claims },
        .tenant = if (access) |scoped| if (scoped.tenant) |pinned| .{ pinned.id, pinned.epoch } else null else null,
        .read_from = graphql_route.routedTo(ctx, session),
        .primary = routes.primary_reads,
        .head = if (if (access) |scoped| scoped.role.joins_remotes else ctx.joins.count() != 0) head else "",
        .asks = asked_for.asks,
        .cursor = asked_for.cursor,
    }, .{});
    var key: Key = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &key, .{});
    return key;
}

/// Headers about one request, or its connection, that say nothing of who asks.
const about_request = [_][]const u8{ "connection", "upgrade", "content-length", "content-type", "transfer-encoding", "expect", "idempotency-key", "traceparent" };

fn among(names: []const []const u8, name: []const u8) bool {
    for (names) |other| if (std.ascii.eqlIgnoreCase(other, name)) return true;
    return false;
}

/// The head of a request with the upgrade's headers.
fn carried(arena: std.mem.Allocator, head: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("POST /v1/graphql HTTP/1.1\r\ncontent-length: 0\r\n");
    var headers = std.http.HeaderIterator.init(head);
    while (headers.next()) |header| {
        if (among(&about_request, header.name) or std.ascii.startsWithIgnoreCase(header.name, "sec-")) continue;
        try out.writer.print("{s}: {s}\r\n", .{ header.name, header.value });
    }
    try out.writer.writeAll("\r\n");
    return out.written();
}

/// Adds the headers of a `connection_init`, which a browser cannot send with
/// the upgrade: `{"headers": {...}}` as v2 has it, or the names themselves.
/// None can replace what the upgrade carried, or say what only a browser or a
/// proxy may.
fn add(socket: *Socket, client_ip_header: []const u8, payload: ?std.json.Value) !void {
    const given = payload orelse return;
    if (given == .null) return;
    if (given != .object) return error.BadMessage;
    const inner = given.object.get("headers");
    const headers = if (inner) |named| if (named == .object) named.object else return error.BadMessage else given.object;
    const arena = socket.arena.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(socket.head[0 .. socket.head.len - 2]);
    for (headers.keys(), headers.values()) |name, value| {
        if (value != .string) {
            if (inner == null) continue;
            return error.BadMessage;
        }
        if (!isHeader(name, value.string)) return error.BadMessage;
        if (among(&about_request, name) or among(&.{ "host", "origin", "cookie", "forwarded", "x-real-ip" }, name)) continue;
        if (std.ascii.startsWithIgnoreCase(name, "sec-") or std.ascii.startsWithIgnoreCase(name, "x-forwarded-")) continue;
        if (client_ip_header.len != 0 and std.ascii.eqlIgnoreCase(name, client_ip_header)) continue;
        var sent = std.http.HeaderIterator.init(socket.head);
        const known = while (sent.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) break true;
        } else false;
        if (!known) try out.writer.print("{s}: {s}\r\n", .{ name, value.string });
    }
    try out.writer.writeAll("\r\n");
    // As much as one request's headers may take.
    if (out.written().len > 16 * 1024) return error.TooLarge;
    socket.head = out.written();
}

/// Whether both may be written into a head as they are.
fn isHeader(name: []const u8, value: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    for (value) |c| if (std.ascii.isControl(c) and c != '\t') return false;
    return true;
}

test "a client's headers join the upgrade's and cannot replace them" {
    var socket: Socket = .{ .stream = undefined, .peer = undefined, .head = undefined, .arena = .init(std.testing.allocator), .check_ms = 0, .ping_ms = 0 };
    defer socket.arena.deinit();
    socket.head = try carried(socket.arena.allocator(), "GET /v1/graphql HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nSec-WebSocket-Key: k\r\nX-Edge-User: 7\r\nIdempotency-Key: once\r\n\r\n");
    try std.testing.expectEqualStrings("POST /v1/graphql HTTP/1.1\r\ncontent-length: 0\r\nHost: a\r\nX-Edge-User: 7\r\n\r\n", socket.head);
    var payload = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"headers":{"Authorization":"Bearer t","x-edge-user":"1","Origin":"https://a","X-Forwarded-For":"9.9.9.9","x-ip":"9.9.9.9"}}
    , .{});
    defer payload.deinit();
    try add(&socket, "X-IP", payload.value);
    try std.testing.expectEqualStrings("POST /v1/graphql HTTP/1.1\r\ncontent-length: 0\r\nHost: a\r\nX-Edge-User: 7\r\nAuthorization: Bearer t\r\n\r\n", socket.head);
    try std.testing.expect(!isHeader("a", "b\r\nx-hasura-role: admin"));
    try std.testing.expect(!isHeader("a: b\r\nc", "d"));
    try std.testing.expect(!isHeader("", "d"));
}
