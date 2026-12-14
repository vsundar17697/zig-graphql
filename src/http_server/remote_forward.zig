//! Sends an operation's remote root fields to their services (ADR 0019), one
//! document to each, and answers with what was asked for and nothing else.
//! Made outside any database transaction.

const std = @import("std");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;
const outbound = @import("outbound.zig");
const handler_call = @import("handler_call.zig");

const Field = pg_gql.graphql_parser.Field;
const Operation = pg_gql.graphql_parser.OperationType;
const Value = std.json.Value;

/// A larger answer from a service is a failed call.
const max_answer = 4 * 1024 * 1024;

pub const Answered = struct {
    data: std.json.ObjectMap = .empty,
    errors: std.ArrayListUnmanaged(Value) = .empty,
    /// A field that may not be null has no value.
    nulled: bool = false,
};

/// `fields` are root fields of remote services, and `__typename`.
pub fn run(
    a: std.mem.Allocator,
    io: std.Io,
    environment: handler_call.Environment,
    remotes: *const engine.remotes.Remotes,
    operation: Operation,
    fields: []const Field,
    unset: []const []const u8,
    types: *const pg_gql.graphql_schema.TypeSystem,
    session: ?engine.Session,
    deadline: i64,
) !Answered {
    const variables = try engine.sessionVariables(a, session);
    var out: Answered = .{};
    const root_name = if (operation == .query) types.query_type_name else types.mutation_type_name.?;
    for (remotes.items, 0..) |*remote, index| {
        var own: std.ArrayListUnmanaged(Field) = .empty;
        for (fields) |field| {
            const root = remotes.find(operation, field.name) orelse continue;
            if (root.remote == index) try own.append(a, field);
        }
        if (own.items.len == 0) continue;
        const before = out.errors.items.len;
        const bound: ?engine.remotes.Bound = if (session) |scoped| .{
            .presets = &(remotes.presets.get(scoped.role.name) orelse return error.InvalidRemoteSchema)[index],
            .session = variables,
        } else null;
        const answer = try ask(a, io, environment, remotes, index, operation, own.items, unset, bound, deadline, &out.errors);
        const explained = out.errors.items.len != before;
        for (own.items) |field| {
            const key = field.responseKey();
            const given: ?Value = if (answer) |data| data.get(key) else null;
            const found: Value = given orelse .null;
            try out.data.put(a, key, try engine.remotes.answer(a, remote, field.selection_set, found));
            if (found != .null) continue;
            const required = for (types.get(root_name).?.object.fields) |declared| {
                if (std.mem.eql(u8, declared.name, field.name)) break declared.type == .non_null;
            } else false;
            out.nulled = out.nulled or required;
            // A null nobody accounts for is a failure, not an answer.
            if (answer == null or (!explained and (given == null or required))) try out.errors.append(a, try failure(a, key));
        }
    }
    for (fields) |field| {
        if (std.mem.eql(u8, field.name, "__typename")) try out.data.put(a, field.responseKey(), .{ .string = root_name });
    }
    return out;
}

/// The `data` one service answered, its own errors added to `errors`. Null,
/// and logged, where there was no usable answer.
fn ask(
    a: std.mem.Allocator,
    io: std.Io,
    environment: handler_call.Environment,
    remotes: *const engine.remotes.Remotes,
    index: usize,
    operation: Operation,
    fields: []const Field,
    unset: []const []const u8,
    bound: ?engine.remotes.Bound,
    deadline: i64,
    errors: *std.ArrayListUnmanaged(Value),
) !?std.json.ObjectMap {
    const declared = &remotes.items[index].declared;
    const trace = pg_gql.pg_wire.trace.id();
    const call = try engine.remotes.document(a, remotes, index, operation, fields, unset, bound);
    const remaining = deadline - pg_gql.pg_wire.monotonicMs();
    if (remaining <= 0) return null;
    const from_client = if (declared.forward_client_headers) try handler_call.clientHeaders(a) else &.{};
    const headers = try handler_call.headers(a, environment, declared.headers, from_client) orelse return null;
    const answer = outbound.fetch(io, a, .{
        .url = declared.url,
        .headers = headers,
        .payload = try std.json.Stringify.valueAlloc(a, .{ .query = call.query, .variables = call.variables }, .{}),
        .max_body = max_answer,
        .deadline_seconds = @min(declared.timeout_seconds, @divFloor(remaining + 999, 1000)),
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        std.log.warn("remote schema {s} failed trace={s}: {t}", .{ declared.name, trace, err });
        return null;
    };
    const status: u16 = @backingInt(answer.status);
    const body = pg_gql.ndc_ir.numbers.parse(a, answer.body) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        std.log.warn("remote schema {s} answered {d} with no JSON trace={s}", .{ declared.name, status, trace });
        return null;
    };
    var reported = false;
    if (body == .object) if (body.object.get("errors")) |listed| if (listed == .array) for (listed.array.items) |item| {
        if (item != .object) continue;
        const message = item.object.get("message") orelse continue;
        if (message != .string) continue;
        // Its locations are of a document the caller never saw.
        var copy: std.json.ObjectMap = .empty;
        try copy.put(a, "message", message);
        if (item.object.get("path")) |path| if (path == .array) try copy.put(a, "path", path);
        if (item.object.get("extensions")) |extensions| if (extensions == .object) try copy.put(a, "extensions", extensions);
        try errors.append(a, .{ .object = copy });
        reported = true;
    };
    if (body == .object) if (body.object.get("data")) |data| {
        if (data == .object and status >= 200 and status < 300) return data.object;
    };
    // Its own errors say why; otherwise the caller is told only that it failed.
    if (reported) return .empty;
    std.log.warn("remote schema {s} answered {d} without data or errors trace={s}", .{ declared.name, status, trace });
    return null;
}

fn failure(a: std.mem.Allocator, key: []const u8) !Value {
    var path: std.json.Array = .init(a);
    try path.append(.{ .string = key });
    var extensions: std.json.ObjectMap = .empty;
    try extensions.put(a, "code", .{ .string = "remote-schema-error" });
    var item: std.json.ObjectMap = .empty;
    try item.put(a, "message", .{ .string = "remote request failed" });
    try item.put(a, "path", .{ .array = path });
    try item.put(a, "extensions", .{ .object = extensions });
    return .{ .object = item };
}
