//! Redacted request events for an application's exporter. An event holds only
//! fixed labels and identifiers: never a path, header, body, claim or database
//! message. Recording never waits for the exporter; when the buffer is full the
//! event is dropped and counted.

const std = @import("std");
const trace = @import("pg_gql").pg_wire.trace;
const Counter = std.atomic.Value(u64);

pub const Route = enum { graphql, rest, application, health, management, other };

pub const Event = struct {
    /// Equals the response's `x-request-id`.
    trace_id: [32]u8,
    method: std.http.Method,
    route: Route,
    /// The registered operation, if one ran. Never a client-supplied name.
    operation: []const u8,
    /// 0 when no response was written.
    status: u16,
    /// GraphQL errors in the response, which may be a 200.
    errors: u32,
    /// The last PostgreSQL error of the request.
    sqlstate: ?[5]u8,
    duration_ms: u64,
    duration_us: u64 = 0,
    /// Whether a mutation or command was attempted.
    write: bool = false,
    /// The caller's span, from its `traceparent`.
    parent_span: ?[16]u8 = null,
    spans: trace.Spans = .{},
};

/// `exportFn` runs on one thread of its own. It may fail or be slow, but must
/// return within a bounded time: stopping the server waits for it.
pub const Observer = struct {
    context: *anyopaque,
    exportFn: *const fn (*anyopaque, []const Event) anyerror!void,
};

pub const Buffer = struct {
    observer: Observer,
    events: []Event,
    dropped: *Counter,
    failed: *Counter,
    mutex: std.Io.Mutex = .init,
    ready: std.Io.Condition = .init,
    start: usize = 0,
    len: usize = 0,
    closed: bool = false,

    pub fn record(self: *Buffer, io: std.Io, event: Event) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed or self.len == self.events.len) {
            _ = self.dropped.fetchAdd(1, .monotonic);
            return;
        }
        self.events[(self.start + self.len) % self.events.len] = event;
        self.len += 1;
        self.ready.signal(io);
    }

    pub fn close(self: *Buffer, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        self.ready.signal(io);
    }

    /// Exports until closed and empty. After a close, one failure drops the rest.
    pub fn run(self: *Buffer, io: std.Io) void {
        var batch: [32]Event = undefined;
        while (true) {
            self.mutex.lockUncancelable(io);
            while (self.len == 0 and !self.closed) self.ready.waitUncancelable(io, &self.mutex);
            const count = @min(self.len, batch.len);
            for (batch[0..count], 0..) |*event, index| event.* = self.events[(self.start + index) % self.events.len];
            self.start = (self.start + count) % self.events.len;
            self.len -= count;
            const closed = self.closed;
            self.mutex.unlock(io);

            if (count == 0) return;
            self.observer.exportFn(self.observer.context, batch[0..count]) catch {
                _ = self.failed.fetchAdd(count, .monotonic);
                if (!closed) continue;
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                _ = self.dropped.fetchAdd(self.len, .monotonic);
                self.len = 0;
                return;
            };
        }
    }
};
