//! Postgres connection over libpq (see docs/decisions/0016-adopt-libpq.md,
//! which supersedes the native wire-protocol client of ADRs 0001/0002).

const std = @import("std");
const log = std.log.scoped(.pg_wire);
const trace = @import("trace.zig");

const c = @import("libpq");

/// Session settings the generated SQL depends on; see `Connection.connect`.
const pinned_settings = "-c standard_conforming_strings=on";

/// Milliseconds on the system monotonic clock, via libc (this module links
/// libc for libpq already). Zig's clocks are behind `std.Io`, which this
/// module deliberately doesn't hold -- and a monotonic span is the right
/// tool for idle/lifetime measurement anyway (immune to wall-clock jumps).
pub fn monotonicMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    const ns_part: i64 = @intCast(@divTrunc(ts.tv_nsec, 1_000_000));
    return @as(i64, @intCast(ts.tv_sec)) * 1000 + ns_part;
}

/// Text-format query parameter, matching what sql_gen emits (values are
/// always rendered to text; see sql_gen's Value union).
pub const QueryParam = union(enum) {
    null_,
    text: []const u8,
};

pub const FieldDescription = struct {
    name: []const u8,
    type_oid: u32,
};

pub const Error = std.mem.Allocator.Error || error{
    /// Could not establish a connection (unreachable host, refused, bad
    /// credentials, connect timeout, ...).
    ConnectionFailed,
    /// The connection dropped mid-use; its state is unknown and the pool
    /// treats it as poison (see pool.zig's markBrokenUnless).
    ConnectionLost,
    /// A healthy connection reporting a SQL-level failure -- including a
    /// statement timeout or a `cancel` request landing (both SQLSTATE 57014).
    /// libpq resyncs the connection automatically after an error, so it
    /// stays safe to reuse -- the invariant pool.zig's markBrokenUnless and
    /// ADR 0011's ROLLBACK-after-failure path rely on.
    ServerError,
    /// The statement's result exceeded `max_result_bytes`. The connection
    /// stays healthy.
    ResultTooLarge,
    /// More values than PostgreSQL takes in one statement. Nothing was sent.
    TooManyValues,
    /// The request's deadline passed. A statement may still be running, so the
    /// connection must not be reused.
    DeadlineExceeded,
};

pub const Row = struct {
    /// Text-format column values, borrowed from the QueryResult's own arena.
    /// null means SQL NULL.
    columns: []?[]const u8,
};

const large_row = 1024 * 1024;
const keep_large_ms = 10 * std.time.ms_per_s;

pub const QueryResult = struct {
    arena: std.heap.ArenaAllocator,
    fields: []FieldDescription,
    rows: []Row,

    pub fn deinit(self: *QueryResult) void {
        self.arena.deinit();
    }
};

/// A single Postgres connection. Heap-allocated via `connect` so the handle's
/// address is stable for the pool's pointer-based idle list (pool.zig). Not
/// safe for concurrent use (`cancel` being the deliberate exception); one
/// connection serves one request at a time, which the pool enforces by
/// construction.
pub const Connection = struct {
    allocator: std.mem.Allocator,
    pg: *c.PGconn,
    max_result_bytes: usize,
    max_answer_bytes: usize,
    max_result_rows: usize,
    max_written_rows: usize,
    /// When the current borrower must have its answers, on `monotonicMs`.
    /// Null is unbounded, for startup and tooling.
    deadline_ms: ?i64 = null,
    /// Rows the current request may still read. Null gives each call its own.
    row_budget: ?usize = null,
    /// Bytes the current request may still be answered, likewise.
    byte_budget: ?usize = null,
    /// Created once at connect so `cancel` never has to touch live
    /// connection state from another thread.
    cancel_handle: ?*c.PGcancel,
    /// When this connection was dialed; the pool's max-lifetime recycling
    /// reads it (pool.zig). Milliseconds on the `monotonicMs` clock.
    created_ms: i64,
    /// When a large row last came, on `monotonicMs`. libpq keeps a buffer that
    /// holds the largest for as long as the connection lives.
    large_row_ms: ?i64 = null,
    /// An answer was given up on and may still come. Nothing more is sent: it would
    /// be answered with that one, and a COMMIT would keep what was reported lost.
    out_of_step: bool = false,
    kept: KeptStatements = .{},

    pub const Options = struct {
        host: []const u8,
        port: u16,
        user: []const u8,
        password: []const u8 = "",
        /// libpq's password file, read for each new connection while
        /// `password` is empty: a rotated secret needs no restart.
        passfile: ?[]const u8 = null,
        database: []const u8,
        /// Fail `connect` after this many seconds rather than blocking
        /// indefinitely on an unresponsive host (libpq `connect_timeout`).
        connect_timeout_s: u32 = 10,
        /// Server-side cap on any single statement's execution time, set for
        /// the connection's whole lifetime. A statement exceeding it fails
        /// with SQLSTATE 57014 -> `error.ServerError`, and the connection
        /// stays reusable. Null means no cap, and has to be asked for.
        statement_timeout_ms: ?u32 = 30_000,
        /// TLS negotiation policy (libpq `sslmode`). `.prefer` is libpq's
        /// own default: TLS if the server offers it, plaintext otherwise.
        /// Against a network-reachable Postgres use `.verify_full` plus
        /// `ssl_root_cert` -- anything weaker accepts a MITM's certificate.
        ssl_mode: SslMode = .prefer,
        /// Largest result accepted from any one statement, in value bytes. It
        /// bounds the copies made after libpq has the result.
        max_result_bytes: usize = 32 * 1024 * 1024,
        /// Largest answer to one request. PostgreSQL withholds what a generated
        /// statement has over it (`sql_gen.bounded`). At most `max_result_bytes`.
        max_answer_bytes: usize = 32 * 1024 * 1024,
        /// Rows one request may read, nested ones included.
        max_result_rows: usize = 100_000,
        /// Rows one request may write.
        max_written_rows: usize = 100_000,
        /// CA certificate path for verifying the server (libpq
        /// `sslrootcert`). `.verify_ca`/`.verify_full` need it unless
        /// ~/.postgresql/root.crt exists.
        ssl_root_cert: ?[]const u8 = null,

        pub const SslMode = enum {
            disable,
            allow,
            prefer,
            require,
            verify_ca,
            verify_full,

            pub fn parse(value: []const u8) ?SslMode {
                inline for (std.enums.values(SslMode)) |mode| {
                    if (std.mem.eql(u8, value, mode.keyword())) return mode;
                }
                return null;
            }

            /// libpq spells these with hyphens; Zig identifiers can't.
            fn keyword(mode: SslMode) [:0]const u8 {
                return switch (mode) {
                    .disable => "disable",
                    .allow => "allow",
                    .prefer => "prefer",
                    .require => "require",
                    .verify_ca => "verify-ca",
                    .verify_full => "verify-full",
                };
            }
        };
    };

    pub fn connect(allocator: std.mem.Allocator, options: Options) Error!*Connection {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        var keywords: std.ArrayListUnmanaged([*c]const u8) = .empty;
        var values: std.ArrayListUnmanaged([*c]const u8) = .empty;
        // libpq wants NUL-terminated C strings; everything lands in scratch.
        try keywords.append(a, "host");
        try values.append(a, (try a.dupeSentinel(u8, options.host, 0)).ptr);
        try keywords.append(a, "port");
        try values.append(a, (try std.fmt.allocPrintSentinel(a, "{d}", .{options.port}, 0)).ptr);
        try keywords.append(a, "user");
        try values.append(a, (try a.dupeSentinel(u8, options.user, 0)).ptr);
        try keywords.append(a, "password");
        try values.append(a, (try a.dupeSentinel(u8, options.password, 0)).ptr);
        try keywords.append(a, "dbname");
        try values.append(a, (try a.dupeSentinel(u8, options.database, 0)).ptr);
        try keywords.append(a, "connect_timeout");
        try values.append(a, (try std.fmt.allocPrintSentinel(a, "{d}", .{options.connect_timeout_s}, 0)).ptr);
        // The SQL generator escapes the few literals it writes inline (JSON
        // keys such as aggregate aliases) by doubling quotes only, and every
        // result is decoded as UTF-8 JSON. Both are correct only with these
        // two settings, which a role or database default could otherwise
        // change underneath us: pin them for every session.
        try keywords.append(a, "client_encoding");
        try values.append(a, "UTF8");
        try keywords.append(a, "options");
        try values.append(a, if (options.statement_timeout_ms) |ms|
            (try std.fmt.allocPrintSentinel(a, pinned_settings ++ " -c statement_timeout={d}", .{ms}, 0)).ptr
        else
            pinned_settings);
        if (options.passfile) |path| {
            try keywords.append(a, "passfile");
            try values.append(a, (try a.dupeSentinel(u8, path, 0)).ptr);
        }
        try keywords.append(a, "sslmode");
        try values.append(a, options.ssl_mode.keyword().ptr);
        if (options.ssl_root_cert) |path| {
            try keywords.append(a, "sslrootcert");
            try values.append(a, (try a.dupeSentinel(u8, path, 0)).ptr);
        }
        try keywords.append(a, null);
        try values.append(a, null);

        // Null return means libpq itself couldn't allocate; every other
        // failure (auth, unreachable, timeout, ...) comes back as a PGconn
        // in CONNECTION_BAD state.
        const maybe_pg: ?*c.PGconn = c.PQconnectdbParams(keywords.items.ptr, values.items.ptr, 0);
        const pg = maybe_pg orelse return Error.OutOfMemory;
        errdefer c.PQfinish(pg);
        _ = c.PQsetNoticeReceiver(pg, discardNotice, null);

        // Log at warn, not err, throughout this file: every failure here is
        // also reported to the caller as a Zig error, and the caller (not
        // this library) owns deciding how severe it is -- a client's failed
        // INSERT is the client's error, not the process's. Error-level logs
        // also fail `zig build test-integration` outright (the test runner
        // counts them), and several integration tests trigger these paths
        // deliberately.
        if (c.PQstatus(pg) != c.CONNECTION_OK) {
            // libpq's message can name hosts, users and databases.
            log.warn("postgres connection failed trace={s} category={s}", .{ trace.id(), connectionFailure(c.PQerrorMessage(pg)) });
            return Error.ConnectionFailed;
        }
        // A pooler may drop what was pinned above, and PostgreSQL would then read
        // the quotes in generated SQL another way.
        const strings = c.PQparameterStatus(pg, "standard_conforming_strings");
        if (strings == null or !std.mem.eql(u8, std.mem.span(strings), "on")) {
            log.warn("postgres connection refused trace={s} category=standard-conforming-strings-off", .{trace.id()});
            return Error.ConnectionFailed;
        }

        const self = try allocator.create(Connection);
        self.* = .{
            .allocator = allocator,
            .pg = pg,
            .max_result_bytes = options.max_result_bytes,
            .max_answer_bytes = options.max_answer_bytes,
            .max_result_rows = options.max_result_rows,
            .max_written_rows = options.max_written_rows,
            .cancel_handle = c.PQgetCancel(pg),
            .created_ms = monotonicMs(),
        };
        return self;
    }

    pub fn close(self: *Connection) void {
        if (self.cancel_handle) |handle| c.PQfreeCancel(handle);
        c.PQfinish(self.pg);
        self.allocator.destroy(self);
    }

    /// Runs one parameterized query. Text-format params and results only;
    /// sql_gen always emits values as text (see sql_gen's Value union).
    ///
    /// The returned QueryResult owns an arena sized to this one query; the
    /// caller frees it with `QueryResult.deinit`.
    pub fn query(self: *Connection, sql: []const u8, params: []const QueryParam) Error!QueryResult {
        const began = trace.nowUs();
        const sent = try self.send(sql, params);
        defer trace.add(.sql, trace.verbOf(sql), began);
        return self.collectResult(try self.receive(sent));
    }

    /// Has a statement travel with the next one, so that both take one trip to the
    /// server (docs/decisions/0053-a-write-takes-two-trips.md). If it fails, the next
    /// one is not run and fails for its reason.
    ///
    /// Only for a statement whose answer nobody reads and that changes nothing by
    /// itself: it may never be sent where none follows. So never a COMMIT, which is
    /// to be sent when all before it has been answered and checked.
    pub fn ahead(self: *Connection, sql: []const u8, params: []const QueryParam) Error!void {
        if (c.PQenterPipelineMode(self.pg) == 0) return self.transportFailure();
        // Leaves things as they were: libpq refuses it where others wait already.
        errdefer _ = c.PQexitPipelineMode(self.pg);
        if (try self.send(sql, params) == 0) return self.transportFailure();
    }

    /// Hands a statement to libpq. As its own functions do, answers 0 if it cannot be sent.
    fn send(self: *Connection, sql: []const u8, params: []const QueryParam) Error!c_int {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        const sql_z = try tagged(sa, sql);
        const values = try encodeParams(sa, params);
        try self.checkUsable();
        return c.PQsendQueryParams(
            self.pg,
            sql_z.ptr,
            @intCast(params.len),
            null, // param types: let the server infer
            if (params.len == 0) null else values.ptr,
            null, // param lengths: ignored for text-format params
            null, // param formats: all text
            0, // result format: text
        );
    }

    /// Runs statements that take no parameters, as one transaction unless
    /// they say otherwise. For migrations, never for request input.
    pub fn script(self: *Connection, sql: []const u8) Error!void {
        const sql_z = try self.allocator.dupeSentinel(u8, sql, 0);
        defer self.allocator.free(sql_z);
        try self.checkUsable();
        // Several statements in one text cannot travel with others.
        if (self.waiting()) {
            var done = try self.collectResult(try self.receive(1));
            done.deinit();
        }
        const res = try self.receive(c.PQsendQuery(self.pg, sql_z.ptr)) orelse return self.transportFailure();
        defer c.PQclear(res);
        const status = c.PQresultStatus(res);
        if (status != c.PGRES_COMMAND_OK and status != c.PGRES_TUPLES_OK) return self.resultFailure(res);
    }

    /// PostgreSQL's words for the last failure. They can quote row values, so
    /// they are for an operator's own migration, never a request's.
    pub fn lastMessage(self: *Connection) []const u8 {
        return std.mem.trim(u8, std.mem.span(c.PQerrorMessage(self.pg)), " \r\n");
    }

    pub fn inTransaction(self: *Connection) bool {
        return c.PQtransactionStatus(self.pg) == c.PQTRANS_INTRANS;
    }

    /// The clock `deadline_ms` and pool ages are measured on.
    pub fn now() i64 {
        return monotonicMs();
    }

    pub fn expired(self: *const Connection) bool {
        return if (self.deadline_ms) |deadline| monotonicMs() >= deadline else false;
    }

    fn checkUsable(self: *Connection) Error!void {
        if (self.expired()) return Error.DeadlineExceeded;
        if (self.out_of_step) return self.transportFailure();
    }

    /// Whether statements wait to travel with the next one.
    fn waiting(self: *const Connection) bool {
        return c.PQpipelineStatus(self.pg) != c.PQ_PIPELINE_OFF;
    }

    /// Waits for the answer to a statement just sent, never past the deadline,
    /// so a silent network cannot hold the request. Returns the last result, or the
    /// failure of what went `ahead`.
    fn receive(self: *Connection, sent: c_int) Error!?*c.PGresult {
        if (sent == 0) return self.transportFailure();
        errdefer self.out_of_step = true;
        const several = self.waiting();
        if (several and c.PQpipelineSync(self.pg) == 0) return self.transportFailure();
        var last: ?*c.PGresult = null;
        errdefer if (last) |res| c.PQclear(res);
        while (true) {
            // libpq gave the connection up while it read: nothing more will come.
            if (c.PQstatus(self.pg) != c.CONNECTION_OK) return self.transportFailure();
            while (c.PQisBusy(self.pg) != 0) {
                const wait: i32 = if (self.deadline_ms) |deadline| blk: {
                    const left = deadline - monotonicMs();
                    if (left <= 0) return Error.DeadlineExceeded;
                    break :blk @intCast(@min(left, std.math.maxInt(i32)));
                } else -1;
                var fds = [_]std.posix.pollfd{.{ .fd = c.PQsocket(self.pg), .events = std.posix.POLL.IN, .revents = 0 }};
                if ((std.posix.poll(&fds, wait) catch return self.transportFailure()) == 0) continue;
                if (c.PQconsumeInput(self.pg) == 0) return self.transportFailure();
            }
            const next = c.PQgetResult(self.pg) orelse if (several) continue else return last;
            switch (c.PQresultStatus(next)) {
                // Not run, for the failure of one before it.
                c.PGRES_PIPELINE_ABORTED => c.PQclear(next),
                c.PGRES_PIPELINE_SYNC => {
                    c.PQclear(next);
                    return if (c.PQexitPipelineMode(self.pg) == 0) self.transportFailure() else last;
                },
                else => {
                    if (last) |res| c.PQclear(res);
                    last = next;
                },
            }
        }
    }

    /// `query` for a read that is likely to come again: from the second time on
    /// PostgreSQL keeps it parsed and planned. The server's log then names the
    /// statement but not the request, as its text is that of every caller.
    ///
    /// Only for a statement that may safely run twice. One that fails is asked
    /// again as `query` would, in case what was kept no longer fits the schema.
    pub fn queryKept(self: *Connection, sql: []const u8, params: []const QueryParam) Error!QueryResult {
        const kept = &self.kept;
        // Inside a transaction a failure could not be asked again.
        if (!kept.usable or !self.isIdle()) return self.query(sql, params);
        const now_ms = monotonicMs();
        const name = KeptStatements.nameOf(sql);
        const index = kept.find(name) orelse blk: {
            if (!kept.again(name)) return self.query(sql, params);
            const slot = kept.room(now_ms) orelse return self.query(sql, params);
            break :blk if (try self.keep(slot, name, sql, now_ms)) slot else return self.query(sql, params);
        };
        if (now_ms - kept.list[index].?.since_ms >= KeptStatements.keep_ms and !try self.keep(index, name, sql, now_ms))
            return self.query(sql, params);

        const statement: Prepared = .{ .conn = self, .verb = trace.verbOf(sql), .name = name };
        return statement.query(params) catch |err| {
            if (err != error.ServerError or !self.isIdle()) return err;
            const state = trace.sqlstate() orelse return err;
            // Cancelled, out of resources, or rolled back: not the statement.
            for ([_][]const u8{ "40", "53", "57" }) |class| if (std.mem.startsWith(u8, &state, class)) return err;
            // A pooler gave this session another server connection.
            if (std.mem.eql(u8, &state, "26000")) kept.usable = false;
            const answer = try self.query(sql, params);
            kept.list[index].?.since_ms = now_ms - KeptStatements.keep_ms;
            return answer;
        };
    }

    /// `queryKept` for a statement of an open transaction. A failure ends the
    /// transaction, so it is the caller who asks again: all of it, without this,
    /// where `mayBeStale`.
    pub fn queryKeptWithin(self: *Connection, sql: []const u8, params: []const QueryParam) Error!QueryResult {
        const kept = &self.kept;
        if (!kept.usable) return self.query(sql, params);
        const now_ms = monotonicMs();
        const name = KeptStatements.nameOf(sql);
        const index = kept.find(name) orelse blk: {
            if (!kept.again(name)) return self.query(sql, params);
            const slot = kept.room(now_ms) orelse return self.query(sql, params);
            if (!try self.keep(slot, name, sql, now_ms)) return error.ServerError;
            break :blk slot;
        };
        if (now_ms - kept.list[index].?.since_ms >= KeptStatements.keep_ms and !try self.keep(index, name, sql, now_ms))
            return error.ServerError;
        const statement: Prepared = .{ .conn = self, .verb = trace.verbOf(sql), .name = name };
        return statement.query(params) catch |err| {
            if (err != error.ServerError or !mayBeStale()) return err;
            kept.list[index].?.since_ms = now_ms - KeptStatements.keep_ms;
            if (std.mem.eql(u8, &trace.sqlstate().?, "26000")) kept.usable = false;
            return err;
        };
    }

    /// Whether the statement that just failed may have because a kept one no
    /// longer fits the schema, or is not there.
    pub fn mayBeStale() bool {
        const state = trace.sqlstate() orelse return false;
        for ([_][]const u8{ "0A", "22", "26", "42" }) |class| if (std.mem.startsWith(u8, &state, class)) return true;
        return false;
    }

    /// Prepares `sql` into a slot, in place of what it held. False if the server
    /// would not.
    fn keep(self: *Connection, slot: usize, name: KeptStatements.Name, sql: []const u8, now_ms: i64) Error!bool {
        const kept = &self.kept;
        if (kept.list[slot]) |old| {
            var buffer: [64]u8 = undefined;
            const statement = std.fmt.bufPrint(&buffer, "DEALLOCATE \"{s}\"", .{old.name}) catch unreachable;
            kept.list[slot] = null;
            var done = self.query(statement, &.{}) catch |err| {
                if (err != error.ServerError) return err;
                kept.usable = false;
                return false;
            };
            done.deinit();
        }
        const text = try self.allocator.dupeSentinel(u8, sql, 0);
        defer self.allocator.free(text);
        try self.checkUsable();
        const res = try self.receive(c.PQsendPrepare(self.pg, &name, text.ptr, 0, null)) orelse return self.transportFailure();
        defer c.PQclear(res);
        if (c.PQresultStatus(res) != c.PGRES_COMMAND_OK) {
            const err = self.resultFailure(res);
            if (err != error.ServerError) return err;
            // Another session prepared it here: a pooler shares this connection.
            if (std.mem.eql(u8, &(trace.sqlstate() orelse return false), "42P05")) kept.usable = false;
            return false;
        }
        kept.list[slot] = .{ .name = name, .since_ms = now_ms };
        return true;
    }

    /// Parses `sql` as this connection's *unnamed* server-side prepared
    /// statement and returns a handle for executing it repeatedly with
    /// different parameter bindings -- exactly NDC variable batching's shape
    /// (render once, execute N times; see executor.runWithVariables). The
    /// unnamed statement slot is overwritten by the next `prepare` or `query`
    /// call on this connection, so the handle is only valid until then --
    /// a documented contract, chosen over named statements because it needs
    /// no cache keying, no DEALLOCATE cleanup, and no invalidation policy.
    pub fn prepare(self: *Connection, sql: []const u8) Error!Prepared {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const sql_z = try tagged(scratch.allocator(), sql);

        try self.checkUsable();
        const maybe_res = try self.receive(c.PQsendPrepare(self.pg, "", sql_z.ptr, 0, null));
        const res = maybe_res orelse return self.transportFailure();
        defer c.PQclear(res);
        if (c.PQresultStatus(res) != c.PGRES_COMMAND_OK) return self.resultFailure(res);
        return .{ .conn = self, .verb = trace.verbOf(sql) };
    }

    /// The types PostgreSQL gives the parameters of `sql`, as a cast names them.
    /// Allocated in `arena`.
    pub fn parameterTypes(self: *Connection, arena: std.mem.Allocator, sql: []const u8) Error![]const []const u8 {
        _ = try self.prepare(sql);
        const oids = blk: {
            const res = try self.receive(c.PQsendDescribePrepared(self.pg, "")) orelse return self.transportFailure();
            defer c.PQclear(res);
            if (c.PQresultStatus(res) != c.PGRES_COMMAND_OK) return self.resultFailure(res);
            var list: std.ArrayListUnmanaged(u8) = .empty;
            for (0..@intCast(c.PQnparams(res))) |index| try list.print(arena, "{s}{d}", .{ if (index == 0) "{" else ",", c.PQparamtype(res, @intCast(index)) });
            if (list.items.len == 0) return &.{};
            try list.append(arena, '}');
            break :blk list.items;
        };
        // Without -1 `bpchar` would be named "character", which cuts to one.
        var named = try self.query("SELECT pg_catalog.format_type(t, -1) FROM pg_catalog.unnest($1::pg_catalog.oid[]) WITH ORDINALITY AS u(t, n) ORDER BY n", &.{.{ .text = oids }});
        defer named.deinit();
        const types = try arena.alloc([]const u8, named.rows.len);
        for (named.rows, types) |row, *name| name.* = try arena.dupe(u8, row.columns[0].?);
        return types;
    }

    pub const Prepared = struct {
        conn: *Connection,
        verb: trace.Verb,
        name: KeptStatements.Name = @splat(0),

        /// Executes the prepared statement with these parameter bindings.
        /// Same result contract as `Connection.query`.
        pub fn query(self: Prepared, params: []const QueryParam) Error!QueryResult {
            var scratch = std.heap.ArenaAllocator.init(self.conn.allocator);
            defer scratch.deinit();
            const sa = scratch.allocator();

            const values = try encodeParams(sa, params);
            try self.conn.checkUsable();
            const began = trace.nowUs();
            defer trace.add(.sql, self.verb, began);
            return self.conn.collectResult(try self.conn.receive(c.PQsendQueryPrepared(
                self.conn.pg,
                &self.name,
                @intCast(params.len),
                if (params.len == 0) null else values.ptr,
                null,
                null,
                0,
            )));
        }
    };

    /// Healthy and outside any transaction: the only state safe to share.
    pub fn isIdle(self: *Connection) bool {
        return c.PQstatus(self.pg) == c.CONNECTION_OK and c.PQtransactionStatus(self.pg) == c.PQTRANS_IDLE;
    }

    /// Holds a buffer for large rows that none has used for a while. Not at
    /// once: signing in again takes as long as reading a megabyte.
    pub fn swollen(self: *const Connection, now_ms: i64) bool {
        return now_ms - (self.large_row_ms orelse return false) > keep_large_ms;
    }

    /// True where an idle connection has been closed from the other end, as
    /// after a restart. Looks at what has arrived; sends nothing.
    pub fn dropped(self: *Connection) bool {
        var fds = [_]std.posix.pollfd{.{ .fd = c.PQsocket(self.pg), .events = std.posix.POLL.IN, .revents = 0 }};
        // A last message, then the end of the stream.
        for (0..4) |_| {
            if ((std.posix.poll(&fds, 0) catch return true) == 0) break;
            if (c.PQconsumeInput(self.pg) == 0) return true;
        }
        return c.PQstatus(self.pg) != c.CONNECTION_OK;
    }

    /// Cheap liveness probe for the pool's validate-on-acquire (pool.zig):
    /// an empty-query round trip, the smallest thing that actually exercises
    /// the socket (PQstatus alone only reflects already-observed failures).
    pub fn ping(self: *Connection) bool {
        if (c.PQstatus(self.pg) != c.CONNECTION_OK) return false;
        const maybe_res = self.receive(c.PQsendQuery(self.pg, "")) catch return false;
        const res = maybe_res orelse return false;
        defer c.PQclear(res);
        return c.PQresultStatus(res) == c.PGRES_EMPTY_QUERY;
    }

    /// Asks the server to abort whatever this connection is currently
    /// executing. Deliberately safe to call from another thread while
    /// `query` blocks -- that is its whole purpose (the PGcancel handle is
    /// created at connect and immutable; libpq documents PQcancel as
    /// thread-safe). The in-flight call then fails as SQLSTATE 57014 ->
    /// `error.ServerError`; the connection itself stays healthy and
    /// reusable. Best-effort: a cancel that arrives after the statement
    /// finished does nothing, which is inherent to cancellation.
    pub fn cancel(self: *Connection) void {
        const handle = self.cancel_handle orelse return;
        var err_buf: [256]u8 = undefined;
        if (c.PQcancel(handle, &err_buf, err_buf.len) == 0) {
            log.warn("postgres cancel request failed trace={s}", .{trace.id()});
        }
    }

    /// Begins a transaction, once a statement follows. Multi-operation NDC
    /// mutation requests run inside one all-or-nothing transaction -- see
    /// docs/decisions/0011-mutation-transactions.md.
    pub fn begin(self: *Connection) Error!void {
        return self.ahead("BEGIN", &.{});
    }

    pub fn commit(self: *Connection) Error!void {
        var result = try self.query("COMMIT", &.{});
        result.deinit();
    }

    /// Safe to call even when the connection is already in aborted-transaction
    /// state (the common case: this follows a failed operation) -- ROLLBACK is
    /// valid there and is exactly how the aborted state is cleared.
    pub fn rollback(self: *Connection) Error!void {
        var result = try self.query("ROLLBACK", &.{});
        result.deinit();
    }

    /// Owns the PGresult (clears it on every path) and turns it into either
    /// an arena-backed QueryResult or the right Error. Shared by `query` and
    /// `Prepared.query` so the two can never diverge.
    fn collectResult(self: *Connection, maybe_res: ?*c.PGresult) Error!QueryResult {
        const res = maybe_res orelse return self.transportFailure();
        defer c.PQclear(res);

        const status = c.PQresultStatus(res);
        if (status != c.PGRES_TUPLES_OK and status != c.PGRES_COMMAND_OK) {
            return self.resultFailure(res);
        }

        var result = QueryResult{
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .fields = &.{},
            .rows = &.{},
        };
        errdefer result.arena.deinit();
        const a = result.arena.allocator();

        // PGRES_COMMAND_OK (DDL/DML with no RETURNING) reports zero fields
        // and zero tuples, which falls out of these loops naturally.
        const field_count: usize = @intCast(c.PQnfields(res));
        const fields = try a.alloc(FieldDescription, field_count);
        for (fields, 0..) |*field, i| {
            field.* = .{
                .name = try a.dupe(u8, std.mem.span(c.PQfname(res, @intCast(i)))),
                .type_oid = @intCast(c.PQftype(res, @intCast(i))),
            };
        }
        result.fields = fields;

        const row_count: usize = @intCast(c.PQntuples(res));
        var bytes: usize = 0;
        for (0..row_count) |r| {
            var row_bytes: usize = 0;
            for (0..field_count) |col| {
                const length: usize = @intCast(c.PQgetlength(res, @intCast(r), @intCast(col)));
                row_bytes += length;
                bytes += length;
            }
            if (row_bytes > large_row) self.large_row_ms = monotonicMs();
        }
        if (bytes > self.max_result_bytes) return Error.ResultTooLarge;
        const rows = try a.alloc(Row, row_count);
        for (rows, 0..) |*row, r| {
            const columns = try a.alloc(?[]const u8, field_count);
            for (columns, 0..) |*column, col| {
                if (c.PQgetisnull(res, @intCast(r), @intCast(col)) == 1) {
                    column.* = null;
                } else {
                    const len: usize = @intCast(c.PQgetlength(res, @intCast(r), @intCast(col)));
                    column.* = try a.dupe(u8, c.PQgetvalue(res, @intCast(r), @intCast(col))[0..len]);
                }
            }
            row.* = .{ .columns = columns };
        }
        result.rows = rows;

        return result;
    }

    /// Classifies a failed PGresult: a dropped connection also surfaces as a
    /// failed result, so only a failure on a still-healthy connection is a
    /// SQL-level error. Does not clear `res` (the caller's defer does).
    fn resultFailure(self: *Connection, res: *c.PGresult) Error {
        if (c.PQstatus(self.pg) != c.CONNECTION_OK) return self.transportFailure();
        const state = errorField(res, c.PG_DIAG_SQLSTATE);
        const message = errorField(res, c.PG_DIAG_MESSAGE_PRIMARY);
        trace.databaseFailed(state, if (tellable(.{
            .state = state,
            .message = message,
            .context = errorField(res, c.PG_DIAG_CONTEXT),
            .raised_by = errorField(res, c.PG_DIAG_SOURCE_FUNCTION),
        })) message else "");
        // Never the message or detail: they quote row values.
        log.warn("postgres error trace={s} sqlstate={s}", .{ trace.id(), if (state.len == 0) "-----" else state });
        return Error.ServerError;
    }

    fn transportFailure(_: *Connection) Error {
        log.warn("postgres connection lost trace={s}", .{trace.id()});
        return Error.ConnectionLost;
    }
};

fn errorField(res: *c.PGresult, field: c_int) []const u8 {
    return std.mem.span(@as(?[*:0]const u8, @ptrCast(c.PQresultErrorField(res, field))) orelse return "");
}

const Diagnosis = struct { state: []const u8, message: []const u8, context: []const u8 = "", raised_by: []const u8 = "" };

/// Whether a message holds no value of a row, which the caller may not be allowed to
/// see. What this does not recognize, a message in another language for one, it does
/// not tell.
fn tellable(of: Diagnosis) bool {
    // A constraint: names of tables, columns and constraints. The values are in the detail.
    if (std.mem.startsWith(u8, of.state, "23")) return true;
    if (!std.mem.startsWith(u8, of.state, "22")) return std.mem.eql(u8, of.state, "21000") and holdsNoValue(of.message);
    // A value given with the statement could not be read, and is what the message quotes.
    if (std.mem.indexOf(u8, of.context, "portal parameter $") != null) return true;
    // The application's own words to its callers, as `RAISE ... USING ERRCODE = '22000'` is under v2.
    if (std.mem.eql(u8, of.raised_by, "exec_stmt_raise")) return true;
    // Too long for its type, of which it gives the length.
    return std.mem.eql(u8, of.state, "22001") or holdsNoValue(of.message);
}

/// PostgreSQL puts text that varies in quotation marks, and the rest are numbers.
fn holdsNoValue(message: []const u8) bool {
    for (message) |byte| switch (byte) {
        '0'...'9', '"', '\'', '`', 0x80...0xff => return false,
        else => {},
    };
    return true;
}

test "a message is told only where it holds no value of a row" {
    const parameter = "unnamed portal parameter $1 = '...'";
    const Case = struct { bool, Diagnosis };
    for ([_]Case{
        .{ true, .{ .state = "23505", .message = "duplicate key value violates unique constraint \"account_email_key\"" } },
        .{ true, .{ .state = "22P02", .message = "invalid input syntax for type uuid: \"zz\"", .context = parameter } },
        .{ true, .{ .state = "22P02", .message = "invalid input syntax for type json", .context = "JSON data, line 1: {a\n" ++ parameter } },
        .{ false, .{ .state = "22P02", .message = "invalid input syntax for type integer: \"secret\"" } },
        .{ false, .{ .state = "22P02", .message = "invalid input syntax for type integer: \"secret\"", .context = "PL/pgSQL function f(text) line 1 at RETURN" } },
        // What a server that logs parameters adds to any failure.
        .{ false, .{ .state = "22P02", .message = "invalid input syntax for type integer: \"secret\"", .context = "unnamed portal with parameters: $1 = 'a'" } },
        .{ true, .{ .state = "22000", .message = "room 7 is \"taken\"", .raised_by = "exec_stmt_raise" } },
        .{ false, .{ .state = "P0001", .message = "room 7 is taken", .raised_by = "exec_stmt_raise" } },
        .{ true, .{ .state = "22003", .message = "smallint out of range" } },
        .{ true, .{ .state = "22001", .message = "value too long for type character varying(20)" } },
        .{ true, .{ .state = "21000", .message = "ON CONFLICT DO UPDATE command cannot affect row a second time" } },
        .{ false, .{ .state = "22P02", .message = "ung\u{fc}ltige Eingabesyntax f\u{fc}r Typ integer: \u{201e}geheim\u{201c}" } },
        .{ false, .{ .state = "42P01", .message = "relation does not exist" } },
        .{ false, .{ .state = "XX000", .message = "something of an extension" } },
    }) |case| try std.testing.expectEqual(case[0], tellable(case[1]));
}

/// Of the library this process loaded, as `PQlibVersion` numbers it.
pub fn libpqVersion() u32 {
    return @intCast(c.PQlibVersion());
}

/// The statements a connection has PostgreSQL keep.
const KeptStatements = struct {
    /// Prepared again after this long. PostgreSQL plans anew when a table
    /// changes, but holds on to the types its parameters had.
    const keep_ms = 60 * std.time.ms_per_s;
    /// A digest of the text. Sessions that a pooler puts on one server
    /// connection see each other's statements: one name is then one statement.
    const Name = [32:0]u8;
    const Kept = struct { name: Name, since_ms: i64 };

    /// Each costs the server a plan's memory. Beyond them a statement runs as `query`.
    list: [64]?Kept = @splat(null),
    /// What came lately, so that one which comes once is not kept.
    seen: [256]Name = @splat(@splat(0)),
    next_seen: u8 = 0,
    usable: bool = true,

    fn nameOf(sql: []const u8) Name {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(sql, &digest, .{});
        var name: Name = @splat(0);
        @memcpy(name[0..32], &std.fmt.bytesToHex(digest[0..16].*, .lower));
        return name;
    }

    fn find(self: *const KeptStatements, name: Name) ?usize {
        for (self.list, 0..) |entry, index| {
            const kept = entry orelse continue;
            if (std.mem.eql(u8, &kept.name, &name)) return index;
        }
        return null;
    }

    /// Whether a statement came lately, and that it has now.
    fn again(self: *KeptStatements, name: Name) bool {
        for (&self.seen) |*other| if (std.mem.eql(u8, other, &name)) return true;
        self.seen[self.next_seen] = name;
        self.next_seen +%= 1;
        return false;
    }

    /// An empty slot, or one whose statement is due to be prepared again.
    fn room(self: *const KeptStatements, now_ms: i64) ?usize {
        var due: ?usize = null;
        for (self.list, 0..) |entry, index| {
            const kept = entry orelse return index;
            if (now_ms - kept.since_ms >= keep_ms) due = index;
        }
        return due;
    }
};

/// The statement as PostgreSQL logs it, naming the request that sent it. The
/// id is 32 hex digits, so it cannot end the comment. It goes last, leaving
/// the statement's start as written.
fn tagged(scratch: std.mem.Allocator, sql: []const u8) std.mem.Allocator.Error![:0]const u8 {
    if (std.mem.eql(u8, trace.id(), "-")) return scratch.dupeSentinel(u8, sql, 0);
    return std.fmt.allocPrintSentinel(scratch, "{s} /*trace_id='{s}'*/", .{ sql, trace.id() }, 0);
}

/// The protocol counts them in 16 bits.
pub const max_values = std.math.maxInt(u16);

/// What PostgreSQL answers to a zero byte in text, which it cannot hold.
const zero_byte = .{ "22021", "invalid byte sequence for encoding \"UTF8\": 0x00" };

/// libpq wants each text param as a NUL-terminated C string, which
/// []const u8 slices don't carry; everything lands in `scratch`.
fn encodeParams(scratch: std.mem.Allocator, params: []const QueryParam) error{ OutOfMemory, TooManyValues, ServerError }![]const [*c]const u8 {
    if (params.len > max_values) return error.TooManyValues;
    const values = try scratch.alloc([*c]const u8, params.len);
    for (params, 0..) |param, i| {
        values[i] = switch (param) {
            .null_ => null,
            .text => |text| blk: {
                // libpq would send what comes before it, and nobody would know.
                if (std.mem.indexOfScalar(u8, text, 0) != null) {
                    @call(.auto, trace.databaseFailed, zero_byte);
                    return error.ServerError;
                }
                break :blk (try scratch.dupeSentinel(u8, text, 0)).ptr;
            },
        };
    }
    return values;
}

/// A fixed vocabulary for connection failures, safe to log.
fn connectionFailure(message: [*c]const u8) []const u8 {
    const text = if (message == null) "" else std.mem.span(@as([*:0]const u8, @ptrCast(message)));
    for ([_][2][]const u8{
        .{ "password authentication", "authentication" },
        .{ "no password supplied", "authentication" },
        .{ "certificate", "tls" },
        .{ "SSL", "tls" },
        .{ "timeout expired", "timeout" },
        .{ "startup parameter", "pooler-refuses-a-setting" },
        .{ "does not exist", "missing-database-or-role" },
    }) |known| if (std.mem.indexOf(u8, text, known[0]) != null) return known[1];
    return "unreachable";
}

/// libpq's default receiver prints notices, which can quote row values.
fn discardNotice(_: ?*anyopaque, _: ?*const c.PGresult) callconv(.c) void {}
