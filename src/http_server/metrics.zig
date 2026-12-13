const std = @import("std");
const Pool = @import("pg_gql").pg_wire.Pool;

const Counter = std.atomic.Value(u64);

pub const Metrics = struct {
    connections: Counter = .init(0),
    rejected: Counter = .init(0),
    active: Counter = .init(0),
    requests: Counter = .init(0),
    read_timeouts: Counter = .init(0),
    write_timeouts: Counter = .init(0),
    telemetry_dropped: Counter = .init(0),
    telemetry_failures: Counter = .init(0),

    pub fn render(self: *const Metrics, allocator: std.mem.Allocator, pool: Pool.Stats) ![]const u8 {
        return std.fmt.allocPrint(allocator,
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
            self.write_timeouts.load(.monotonic),
            self.telemetry_dropped.load(.monotonic),
            self.telemetry_failures.load(.monotonic),
            pool.capacity,
            pool.idle,
            pool.reserved,
            pool.waiting,
        });
    }
};
