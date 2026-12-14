//! Calls to an application's own HTTP services: input validation webhooks and
//! Action handlers. Made outside any database transaction.

const std = @import("std");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;
const routes = @import("routes.zig");
const outbound = @import("outbound.zig");
const ServerContext = @import("graphql_route.zig").ServerContext;
const Declared = pg_gql.schema.metadata.Validation.Header;

/// A larger answer from a handler is a failed call.
const max_answer = 4 * 1024 * 1024;

fn environmentValue(a: std.mem.Allocator, ctx: *const ServerContext, name: []const u8) ?[]const u8 {
    if (ctx.environment) |map| return map.get(name);
    const terminated = a.dupeSentinel(u8, name, 0) catch return null;
    return std.mem.span(std.c.getenv(terminated) orelse return null);
}

/// The declared headers and, where asked for, the client's own. Null where a
/// secret the deployment should supply is missing.
pub fn headers(a: std.mem.Allocator, ctx: *const ServerContext, declared: []const Declared, forward: bool) !?[]const std.http.Header {
    var out: std.ArrayListUnmanaged(std.http.Header) = .empty;
    try out.append(a, .{ .name = "content-type", .value = "application/json" });
    for (declared) |header| {
        const value = header.value orelse environmentValue(a, ctx, header.value_from_env.?) orelse return null;
        try out.append(a, .{ .name = header.name, .value = value });
    }
    if (forward) {
        var sent = std.http.HeaderIterator.init(routes.client_head);
        client: while (sent.next()) |header| {
            if (!@import("auth_hook.zig").forwarded(header.name)) continue;
            for ([_][]const u8{ "x-hasura-admin-secret", "origin", "referer", "accept-language", "cache-control", "accept-datetime", "dnt" }) |kept_back| {
                if (std.ascii.eqlIgnoreCase(header.name, kept_back)) continue :client;
            }
            // The definition's own header wins.
            for (out.items) |set| if (std.ascii.eqlIgnoreCase(set.name, header.name)) continue :client;
            try out.append(a, header);
        }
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
fn sessionVariables(a: std.mem.Allocator, session: ?engine.Session) !std.json.Value {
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

/// Runs one action field for `session`, the operator where null.
pub fn action(
    a: std.mem.Allocator,
    io: std.Io,
    ctx: *const ServerContext,
    session: ?engine.Session,
    declared: *const engine.actions.Action,
    field: pg_gql.graphql_parser.Field,
    types: *const pg_gql.graphql_schema.TypeSystem,
    request_query: []const u8,
    deadline: i64,
) !Outcome {
    const definition = declared.declared;
    const trace = pg_gql.pg_wire.trace.id();
    const remaining = deadline - pg_gql.pg_wire.monotonicMs();
    if (remaining <= 0) return .failed;
    const sent = try headers(a, ctx, definition.headers, definition.forward_client_headers) orelse return .failed;
    const payload = try std.json.Stringify.valueAlloc(a, .{
        .action = .{ .name = definition.name },
        .input = try engine.actions.input(a, field),
        .session_variables = try sessionVariables(a, session),
        .request_query = request_query,
    }, .{});
    const answer = outbound.fetch(io, a, .{
        .url = definition.url,
        .headers = sent,
        .payload = payload,
        .max_body = max_answer,
        .deadline_seconds = @min(definition.timeout_seconds, @divFloor(remaining + 999, 1000)),
    }) catch |err| {
        std.log.warn("action {s} failed trace={s}: {t}", .{ definition.name, trace, err });
        return .failed;
    };
    const status: u16 = @backingInt(answer.status);
    if (status >= 200 and status < 300) {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, answer.body, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            std.log.warn("action {s} answered with no JSON trace={s}", .{ definition.name, trace });
            return .failed;
        };
        switch (try engine.actions.shape(a, types, declared.output, field.selection_set, parsed)) {
            .value => |value| return .{ .value = value },
            .invalid => |why| {
                std.log.warn("action {s} answered with the wrong shape trace={s}: {s}", .{ definition.name, trace, why });
                return .failed;
            },
        }
    }
    if (try engine.actions.refusal(a, status, answer.body)) |refused| return .{ .refused = refused };
    std.log.warn("action {s} answered {d} trace={s}", .{ definition.name, status, trace });
    return .failed;
}
