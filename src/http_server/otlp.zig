//! Sends request events to an OpenTelemetry collector as OTLP/HTTP JSON. It is
//! an `Observer`, so a slow or failing collector costs dropped events, which
//! are counted, never a slower request.
const std = @import("std");
const trace = @import("pg_gql").pg_wire.trace;
const outbound = @import("outbound.zig");
const telemetry = @import("telemetry.zig");

pub const Collector = struct {
    allocator: std.mem.Allocator,
    /// The full traces URL, usually ending `/v1/traces`.
    url: []const u8,
    /// Also given every batch, whatever the collector does.
    next: ?telemetry.Observer = null,

    pub fn observer(self: *Collector) telemetry.Observer {
        return .{ .context = self, .exportFn = send };
    }

    fn send(context: *anyopaque, events: []const telemetry.Event) anyerror!void {
        const self: *Collector = @ptrCast(@alignCast(context));
        const passed = if (self.next) |next| next.exportFn(next.context, events) else {};
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer threaded.deinit();
        const answer = try outbound.fetch(threaded.io(), arena.allocator(), .{
            .url = self.url,
            .headers = &.{.{ .name = "content-type", .value = "application/json" }},
            .payload = try encode(arena.allocator(), events),
            .deadline_seconds = 2,
        });
        if (answer.status.class() != .success) return error.CollectorRefused;
        return passed;
    }
};

const Value = union(enum) { stringValue: []const u8, intValue: []const u8, boolValue: bool };
const Attribute = struct { key: []const u8, value: Value };
const Span = struct {
    traceId: []const u8,
    spanId: []const u8,
    parentSpanId: []const u8 = "",
    name: []const u8,
    /// 2 is a server span, 3 a client one.
    kind: u8,
    startTimeUnixNano: []const u8,
    endTimeUnixNano: []const u8,
    attributes: []const Attribute,
    status: struct { code: u8 },
};

fn number(arena: std.mem.Allocator, value: u64) ![]const u8 {
    return std.fmt.allocPrint(arena, "{d}", .{value});
}

fn spanId(arena: std.mem.Allocator, event: *const telemetry.Event, index: u8) ![]const u8 {
    var hash = std.hash.Wyhash.init(event.spans.started_unix_ns);
    hash.update(&event.trace_id);
    hash.update(&.{index});
    return std.fmt.allocPrint(arena, "{x:0>16}", .{hash.final()});
}

/// One server span per request, with its stages as children.
pub fn encode(arena: std.mem.Allocator, events: []const telemetry.Event) ![]const u8 {
    var spans: std.ArrayListUnmanaged(Span) = .empty;
    for (events) |*event| {
        const start = event.spans.started_unix_ns;
        const root = try spanId(arena, event, 0);
        const failed = event.status >= 500 or event.status == 0 or event.errors != 0;
        var attributes: std.ArrayListUnmanaged(Attribute) = .empty;
        try attributes.appendSlice(arena, &.{
            .{ .key = "http.request.method", .value = .{ .stringValue = @tagName(event.method) } },
            .{ .key = "http.route", .value = .{ .stringValue = @tagName(event.route) } },
            .{ .key = "http.response.status_code", .value = .{ .intValue = try number(arena, event.status) } },
            .{ .key = "pg_gql.errors", .value = .{ .intValue = try number(arena, event.errors) } },
            .{ .key = "pg_gql.write", .value = .{ .boolValue = event.write } },
        });
        if (event.operation.len != 0)
            try attributes.append(arena, .{ .key = "pg_gql.operation", .value = .{ .stringValue = event.operation } });
        if (event.sqlstate) |*state|
            try attributes.append(arena, .{ .key = "db.response.status_code", .value = .{ .stringValue = state } });
        if (event.spans.dropped != 0)
            try attributes.append(arena, .{ .key = "pg_gql.spans_dropped", .value = .{ .intValue = try number(arena, event.spans.dropped) } });
        try spans.append(arena, .{
            .traceId = &event.trace_id,
            .spanId = root,
            .parentSpanId = if (event.parent_span) |*parent| parent else "",
            .name = "request",
            .kind = 2,
            .startTimeUnixNano = try number(arena, start),
            .endTimeUnixNano = try number(arena, start + event.duration_us * std.time.ns_per_us),
            .attributes = attributes.items,
            .status = .{ .code = if (failed) 2 else 1 },
        });
        for (event.spans.items(), 1..) |stage, index| {
            const began = start + stage.start_us * std.time.ns_per_us;
            const database = stage.stage == .sql;
            try spans.append(arena, .{
                .traceId = &event.trace_id,
                .spanId = try spanId(arena, event, @intCast(index)),
                .parentSpanId = root,
                .name = @tagName(stage.stage),
                .kind = if (database) 3 else 1,
                .startTimeUnixNano = try number(arena, began),
                .endTimeUnixNano = try number(arena, began + stage.duration_us * std.time.ns_per_us),
                .attributes = if (database) try arena.dupe(Attribute, &.{
                    .{ .key = "db.system.name", .value = .{ .stringValue = "postgresql" } },
                    .{ .key = "db.operation.name", .value = .{ .stringValue = @tagName(stage.verb) } },
                }) else &.{},
                .status = .{ .code = 0 },
            });
        }
    }
    const service: []const Attribute = &.{.{ .key = "service.name", .value = .{ .stringValue = "pg-gql" } }};
    return std.json.Stringify.valueAlloc(arena, .{ .resourceSpans = .{.{
        .resource = .{ .attributes = service },
        .scopeSpans = .{.{ .scope = .{ .name = "pg-gql" }, .spans = spans.items }},
    }} }, .{});
}
