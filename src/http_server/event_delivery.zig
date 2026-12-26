//! The worker that posts each recorded event to its declared URL. No database
//! transaction is held while a receiver works.

const std = @import("std");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;
const store = engine.event_store;
const handler_call = @import("handler_call.zig");
const outbound = @import("http_client");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const statement_ms = 5_000;
/// How many events one instance has in flight, and one trigger of them, so a
/// slow receiver leaves room for the rest.
const max_in_flight = 64;
const max_per_trigger = 8;
/// The wait after a pass that found nothing, and after one that found some.
const poll_ms = 500;
const busy_ms = 10;
/// How often lapsed leases are looked for.
const sweep_ms = 1_000;
/// Events of one trigger removed in one statement.
const cleanup_batch = 1_000;
const grace_ms = 10_000;
/// A lease outlasts the call's timeout by this.
const lease_margin = 10;
/// Attempts a receiver asking to be called later may have, and its longest wait.
const max_asked_attempts = 100;
const max_asked_delay = 86_400;
/// What is kept of an answer.
const max_logged = 4096;

pub const Worker = struct {
    allocator: Allocator,
    pool: *pg_gql.pg_wire.Pool,
    revisions: *engine.revision.Active,
    environment: handler_call.Environment,
    /// Whose events, as `store.Served` has it, and the placement given here.
    tenant: ?[]const u8 = null,
    epoch: u64 = 0,
    stopping: *const std.atomic.Value(bool),
    in_flight: std.atomic.Value(u32) = .init(0),
    failures: u32 = 0,
    /// Where the next pass starts.
    turn: usize = 0,
    swept: i64 = 0,
    /// How often events past their retention are removed.
    cleanup_ms: i64,
    cleaned: i64 = 0,
    /// What each trigger has in flight, by name. Only `poll` adds to the map.
    busy: std.StringHashMapUnmanaged(*std.atomic.Value(u32)) = .empty,

    pub fn run(self: *Worker, io: std.Io) void {
        var group: std.Io.Group = .init;
        defer self.forget();
        while (!self.stopping.load(.acquire)) {
            var claimed: usize = 0;
            if (self.poll(io, &group)) |found| {
                claimed = found;
                self.failures = 0;
            } else |err| {
                if (self.failures % (60_000 / poll_ms) == 0) std.log.warn("events not delivered: {t}", .{err});
                self.failures +%= 1;
            }
            self.clean(io) catch |err| std.log.warn("old events not removed: {t}", .{err});
            io.sleep(.fromMilliseconds(if (claimed == 0) poll_ms else busy_ms), .awake) catch break;
        }
        var waited: u32 = 0;
        while (self.in_flight.load(.acquire) != 0 and waited < grace_ms) : (waited += 50)
            io.sleep(.fromMilliseconds(50), .awake) catch break;
        // What is still out keeps its lease, and is sent again when it lapses.
        group.cancel(io);
    }

    fn forget(self: *Worker) void {
        var entries = self.busy.iterator();
        while (entries.next()) |entry| {
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.busy.deinit(self.allocator);
    }

    fn counter(self: *Worker, trigger: []const u8) !*std.atomic.Value(u32) {
        if (self.busy.get(trigger)) |found| return found;
        const name = try self.allocator.dupe(u8, trigger);
        errdefer self.allocator.free(name);
        const made = try self.allocator.create(std.atomic.Value(u32));
        errdefer self.allocator.destroy(made);
        made.* = .init(0);
        try self.busy.put(self.allocator, name, made);
        return made;
    }

    /// Removes delivered and failed events past their trigger's retention.
    fn clean(self: *Worker, io: std.Io) !void {
        const now = pg_gql.pg_wire.monotonicMs();
        if (now - self.cleaned < self.cleanup_ms) return;
        self.cleaned = now;
        const generation = self.revisions.pin(io);
        defer self.revisions.unpin(io, generation);
        for (generation.project.subscriptions) |*subscription| {
            const declared = &subscription.declared;
            const hours = declared.retention_hours orelse continue;
            var scratch: std.heap.ArenaAllocator = .init(self.allocator);
            defer scratch.deinit();
            var lease = try self.pool.acquire(io);
            defer lease.release(io);
            lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
            const removed = try store.prune(scratch.allocator(), lease.conn, .{
                .schemas = "[]",
                .tenant = self.tenant,
                .epoch = self.epoch,
            }, .{
                .older_than_seconds = @as(u64, hours) * 3600,
                .statuses = "[\"delivered\",\"error\"]",
                .trigger = declared.name,
                .limit = cleanup_batch,
            });
            // More than a batch is waiting: come straight back.
            if (removed == cleanup_batch) self.cleaned = 0;
        }
    }

    /// How many events it took.
    fn poll(self: *Worker, io: std.Io, group: *std.Io.Group) !usize {
        const generation = self.revisions.pin(io);
        defer self.revisions.unpin(io, generation);
        const subscriptions = generation.project.subscriptions;
        if (subscriptions.len == 0) return 0;
        self.turn +%= 1;
        var taken: usize = 0;
        const now = pg_gql.pg_wire.monotonicMs();
        const sweep = now - self.swept >= sweep_ms;
        if (sweep) self.swept = now;
        for (0..subscriptions.len) |at| {
            const subscription = &subscriptions[(at + self.turn) % subscriptions.len];
            const declared = &subscription.declared;
            if (declared.url == null) continue;
            var scratch: std.heap.ArenaAllocator = .init(self.allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            const source: store.Source = .{ .trigger = declared.name, .table = subscription.table, .relation = subscription.relation };
            var lease = try self.pool.acquire(io);
            defer lease.release(io);
            lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
            const holder: store.Served = .{ .schemas = "[]", .tenant = self.tenant, .epoch = self.epoch };
            if (sweep) try store.recover(a, lease.conn, source, holder);
            const mine = try self.counter(declared.name);
            const room = @min(max_in_flight - self.in_flight.load(.acquire), max_per_trigger -| mine.load(.acquire));
            if (room == 0) continue;
            const claimed = try store.claim(a, lease.conn, source, holder, declared.timeout_seconds + lease_margin, room);
            taken += claimed.len;
            for (claimed) |event| {
                const job = Job.create(self.allocator, subscription.*, event, mine) catch |err| {
                    try store.unclaim(lease.conn, event.id, event.lease);
                    return err;
                };
                _ = self.in_flight.fetchAdd(1, .acq_rel);
                _ = mine.fetchAdd(1, .acq_rel);
                group.concurrent(io, deliver, .{ self, io, job }) catch |err| {
                    _ = self.in_flight.fetchSub(1, .acq_rel);
                    _ = mine.fetchSub(1, .acq_rel);
                    job.destroy();
                    try store.unclaim(lease.conn, event.id, event.lease);
                    return err;
                };
            }
        }
        return taken;
    }

    fn deliver(self: *Worker, io: std.Io, job: *Job) std.Io.Cancelable!void {
        defer {
            _ = job.counted.fetchSub(1, .acq_rel);
            job.destroy();
            _ = self.in_flight.fetchSub(1, .acq_rel);
        }
        self.attempt(io, job) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            std.log.warn("event {s} of {s} not recorded: {t}", .{ job.event.id, job.trigger, err });
        };
    }

    /// Posts one event and records how it went.
    fn attempt(self: *Worker, io: std.Io, job: *Job) !void {
        const a = job.arena.allocator();
        const declared = blk: {
            const generation = self.revisions.pin(io);
            defer self.revisions.unpin(io, generation);
            const current = for (generation.project.subscriptions) |*subscription| {
                if (std.mem.eql(u8, subscription.declared.name, job.trigger)) break subscription.declared;
            } else null;
            // Withdrawn since it was claimed: it waits for whoever declares it.
            if (current == null or current.?.url == null) break :blk null;
            const json = try std.json.Stringify.valueAlloc(a, current.?, .{});
            break :blk try std.json.parseFromSliceLeaky(pg_gql.schema.metadata.EventTrigger, a, json, .{ .allocate = .alloc_always });
        } orelse {
            var lease = try self.pool.acquire(io);
            defer lease.release(io);
            return store.unclaim(lease.conn, job.event.id, job.event.lease);
        };
        // Why there was no answer: an error's name, which holds nothing secret.
        var why: []const u8 = "";
        const answer: ?outbound.Answer = self.post(io, a, job, &declared) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => |e| blk: {
                std.log.warn("event {s} of {s} not delivered: {t}", .{ job.event.id, job.trigger, e });
                why = @errorName(e);
                break :blk null;
            },
        };
        var record: store.Attempt = .{
            .http_status = if (answer) |value| @backingInt(value.status) else null,
            .response = if (answer) |value| try kept(a, value.body) else why,
            .status = .@"error",
            .url = declared.url.?,
        };
        const attempts = job.event.tries + 1;
        if (answer != null and record.http_status.? >= 200 and record.http_status.? < 300) {
            record.status = .delivered;
        } else {
            const asked = if (answer) |value| value.retry_after else null;
            // As v2, a receiver that says when to come back is not held to the
            // declared attempts; unlike v2, it is not followed for ever.
            const allowed = if (asked != null) @max(declared.retries + 1, max_asked_attempts) else declared.retries + 1;
            if (attempts < allowed) {
                record.status = .pending;
                record.delay = if (asked) |seconds| @min(seconds, max_asked_delay) else declared.retry_interval_seconds;
            }
        }
        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
        try store.finish(a, lease.conn, job.event.id, job.event.lease, record);
    }

    fn post(self: *Worker, io: std.Io, a: Allocator, job: *const Job, declared: *const pg_gql.schema.metadata.EventTrigger) !outbound.Answer {
        const body = try payload(a, job, declared);
        const environment: handler_call.Environment = .{ .variables = self.environment.variables, .tenant = job.event.tenant orelse "" };
        const sent = try handler_call.headers(a, environment, declared.headers, &.{
            .{ .name = "user-agent", .value = "pg-gql" },
            .{ .name = "idempotency-key", .value = job.event.id },
        }) orelse return error.MissingHookSecret;
        var request: engine.transform.Request = .{ .method = .POST, .url = declared.url.?, .headers = sent, .body = body };
        if (declared.request_transform) |template| request = try engine.transform.apply(a, template, declared.url.?, sent, body);
        return outbound.fetch(io, a, .{
            .url = request.url,
            .method = request.method,
            .headers = request.headers,
            .payload = request.body,
            .deadline_seconds = declared.timeout_seconds,
        });
    }
};

/// The body v2 posts.
fn payload(a: Allocator, job: *const Job, declared: *const pg_gql.schema.metadata.EventTrigger) ![]const u8 {
    const event = job.event;
    const parsed = struct {
        fn of(arena: Allocator, json: ?[]const u8) !Value {
            return if (json) |text| try std.json.parseFromSliceLeaky(Value, arena, text, .{ .parse_numbers = false }) else .null;
        }
    };
    return std.json.Stringify.valueAlloc(a, .{
        .created_at = event.created_at,
        .delivery_info = .{ .current_retry = event.tries, .max_retries = declared.retries },
        .event = .{
            .data = .{ .old = try parsed.of(a, event.old), .new = try parsed.of(a, event.new) },
            .op = event.op,
            .session_variables = try parsed.of(a, event.session),
            .trace_context = null,
        },
        .id = event.id,
        .table = .{ .name = job.table, .schema = event.schema },
        .trigger = .{ .name = job.trigger },
    }, .{});
}

/// The start of an answer, as text a database will keep.
fn kept(a: Allocator, body: []const u8) ![]const u8 {
    var end = @min(body.len, max_logged);
    while (end != 0 and end < body.len and body[end] & 0xc0 == 0x80) end -= 1;
    const start = body[0..end];
    if (std.unicode.utf8ValidateSlice(start) and std.mem.indexOfScalar(u8, start, 0) == null) return a.dupe(u8, start);
    return std.fmt.allocPrint(a, "{d} bytes that are not text", .{body.len});
}

/// One claimed event, owned until it is recorded.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    trigger: []const u8,
    table: []const u8,
    event: store.Claimed,
    counted: *std.atomic.Value(u32),

    fn create(gpa: Allocator, subscription: engine.events.Published, event: store.Claimed, counted: *std.atomic.Value(u32)) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.arena = .init(gpa);
        errdefer job.arena.deinit();
        job.counted = counted;
        const a = job.arena.allocator();
        job.trigger = try a.dupe(u8, subscription.declared.name);
        job.table = try a.dupe(u8, subscription.table);
        job.event = .{
            .id = try a.dupe(u8, event.id),
            .lease = try a.dupe(u8, event.lease),
            .tries = event.tries,
            .schema = try a.dupe(u8, event.schema),
            .created_at = try a.dupe(u8, event.created_at),
            .op = try a.dupe(u8, event.op),
            .old = if (event.old) |value| try a.dupe(u8, value) else null,
            .new = if (event.new) |value| try a.dupe(u8, value) else null,
            .session = if (event.session) |value| try a.dupe(u8, value) else null,
            .tenant = if (event.tenant) |value| try a.dupe(u8, value) else null,
        };
        return job;
    }

    fn destroy(self: *Job) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }
};
