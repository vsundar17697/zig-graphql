//! Calls to an application's own HTTP services: input validation webhooks and
//! Action handlers. Made outside any database transaction.

const std = @import("std");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;
const routes = @import("routes.zig");
const outbound = @import("http_client");
const Declared = pg_gql.schema.metadata.Validation.Header;

/// A larger answer from a handler is a failed call.
const max_answer = 4 * 1024 * 1024;

/// What a deployment adds to its calls.
pub const Environment = struct {
    /// Where `value_from_env` reads; null reads the process environment.
    variables: ?*const std.StringArrayHashMapUnmanaged([]const u8) = null,
    /// The tenant this process serves, which every call names. Empty without.
    tenant: []const u8 = "",
};

/// Set by the server alone on a call it makes for a tenant.
pub const tenant_header = "x-pggql-tenant";

fn environmentValue(a: std.mem.Allocator, environment: Environment, name: []const u8) ?[]const u8 {
    if (environment.variables) |map| return map.get(name);
    const terminated = a.dupeSentinel(u8, name, 0) catch return null;
    return std.mem.span(std.c.getenv(terminated) orelse return null);
}

/// The headers of the request being served that a handler may be given.
pub fn clientHeaders(a: std.mem.Allocator) ![]const std.http.Header {
    var out: std.ArrayListUnmanaged(std.http.Header) = .empty;
    var sent = std.http.HeaderIterator.init(routes.client_head);
    client: while (sent.next()) |header| {
        if (!@import("auth_hook.zig").forwarded(header.name)) continue;
        for ([_][]const u8{ "x-hasura-admin-secret", "origin", "referer", "accept-language", "cache-control", "accept-datetime", "dnt" }) |kept_back| {
            if (std.ascii.eqlIgnoreCase(header.name, kept_back)) continue :client;
        }
        try out.append(a, header);
    }
    return out.items;
}

/// The declared headers, then the client's own that no declared one replaces.
/// Null where a secret the deployment should supply is missing.
pub fn headers(a: std.mem.Allocator, environment: Environment, declared: []const Declared, from_client: []const std.http.Header) !?[]const std.http.Header {
    var out: std.ArrayListUnmanaged(std.http.Header) = .empty;
    try out.append(a, .{ .name = "content-type", .value = "application/json" });
    if (environment.tenant.len != 0) try out.append(a, .{ .name = tenant_header, .value = environment.tenant });
    for (declared) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, tenant_header)) continue;
        const value = header.value orelse environmentValue(a, environment, header.value_from_env.?) orelse return null;
        try out.append(a, .{ .name = header.name, .value = value });
    }
    client: for (from_client) |header| {
        // A caller may not name a tenant, nor, where there are tenants, say
        // anything about itself that a receiver would take for this server's word.
        if (std.ascii.eqlIgnoreCase(header.name, tenant_header)) continue;
        if (environment.tenant.len != 0 and std.ascii.startsWithIgnoreCase(header.name, "x-hasura-")) continue;
        for (out.items) |set| if (std.ascii.eqlIgnoreCase(set.name, header.name)) continue :client;
        try out.append(a, header);
    }
    return out.items;
}

pub const Outcome = union(enum) {
    value: std.json.Value,
    /// The handler refused, and says why to the caller.
    refused: engine.actions.Refusal,
    /// Logged; the caller learns only that it failed.
    failed,
};

/// As v2 tells a handler: a role's session, or for the operator the session
/// headers it sent.
pub fn sessionVariables(a: std.mem.Allocator, session: ?engine.Session) !std.json.Value {
    var variables = try engine.sessionVariables(a, session);
    if (session != null) return variables;
    var sent = std.http.HeaderIterator.init(routes.client_head);
    while (sent.next()) |header| {
        if (!std.ascii.startsWithIgnoreCase(header.name, "x-hasura-")) continue;
        if (std.ascii.eqlIgnoreCase(header.name, "x-hasura-admin-secret")) continue;
        if (std.ascii.eqlIgnoreCase(header.name, "x-hasura-role")) continue;
        try variables.object.put(a, try std.ascii.allocLowerString(a, header.name), .{ .string = header.value });
    }
    return variables;
}

/// The body v2 sends a handler. An asynchronous call carries no document.
pub fn payload(
    a: std.mem.Allocator,
    session: ?engine.Session,
    declared: *const engine.actions.Action,
    field: pg_gql.graphql_parser.Field,
    request_query: ?[]const u8,
) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{
        .action = .{ .name = declared.declared.name },
        .input = try engine.actions.input(a, field),
        .session_variables = try sessionVariables(a, session),
        .request_query = request_query,
    }, .{});
}

/// Posts `body` to the action's handler and judges the answer against the
/// declared type, as far as `selection` or, without one, all of it.
pub fn send(
    a: std.mem.Allocator,
    io: std.Io,
    declared: *const pg_gql.schema.metadata.Action,
    sent: []const std.http.Header,
    body: []const u8,
    seconds: i64,
    trace: []const u8,
) !union(enum) { answered: std.json.Value, refused: engine.actions.Refusal, failed } {
    var call: engine.transform.Request = .{ .method = .POST, .url = declared.url, .headers = sent, .body = body };
    if (declared.request_transform) |request| call = engine.transform.apply(a, request, declared.url, sent, body) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        std.log.warn("action {s} request not transformed trace={s}: {t}", .{ declared.name, trace, err });
        return .failed;
    };
    const answer = outbound.fetch(io, a, .{
        .url = call.url,
        .method = call.method,
        .headers = call.headers,
        .payload = call.body,
        .max_body = max_answer,
        .deadline_seconds = seconds,
    }) catch |err| {
        // The server stops, which says nothing of the call.
        if (err == error.Canceled) return error.Canceled;
        std.log.warn("action {s} failed trace={s}: {t}", .{ declared.name, trace, err });
        return .failed;
    };
    const status: u16 = @backingInt(answer.status);
    const succeeded = status >= 200 and status < 300;
    // A response template rewrites a refusal as it does an answer, as in v2.
    var text = answer.body;
    if (declared.response_transform) |template| {
        const rewritten = transformed(a, template, declared.url, answer.body, body) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            std.log.warn("action {s} answer {d} not transformed trace={s}: {t}", .{ declared.name, status, trace, err });
            return .failed;
        };
        if (succeeded) return .{ .answered = rewritten };
        text = try std.json.Stringify.valueAlloc(a, rewritten, .{});
    }
    if (succeeded) {
        return .{ .answered = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            std.log.warn("action {s} answered with no JSON trace={s}", .{ declared.name, trace });
            return .failed;
        } };
    }
    if (try engine.actions.refusal(a, status, text)) |refused| return .{ .refused = refused };
    std.log.warn("action {s} answered {d} trace={s}", .{ declared.name, status, trace });
    return .failed;
}

/// The handler's `answer` as the response template rewrites it.
fn transformed(a: std.mem.Allocator, template: []const u8, url: []const u8, answer: []const u8, body: []const u8) !std.json.Value {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, answer, .{});
    const sent_to_handler = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    return engine.transform.render(a, try engine.transform.parseJson(a, template), .{
        .body = parsed,
        .session_variables = sent_to_handler.object.get("session_variables") orelse .null,
        .base_url = url,
    });
}

/// What joins an answer to the tables its action relates it to.
pub const Tables = struct { pool: *pg_gql.pg_wire.Pool, model: *const pg_gql.schema.SchemaModel };

/// Fills the relationship fields `selection` asks for in `shaped`, the answer
/// as the caller reads it, where `raw` is what the handler sent.
pub fn join(
    a: std.mem.Allocator,
    io: std.Io,
    tables: Tables,
    session: ?engine.Session,
    declared: *const engine.actions.Action,
    selection: []const pg_gql.graphql_parser.Field,
    raw: std.json.Value,
    shaped: *std.json.Value,
    deadline: i64,
) !void {
    if (!engine.action_relations.selected(declared.relationships, selection)) return;
    const caller: ?engine.action_relations.Caller = if (session) |bound| .{ .role = bound.role, .claims = bound.claims } else null;
    const planned = try engine.action_relations.plan(a, tables.model, caller, declared.relationships, selection, raw, shaped);
    if (planned.len == 0) return;
    var lease = try tables.pool.acquire(io);
    defer lease.release(io);
    lease.conn.deadline_ms = deadline;
    for (planned) |joined| {
        const row_set = try pg_gql.executor.runOverRows(a, lease.conn, joined.query, joined.model, joined.rows);
        const rows = try pg_gql.graphql_schema.returnedRows(a, joined.model, engine.action_relations.answered, joined.selection, row_set);
        if (rows != .array or rows.array.items.len != joined.into.len) return error.UnexpectedResultShape;
        for (rows.array.items, joined.into) |row, into|
            into.object.getPtr(joined.key).?.* = row.object.get(joined.key) orelse .null;
    }
}

/// Runs one synchronous action field for `session`, the operator where null.
pub fn action(
    a: std.mem.Allocator,
    io: std.Io,
    environment: Environment,
    session: ?engine.Session,
    declared: *const engine.actions.Action,
    field: pg_gql.graphql_parser.Field,
    types: *const pg_gql.graphql_schema.TypeSystem,
    request_query: []const u8,
    tables: Tables,
    deadline: i64,
) !Outcome {
    const definition = &declared.declared;
    const trace = pg_gql.pg_wire.trace.id();
    const remaining = deadline - pg_gql.pg_wire.monotonicMs();
    if (remaining <= 0) return .failed;
    const from_client = if (definition.forward_client_headers) try clientHeaders(a) else &.{};
    const sent = try headers(a, environment, definition.headers, from_client) orelse return .failed;
    const body = try payload(a, session, declared, field, request_query);
    const seconds = @min(definition.timeout_seconds, @divFloor(remaining + 999, 1000));
    switch (try send(a, io, definition, sent, body, seconds, trace)) {
        .refused => |refused| return .{ .refused = refused },
        .failed => return .failed,
        .answered => |answered| switch (try engine.actions.shape(a, types, declared.output, field.selection_set, answered)) {
            .value => |value| {
                var out = value;
                join(a, io, tables, session, declared, field.selection_set, answered, &out, deadline) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    std.log.warn("action {s} answer not joined trace={s}: {t}", .{ definition.name, trace, err });
                    return .failed;
                };
                return .{ .value = out };
            },
            .invalid => |why| {
                std.log.warn("action {s} answered with the wrong shape trace={s}: {s}", .{ definition.name, trace, why });
                return .failed;
            },
        },
    }
}
