const std = @import("std");
const Pool = @import("pg_gql").pg_wire.Pool;

const trace = @import("pg_gql").pg_wire.trace;
const telemetry = @import("telemetry.zig");

const Counter = std.atomic.Value(u64);

/// Upper bounds in microseconds, the last bucket being unbounded.
const bounds = [_]u64{ 1_000, 5_000, 10_000, 25_000, 50_000, 100_000, 250_000, 500_000, 1_000_000, 5_000_000 };

const Histogram = struct {
    buckets: [bounds.len + 1]Counter = @splat(.init(0)),
    sum_us: Counter = .init(0),

    fn observe(self: *Histogram, us: u64) void {
        const index = for (bounds, 0..) |bound, i| {
            if (us <= bound) break i;
        } else bounds.len;
        _ = self.buckets[index].fetchAdd(1, .monotonic);
        _ = self.sum_us.fetchAdd(us, .monotonic);
    }

    fn render(self: *const Histogram, writer: *std.Io.Writer, name: []const u8, label: []const u8) !void {
        const comma = if (label.len == 0) "" else ",";
        var total: u64 = 0;
        for (self.buckets, 0..) |bucket, i| {
            total += bucket.load(.monotonic);
            if (i < bounds.len) {
                try writer.print("{s}_bucket{{{s}{s}le=\"{d}\"}} {d}\n", .{ name, label, comma, seconds(bounds[i]), total });
            } else {
                try writer.print("{s}_bucket{{{s}{s}le=\"+Inf\"}} {d}\n", .{ name, label, comma, total });
            }
        }
        const open = if (label.len == 0) "" else "{";
        const close = if (label.len == 0) "" else "}";
        try writer.print("{s}_sum{s}{s}{s} {d}\n", .{ name, open, label, close, seconds(self.sum_us.load(.monotonic)) });
        try writer.print("{s}_count{s}{s}{s} {d}\n", .{ name, open, label, close, total });
    }
};

fn seconds(us: u64) f64 {
    return @as(f64, @floatFromInt(us)) / 1e6;
}

const routes_len = @typeInfo(telemetry.Route).@"enum".field_names.len;
/// SQLSTATE classes worth telling apart; the rest are `other`.
const classes = [_][]const u8{ "08", "22", "23", "25", "28", "40", "42", "53", "54", "55", "57", "P0", "other" };

pub const Metrics = struct {
    connections: Counter = .init(0),
    rejected: Counter = .init(0),
    active: Counter = .init(0),
    requests: Counter = .init(0),
    read_timeouts: Counter = .init(0),
    /// Request heads refused before routing: malformed (400) or too large (431).
    malformed: Counter = .init(0),
    write_timeouts: Counter = .init(0),
    telemetry_dropped: Counter = .init(0),
    telemetry_failures: Counter = .init(0),
    /// Every label below comes from a fixed set, so requests cannot add series.
    durations: [routes_len]Histogram = @splat(.{}),
    statuses: [routes_len][5]Counter = @splat(@splat(.init(0))),
    graphql_errors: [routes_len]Counter = @splat(.init(0)),
    statements: Histogram = .{},
    pool_waits: Histogram = .{},
    database_errors: [classes.len]Counter = @splat(.init(0)),
    spans_dropped: Counter = .init(0),
    limiter_outages: Counter = .init(0),
    cache_hits: Counter = .init(0),
    cache_misses: Counter = .init(0),
    auth_cache_hits: Counter = .init(0),
    replica_reads: Counter = .init(0),
    websockets: Counter = .init(0),
    subscriptions: Counter = .init(0),
    /// Distinct ones: those that read the same are read once.
    subscription_queries: Counter = .init(0),
    subscription_reads: Counter = .init(0),
    subscription_updates: Counter = .init(0),

    /// Counts one finished request.
    pub fn observe(self: *Metrics, event: *const telemetry.Event) void {
        const route = @backingInt(event.route);
        self.durations[route].observe(event.duration_us);
        if (event.status >= 100 and event.status < 600) _ = self.statuses[route][event.status / 100 - 1].fetchAdd(1, .monotonic);
        _ = self.graphql_errors[route].fetchAdd(event.errors, .monotonic);
        _ = self.spans_dropped.fetchAdd(event.spans.dropped, .monotonic);
        for (event.spans.items()) |span| switch (span.stage) {
            .sql => self.statements.observe(span.duration_us),
            .pool_wait => self.pool_waits.observe(span.duration_us),
            else => {},
        };
        if (event.sqlstate) |state| {
            const index = for (classes[0 .. classes.len - 1], 0..) |class, i| {
                if (std.mem.eql(u8, class, state[0..2])) break i;
            } else classes.len - 1;
            _ = self.database_errors[index].fetchAdd(1, .monotonic);
        }
    }

    fn renderRequests(self: *const Metrics, writer: *std.Io.Writer) !void {
        try writer.writeAll("# TYPE pg_gql_request_duration_seconds histogram\n");
        for (&self.durations, 0..) |*histogram, route| {
            var label: [32]u8 = undefined;
            const name = @tagName(@as(telemetry.Route, @fromBackingInt(@intCast(route))));
            try histogram.render(writer, "pg_gql_request_duration_seconds", try std.fmt.bufPrint(&label, "route=\"{s}\"", .{name}));
        }
        try writer.writeAll("# TYPE pg_gql_responses_total counter\n# TYPE pg_gql_response_errors_total counter\n");
        for (&self.statuses, 0..) |*counts, route| {
            const name = @tagName(@as(telemetry.Route, @fromBackingInt(@intCast(route))));
            for (counts, 1..) |*count, class|
                try writer.print("pg_gql_responses_total{{route=\"{s}\",status=\"{d}xx\"}} {d}\n", .{ name, class, count.load(.monotonic) });
            // Errors reported inside a response, whatever its status.
            try writer.print("pg_gql_response_errors_total{{route=\"{s}\"}} {d}\n", .{ name, self.graphql_errors[route].load(.monotonic) });
        }
        try writer.writeAll("# TYPE pg_gql_db_statement_duration_seconds histogram\n");
        try self.statements.render(writer, "pg_gql_db_statement_duration_seconds", "");
        try writer.writeAll("# TYPE pg_gql_db_pool_wait_seconds histogram\n");
        try self.pool_waits.render(writer, "pg_gql_db_pool_wait_seconds", "");
        try writer.writeAll("# TYPE pg_gql_db_errors_total counter\n");
        for (classes, &self.database_errors) |class, *count|
            try writer.print("pg_gql_db_errors_total{{sqlstate_class=\"{s}\"}} {d}\n", .{ class, count.load(.monotonic) });
        try writer.print("# TYPE pg_gql_cache_hits_total counter\npg_gql_cache_hits_total {d}\n# TYPE pg_gql_cache_misses_total counter\npg_gql_cache_misses_total {d}\n", .{ self.cache_hits.load(.monotonic), self.cache_misses.load(.monotonic) });
        try writer.print("# TYPE pg_gql_replica_reads_total counter\npg_gql_replica_reads_total {d}\n", .{self.replica_reads.load(.monotonic)});
        try writer.print(
            \\# TYPE pg_gql_websockets_active gauge
            \\pg_gql_websockets_active {d}
            \\# TYPE pg_gql_subscriptions_active gauge
            \\pg_gql_subscriptions_active {d}
            \\# TYPE pg_gql_subscription_queries_active gauge
            \\pg_gql_subscription_queries_active {d}
            \\# TYPE pg_gql_subscription_reads_total counter
            \\pg_gql_subscription_reads_total {d}
            \\# TYPE pg_gql_subscription_updates_total counter
            \\pg_gql_subscription_updates_total {d}
            \\
        , .{ self.websockets.load(.monotonic), self.subscriptions.load(.monotonic), self.subscription_queries.load(.monotonic), self.subscription_reads.load(.monotonic), self.subscription_updates.load(.monotonic) });
        try writer.print("# TYPE pg_gql_auth_cache_hits_total counter\npg_gql_auth_cache_hits_total {d}\n", .{self.auth_cache_hits.load(.monotonic)});
        try writer.print("# TYPE pg_gql_rate_limit_outages_total counter\npg_gql_rate_limit_outages_total {d}\n", .{self.limiter_outages.load(.monotonic)});
        try writer.print("# TYPE pg_gql_trace_spans_dropped_total counter\npg_gql_trace_spans_dropped_total {d}\n", .{self.spans_dropped.load(.monotonic)});
    }

    pub fn render(self: *const Metrics, allocator: std.mem.Allocator, pool: Pool.Stats) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try self.renderRequests(&out.writer);
        try out.writer.print(
            \\# TYPE pg_gql_http_connections_total counter
            \\pg_gql_http_connections_total {d}
            \\# TYPE pg_gql_http_connections_rejected_total counter
            \\pg_gql_http_connections_rejected_total {d}
            \\# TYPE pg_gql_http_connections_active gauge
            \\pg_gql_http_connections_active {d}
            \\# TYPE pg_gql_http_requests_total counter
            \\pg_gql_http_requests_total {d}
            \\# TYPE pg_gql_http_read_timeouts_total counter
            \\pg_gql_http_read_timeouts_total {d}
            \\# TYPE pg_gql_http_malformed_requests_total counter
            \\pg_gql_http_malformed_requests_total {d}
            \\# TYPE pg_gql_http_write_timeouts_total counter
            \\pg_gql_http_write_timeouts_total {d}
            \\# TYPE pg_gql_telemetry_events_dropped_total counter
            \\pg_gql_telemetry_events_dropped_total {d}
            \\# TYPE pg_gql_telemetry_export_failures_total counter
            \\pg_gql_telemetry_export_failures_total {d}
            \\# TYPE pg_gql_db_pool_capacity gauge
            \\pg_gql_db_pool_capacity {d}
            \\# TYPE pg_gql_db_pool_idle gauge
            \\pg_gql_db_pool_idle {d}
            \\# TYPE pg_gql_db_pool_reserved gauge
            \\pg_gql_db_pool_reserved {d}
            \\# TYPE pg_gql_db_pool_waiting gauge
            \\pg_gql_db_pool_waiting {d}
            \\
        , .{
            self.connections.load(.monotonic),
            self.rejected.load(.monotonic),
            self.active.load(.monotonic),
            self.requests.load(.monotonic),
            self.read_timeouts.load(.monotonic),
            self.malformed.load(.monotonic),
            self.write_timeouts.load(.monotonic),
            self.telemetry_dropped.load(.monotonic),
            self.telemetry_failures.load(.monotonic),
            pool.capacity,
            pool.idle,
            pool.reserved,
            pool.waiting,
        });
        return out.toOwnedSlice();
    }
};
