//! Sends request events to an OpenTelemetry collector as OTLP/HTTP JSON. It is
//! an `Observer`, so a slow or failing collector costs dropped events, which
//! are counted, never a slower request.
const std = @import("std");
const trace = @import("pg_gql").pg_wire.trace;
const outbound = @import("outbound.zig");
const telemetry = @import("telemetry.zig");
const logs = @import("logs.zig");

pub const Collector = struct {
    allocator: std.mem.Allocator,
    /// The full traces URL, usually ending `/v1/traces`.
    url: []const u8,
    /// Also given every batch, whatever the collector does.
    next: ?telemetry.Observer = null,
    /// The share of requests that went well whose traces are sent. Failed
    /// ones are all sent.
    sample: f64 = 1,
    /// Sent with every batch, after the content type.
    headers: []const std.http.Header = &.{},

    pub fn observer(self: *Collector) telemetry.Observer {
        return .{ .context = self, .exportFn = send };
    }

    fn send(context: *anyopaque, events: []const telemetry.Event) anyerror!void {
        const self: *Collector = @ptrCast(@alignCast(context));
        const passed = if (self.next) |next| next.exportFn(next.context, events) else {};
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var kept: std.ArrayListUnmanaged(telemetry.Event) = .empty;
        for (events) |*event| if (failed(event) or sampled(&event.trace_id, self.sample)) try kept.append(arena.allocator(), event.*);
        if (kept.items.len == 0) return passed;
        var threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer threaded.deinit();
        try post(threaded.io(), arena.allocator(), self.url, self.headers, try encode(arena.allocator(), kept.items));
        return passed;
    }
};

/// `headers` hold the content type as well.
pub fn post(io: std.Io, arena: std.mem.Allocator, url: []const u8, headers: []const std.http.Header, payload: []const u8) !void {
    const answer = try outbound.fetch(io, arena, .{ .url = url, .headers = headers, .payload = payload, .deadline_seconds = 2 });
    if (answer.status.class() != .success) return error.CollectorRefused;
}

const resource = struct {
    const Named = struct { attributes: []const Attribute };
    const value: Named = .{ .attributes = &.{.{ .key = "service.name", .value = .{ .stringValue = "pg-gql" } }} };
};

/// Log lines as OTLP log records.
pub fn encodeLogs(arena: std.mem.Allocator, lines: []const logs.Line) ![]const u8 {
    const Record = struct {
        timeUnixNano: []const u8,
        severityNumber: u8,
        severityText: []const u8,
        body: Value,
    };
    const records = try arena.alloc(Record, lines.len);
    for (records, lines) |*record, *line| {
        // Text that is not UTF-8 would go as a list of bytes.
        const text = try arena.dupe(u8, line.text[0..line.len]);
        if (!std.unicode.utf8ValidateSlice(text)) for (text) |*byte| {
            if (byte.* >= 0x80) byte.* = '?';
        };
        record.* = .{
            .timeUnixNano = try number(arena, line.at_unix_ns),
            .severityNumber = switch (line.level) {
                .debug => 5,
                .info => 9,
                .warn => 13,
                .err => 17,
            },
            .severityText = switch (line.level) {
                .debug => "DEBUG",
                .info => "INFO",
                .warn => "WARN",
                .err => "ERROR",
            },
            .body = .{ .stringValue = text },
        };
    }
    return std.json.Stringify.valueAlloc(arena, .{ .resourceLogs = .{.{
        .resource = resource.value,
        .scopeLogs = .{.{ .scope = .{ .name = "pg-gql" }, .logRecords = records }},
    }} }, .{});
}

const Point = struct {
    attributes: []const Attribute,
    startTimeUnixNano: []const u8,
    timeUnixNano: []const u8,
    asDouble: f64,
};

const Distribution = struct {
    attributes: []const Attribute,
    startTimeUnixNano: []const u8,
    timeUnixNano: []const u8,
    count: []const u8 = "0",
    sum: f64 = 0,
    bucketCounts: []const []const u8 = &.{},
    explicitBounds: []const f64 = &.{},
};

const Series = struct {
    kind: enum { counter, gauge, histogram },
    points: std.ArrayListUnmanaged(Point) = .empty,
    /// By labels, without `le`.
    distributions: std.StringArrayHashMapUnmanaged(struct {
        of: Distribution,
        counts: std.ArrayListUnmanaged([]const u8) = .empty,
        bounds: std.ArrayListUnmanaged(f64) = .empty,
        below: u64 = 0,
    }) = .empty,
};

/// `a="b",c="d"` without the one named `skip`, as attributes.
fn labelled(arena: std.mem.Allocator, labels: []const u8, skip: []const u8) ![]const Attribute {
    var out: std.ArrayListUnmanaged(Attribute) = .empty;
    var rest = labels;
    while (std.mem.indexOf(u8, rest, "=\"")) |equals| {
        const name = std.mem.trimStart(u8, rest[0..equals], ",");
        const after = rest[equals + 2 ..];
        const end = std.mem.indexOfScalar(u8, after, '"') orelse break;
        if (!std.mem.eql(u8, name, skip)) try out.append(arena, .{ .key = name, .value = .{ .stringValue = after[0..end] } });
        rest = after[end + 1 ..];
    }
    return out.items;
}

fn labelValue(labels: []const u8, name: []const u8) ?[]const u8 {
    var rest = labels;
    while (std.mem.indexOf(u8, rest, "=\"")) |equals| {
        const found = std.mem.trimStart(u8, rest[0..equals], ",");
        const after = rest[equals + 2 ..];
        const end = std.mem.indexOfScalar(u8, after, '"') orelse return null;
        if (std.mem.eql(u8, found, name)) return after[0..end];
        rest = after[end + 1 ..];
    }
    return null;
}

/// What `/metrics` answers, as OTLP metrics. Read from that text, so the two
/// cannot name or count differently.
pub fn encodeMetrics(arena: std.mem.Allocator, text: []const u8, started_unix_ns: u64, now_unix_ns: u64) ![]const u8 {
    const started = try number(arena, started_unix_ns);
    const now = try number(arena, now_unix_ns);
    var all: std.StringArrayHashMapUnmanaged(Series) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "# TYPE ")) {
            var words = std.mem.splitScalar(u8, line["# TYPE ".len..], ' ');
            const name = words.next() orelse continue;
            const kind = words.next() orelse continue;
            try all.put(arena, name, .{ .kind = if (std.mem.eql(u8, kind, "histogram")) .histogram else if (std.mem.eql(u8, kind, "counter")) .counter else .gauge });
            continue;
        }
        const space = std.mem.lastIndexOfScalar(u8, line, ' ') orelse continue;
        const given = std.fmt.parseFloat(f64, line[space + 1 ..]) catch continue;
        const open = std.mem.indexOfScalar(u8, line[0..space], '{');
        const name = line[0 .. open orelse space];
        const labels = if (open) |at| line[at + 1 .. space - 1] else "";
        const part: enum { sample, bucket, sum, count }, const base = found: {
            inline for (.{ .{ "_bucket", .bucket }, .{ "_sum", .sum }, .{ "_count", .count } }) |suffix| {
                if (std.mem.endsWith(u8, name, suffix[0])) {
                    const short = name[0 .. name.len - suffix[0].len];
                    if (all.get(short)) |series| if (series.kind == .histogram) break :found .{ suffix[1], short };
                }
            }
            break :found .{ .sample, name };
        };
        const entry = try all.getOrPut(arena, base);
        // A sample with no type of its own is a gauge.
        if (!entry.found_existing) entry.value_ptr.* = .{ .kind = .gauge };
        if (part == .sample) {
            try entry.value_ptr.points.append(arena, .{ .attributes = try labelled(arena, labels, ""), .startTimeUnixNano = started, .timeUnixNano = now, .asDouble = given });
            continue;
        }
        const attributes = try labelled(arena, labels, "le");
        var key: std.ArrayListUnmanaged(u8) = .empty;
        for (attributes) |attribute| try key.print(arena, "{s}={s},", .{ attribute.key, attribute.value.stringValue });
        const found = try entry.value_ptr.distributions.getOrPut(arena, key.items);
        if (!found.found_existing) found.value_ptr.* = .{ .of = .{ .attributes = attributes, .startTimeUnixNano = started, .timeUnixNano = now } };
        const distribution = found.value_ptr;
        switch (part) {
            // Prometheus counts up to each bound; OTLP counts between them.
            .bucket => {
                const total: u64 = @intFromFloat(given);
                try distribution.counts.append(arena, try number(arena, total -| distribution.below));
                distribution.below = total;
                const bound = labelValue(labels, "le") orelse continue;
                if (!std.mem.eql(u8, bound, "+Inf")) try distribution.bounds.append(arena, try std.fmt.parseFloat(f64, bound));
            },
            .sum => distribution.of.sum = given,
            .count => distribution.of.count = try number(arena, @intFromFloat(given)),
            .sample => unreachable,
        }
    }
    var metrics: std.ArrayListUnmanaged(std.json.Value) = .empty;
    for (all.keys(), all.values()) |name, *series| {
        const body = switch (series.kind) {
            .gauge => try std.json.Stringify.valueAlloc(arena, .{ .name = name, .gauge = .{ .dataPoints = series.points.items } }, .{}),
            // 2 is cumulative.
            .counter => try std.json.Stringify.valueAlloc(arena, .{ .name = name, .sum = .{ .dataPoints = series.points.items, .aggregationTemporality = 2, .isMonotonic = true } }, .{}),
            .histogram => body: {
                const points = try arena.alloc(Distribution, series.distributions.count());
                for (points, series.distributions.values()) |*point, *distribution| {
                    point.* = distribution.of;
                    point.bucketCounts = distribution.counts.items;
                    point.explicitBounds = distribution.bounds.items;
                }
                break :body try std.json.Stringify.valueAlloc(arena, .{ .name = name, .histogram = .{ .dataPoints = points, .aggregationTemporality = 2 } }, .{});
            },
        };
        try metrics.append(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}));
    }
    return std.json.Stringify.valueAlloc(arena, .{ .resourceMetrics = .{.{
        .resource = resource.value,
        .scopeMetrics = .{.{ .scope = .{ .name = "pg-gql" }, .metrics = metrics.items }},
    }} }, .{});
}

test "metrics text becomes sums, gauges and histograms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try encodeMetrics(arena.allocator(),
        \\# TYPE took histogram
        \\took_bucket{route="a",le="0.5"} 1
        \\took_bucket{route="a",le="+Inf"} 3
        \\took_sum{route="a"} 2.5
        \\took_count{route="a"} 3
        \\# TYPE asked counter
        \\asked{route="a"} 4
        \\waiting 2
        \\
    , 1, 2);
    for ([_][]const u8{
        \\"name":"took","histogram":{"dataPoints":[{"attributes":[{"key":"route","value":{"stringValue":"a"}}]
        ,
        \\"count":"3","sum":2.5,"bucketCounts":["1","2"],"explicitBounds":[0.5]
        ,
        \\"isMonotonic":true
        ,
        \\"name":"waiting","gauge"
        ,
    }) |part| std.testing.expect(std.mem.indexOf(u8, out, part) != null) catch |err| {
        std.debug.print("{s}\n", .{out});
        return err;
    };
}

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

fn failed(event: *const telemetry.Event) bool {
    return event.status >= 500 or event.status == 0 or event.errors != 0;
}

/// By the trace ID alone, so every replica decides a trace alike.
fn sampled(trace_id: []const u8, share: f64) bool {
    const at: f64 = @floatFromInt(std.hash.Wyhash.hash(0, trace_id) >> 11);
    return at < share * @as(f64, @floatFromInt(@as(u64, 1) << 53));
}

test "sampling keeps about its share and decides a trace alike" {
    var kept: usize = 0;
    for (0..10_000) |i| {
        var id: [32]u8 = @splat('0');
        _ = try std.fmt.bufPrint(&id, "{d}", .{i});
        try std.testing.expectEqual(sampled(&id, 0.25), sampled(&id, 0.25));
        try std.testing.expect(sampled(&id, 1) and !sampled(&id, 0));
        if (sampled(&id, 0.25)) kept += 1;
    }
    try std.testing.expect(kept > 2300 and kept < 2700);
}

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
            .status = .{ .code = if (failed(event)) 2 else 1 },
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
    return std.json.Stringify.valueAlloc(arena, .{ .resourceSpans = .{.{
        .resource = resource.value,
        .scopeSpans = .{.{ .scope = .{ .name = "pg-gql" }, .spans = spans.items }},
    }} }, .{});
}
