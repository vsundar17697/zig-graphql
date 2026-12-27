//! Asynchronous actions: what a request stores and reads back, and the worker
//! that delivers each stored call to its handler.

const std = @import("std");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;
const store = engine.action_store;
const handler_call = @import("handler_call.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// A request's own store statements.
const statement_ms = 5_000;
/// How many calls one instance has in flight.
const max_in_flight = 8;
const poll_ms = 500;
/// How long a stop waits for the calls in flight.
const grace_ms = 10_000;
/// A lease outlasts the call's timeout by this.
const lease_margin = 10;

/// What a call ends in when nobody can say whether the handler acted.
const unknown_outcome = "{\"code\":\"unexpected\",\"error\":\"delivery outcome unknown\",\"path\":\"$\"}";

/// Whose calls this instance serves, as its writes are fenced.
fn holding(model: *const pg_gql.schema.SchemaModel) store.Holder {
    const fence = model.fence orelse return .{};
    return .{ .scope = fence.scope, .tenant = fence.tenant, .epoch = fence.epoch };
}

/// Who may read a call back: the operator, or the same role and session.
fn owner(a: Allocator, session: ?engine.Session) !?store.Owner {
    const bound = session orelse return null;
    if (std.mem.eql(u8, bound.role.name, "admin")) return null;
    return .{ .role = bound.role.name, .session = try sessionText(a, session) };
}

fn sessionText(a: Allocator, session: ?engine.Session) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, try handler_call.sessionVariables(a, session), .{});
}

/// Stores one call of `declared`, and answers its ID.
pub fn submit(
    a: Allocator,
    io: std.Io,
    pool: *pg_gql.pg_wire.Pool,
    model: *const pg_gql.schema.SchemaModel,
    /// The caller's; empty without tenants.
    tenant: []const u8,
    session: ?engine.Session,
    declared: *const engine.actions.Action,
    field: pg_gql.graphql_parser.Field,
) ![]const u8 {
    var forwarded: ?[]const u8 = null;
    if (declared.declared.forward_client_headers) {
        var kept: std.json.ObjectMap = .empty;
        for (try handler_call.clientHeaders(a)) |header| try kept.put(a, header.name, .{ .string = header.value });
        forwarded = try std.json.Stringify.valueAlloc(a, Value{ .object = kept }, .{});
    }
    const call: store.Submitted = .{
        .action = declared.declared.name,
        .tenant = tenant,
        .role = if (session) |bound| bound.role.name else "admin",
        .session = try sessionText(a, session),
        .payload = try handler_call.payload(a, session, declared, field, null),
        .headers = forwarded,
    };
    var lease = try pool.acquire(io);
    defer lease.release(io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
    return store.submit(a, lease.conn, holding(model), call);
}

/// The call the field asks for, or null where the caller has none of that ID.
pub fn read(
    a: Allocator,
    io: std.Io,
    pool: *pg_gql.pg_wire.Pool,
    tenant: []const u8,
    session: ?engine.Session,
    declared: *const engine.actions.Action,
    field: pg_gql.graphql_parser.Field,
    types: *const pg_gql.graphql_schema.TypeSystem,
    tables: handler_call.Tables,
    deadline: i64,
) !engine.actions.Judged {
    const id = field.arguments[0].value.string;
    const found = blk: {
        var lease = try pool.acquire(io);
        defer lease.release(io);
        lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
        break :blk try store.find(a, lease.conn, holding(tables.model), tenant, declared.declared.name, id, try owner(a, session)) orelse return .{ .value = .null };
    };
    const output = if (found.output) |json| try std.json.parseFromSliceLeaky(Value, a, json, .{}) else null;
    var judged = try engine.actions.result(a, types, declared, field.selection_set, .{
        .id = found.id,
        .created_at = found.created_at,
        .output = output,
        .errors = if (found.errors) |json| try std.json.parseFromSliceLeaky(Value, a, json, .{}) else null,
    });
    const answered = output orelse return judged;
    switch (judged) {
        .invalid => {},
        .value => |*shaped| for (field.selection_set) |child| {
            if (!std.mem.eql(u8, child.name, "output")) continue;
            const into = shaped.object.getPtr(child.responseKey()).?;
            try handler_call.join(a, io, tables, session, declared, child.selection_set, answered, into, deadline);
        },
    }
    return judged;
}

pub const Worker = struct {
    allocator: Allocator,
    pool: *pg_gql.pg_wire.Pool,
    revisions: *engine.revision.Active,
    environment: handler_call.Environment,
    stopping: *const std.atomic.Value(bool),
    in_flight: std.atomic.Value(u32) = .init(0),
    failures: u32 = 0,

    pub fn run(self: *Worker, io: std.Io) void {
        var group: std.Io.Group = .init;
        while (!self.stopping.load(.acquire)) {
            if (self.poll(io, &group)) {
                self.failures = 0;
            } else |err| {
                // Once, then each minute: a database that is away stays away.
                if (self.failures % (60_000 / poll_ms) == 0) std.log.warn("actions not delivered: {t}", .{err});
                self.failures +%= 1;
            }
            io.sleep(.fromMilliseconds(poll_ms), .awake) catch break;
        }
        var waited: u32 = 0;
        while (self.in_flight.load(.acquire) != 0 and waited < grace_ms) : (waited += 50)
            io.sleep(.fromMilliseconds(50), .awake) catch break;
        // What is still out keeps its lease, and is recovered when it lapses.
        group.cancel(io);
    }

    fn poll(self: *Worker, io: std.Io, group: *std.Io.Group) !void {
        const generation = self.revisions.pin(io);
        defer self.revisions.unpin(io, generation);
        if (!generation.project.actions.anyAsynchronous()) return;
        for (generation.project.actions.items) |*declared| {
            if (!declared.asynchronous()) continue;
            var scratch: std.heap.ArenaAllocator = .init(self.allocator);
            defer scratch.deinit();
            const definition = &declared.declared;
            var lease = try self.pool.acquire(io);
            defer lease.release(io);
            lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
            const holder = holding(&generation.project.model);
            try store.recover(lease.conn, holder, definition.name, definition.idempotent, unknown_outcome);
            const room = max_in_flight - self.in_flight.load(.acquire);
            if (room == 0) continue;
            const claimed = try store.claim(scratch.allocator(), lease.conn, holder, definition.name, definition.timeout_seconds + lease_margin, room);
            for (claimed) |call| {
                const job = Job.create(self.allocator, definition.name, call) catch |err| {
                    try store.unclaim(lease.conn, call.id, call.lease);
                    return err;
                };
                _ = self.in_flight.fetchAdd(1, .acq_rel);
                group.concurrent(io, deliver, .{ self, io, job }) catch |err| {
                    _ = self.in_flight.fetchSub(1, .acq_rel);
                    job.destroy();
                    try store.unclaim(lease.conn, call.id, call.lease);
                    return err;
                };
            }
        }
    }

    fn deliver(self: *Worker, io: std.Io, job: *Job) std.Io.Cancelable!void {
        defer {
            job.destroy();
            _ = self.in_flight.fetchSub(1, .acq_rel);
        }
        self.attempt(io, job) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            std.log.warn("action {s} call {s} not recorded: {t}", .{ job.action, job.call.id, err });
        };
    }

    /// Sends one call and records how it ended. No revision stays pinned while
    /// the handler works, so activation never waits for it.
    fn attempt(self: *Worker, io: std.Io, job: *Job) !void {
        const a = job.arena.allocator();
        const definition = blk: {
            const generation = self.revisions.pin(io);
            defer self.revisions.unpin(io, generation);
            const declared = generation.project.actions.find(job.action) orelse return error.ActionWithdrawn;
            const json = try std.json.Stringify.valueAlloc(a, declared.declared, .{});
            break :blk try std.json.parseFromSliceLeaky(pg_gql.schema.metadata.Action, a, json, .{ .allocate = .alloc_always });
        };
        var from_client: std.ArrayListUnmanaged(std.http.Header) = .empty;
        if (job.call.headers) |json| {
            const kept = try std.json.parseFromSliceLeaky(Value, a, json, .{});
            for (kept.object.keys(), kept.object.values()) |name, value|
                try from_client.append(a, .{ .name = name, .value = value.string });
        }
        // A handler can tell a repeat of one call from another call.
        try from_client.append(a, .{ .name = "idempotency-key", .value = job.call.id });
        const environment: handler_call.Environment = .{ .variables = self.environment.variables, .tenant = job.call.tenant orelse "" };
        const outcome: Outcome = if (try handler_call.headers(a, environment, definition.headers, from_client.items)) |sent|
            try self.judge(io, a, job, &definition, sent)
        else
            .{ .errors = try failure(a, "unexpected", "internal error") };

        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
        switch (outcome) {
            .output => |json| try store.finish(lease.conn, job.call.id, job.call.lease, json, null),
            .errors => |json| try store.finish(lease.conn, job.call.id, job.call.lease, null, json),
        }
    }

    const Outcome = union(enum) { output: []const u8, errors: []const u8 };

    fn judge(self: *Worker, io: std.Io, a: Allocator, job: *const Job, definition: *const pg_gql.schema.metadata.Action, sent: []const std.http.Header) !Outcome {
        const answer = try handler_call.send(a, io, definition, sent, job.call.payload, definition.timeout_seconds, job.call.id);
        const answered = switch (answer) {
            .answered => |value| value,
            .refused => |refused| return .{ .errors = try failure(a, refused.code, refused.message) },
            .failed => return .{ .errors = try failure(a, "unexpected", "internal error") },
        };
        const generation = self.revisions.pin(io);
        defer self.revisions.unpin(io, generation);
        const declared = generation.project.actions.find(job.action) orelse return error.ActionWithdrawn;
        return switch (try engine.actions.shape(a, &generation.project.types, declared.output, null, answered)) {
            .value => |value| .{ .output = try std.json.Stringify.valueAlloc(a, value, .{}) },
            .invalid => |why| blk: {
                std.log.warn("action {s} answered with the wrong shape call={s}: {s}", .{ job.action, job.call.id, why });
                break :blk .{ .errors = try failure(a, "unexpected", "the handler's answer does not have the declared type") };
            },
        };
    }

    /// An error as v2 stores one.
    fn failure(a: Allocator, code: []const u8, message: []const u8) ![]const u8 {
        return std.json.Stringify.valueAlloc(a, .{ .code = code, .@"error" = message, .path = "$" }, .{});
    }
};

/// One claimed call, owned until it is recorded.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    action: []const u8,
    call: store.Claimed,

    fn create(gpa: Allocator, action: []const u8, call: store.Claimed) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.arena = .init(gpa);
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        job.action = try a.dupe(u8, action);
        job.call = .{
            .id = try a.dupe(u8, call.id),
            .payload = try a.dupe(u8, call.payload),
            .headers = if (call.headers) |value| try a.dupe(u8, value) else null,
            .lease = try a.dupe(u8, call.lease),
            .tenant = if (call.tenant) |value| try a.dupe(u8, value) else null,
        };
        return job;
    }

    fn destroy(self: *Job) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }
};
