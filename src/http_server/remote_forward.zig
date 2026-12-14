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

/// What the documents of one operation share.
const Operated = struct {
    a: std.mem.Allocator,
    io: std.Io,
    environment: handler_call.Environment,
    remotes: *const engine.remotes.Remotes,
    operation: Operation,
    unset: []const []const u8,
    types: *const pg_gql.graphql_schema.TypeSystem,
    session: ?engine.Session,
    /// As every service is told, and presets read.
    variables: Value,
    deadline: i64,
    errors: std.ArrayListUnmanaged(Value) = .empty,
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
    var operated: Operated = .{
        .a = a,
        .io = io,
        .environment = environment,
        .remotes = remotes,
        .operation = operation,
        .unset = unset,
        .types = types,
        .session = session,
        .variables = try handler_call.sessionVariables(a, session),
        .deadline = deadline,
    };
    var out: Answered = .{};
    const root_name = if (operation == .query) types.query_type_name else types.mutation_type_name.?;
    for (remotes.items, 0..) |*remote, index| {
        var own: std.ArrayListUnmanaged(Field) = .empty;
        for (fields) |field| {
            const root = remotes.find(operation, field.name) orelse continue;
            if (root.remote == index) try own.append(a, field);
        }
        if (own.items.len == 0) continue;
        if (remote.declared.namespace.len == 0) {
            out.nulled = try answerInto(&operated, index, root_name, own.items, &out.data) or out.nulled;
            continue;
        }
        // Each selection of the namespace is its own document.
        for (own.items) |space| {
            const key = space.responseKey();
            const inside = for (types.get(root_name).?.object.fields) |declared| {
                if (std.mem.eql(u8, declared.name, space.name)) break declared.type.named;
            } else return error.InvalidRemoteSchema;
            var asked: std.ArrayListUnmanaged(Field) = .empty;
            for (space.selection_set) |child| {
                if (!std.mem.eql(u8, child.name, "__typename")) try asked.append(a, child);
            }
            var values: std.json.ObjectMap = .empty;
            const before = operated.errors.items.len;
            const nulled = asked.items.len != 0 and try answerInto(&operated, index, inside, asked.items, &values);
            // Its errors are beneath the field the caller asked for.
            for (operated.errors.items[before..]) |*item| {
                const path = item.object.getPtr("path") orelse continue;
                var longer: std.json.Array = .init(a);
                try longer.append(.{ .string = key });
                try longer.appendSlice(path.array.items);
                path.* = .{ .array = longer };
            }
            var ordered: std.json.ObjectMap = .empty;
            for (space.selection_set) |child| {
                const value: Value = if (std.mem.eql(u8, child.name, "__typename"))
                    .{ .string = inside }
                else
                    values.get(child.responseKey()) orelse .null;
                try ordered.put(a, child.responseKey(), value);
            }
            try out.data.put(a, key, if (nulled) .null else .{ .object = ordered });
        }
    }
    for (fields) |field| {
        if (std.mem.eql(u8, field.name, "__typename")) try out.data.put(a, field.responseKey(), .{ .string = root_name });
    }
    out.errors = operated.errors;
    return out;
}

/// One document's fields, of the type `parent`, into `data`. True where one that
/// may not be null has no value.
fn answerInto(operated: *Operated, index: usize, parent: []const u8, fields: []const Field, data: *std.json.ObjectMap) !bool {
    const a = operated.a;
    const remote = &operated.remotes.items[index];
    const before = operated.errors.items.len;
    const answer = try ask(operated, index, fields);
    const explained = operated.errors.items.len != before;
    var nulled = false;
    for (fields) |field| {
        const key = field.responseKey();
        const given: ?Value = if (answer) |found| found.get(key) else null;
        const found: Value = given orelse .null;
        try data.put(a, key, try engine.remotes.answer(a, remote, field.selection_set, found));
        if (found != .null) continue;
        const required = for (operated.types.get(parent).?.object.fields) |declared| {
            if (std.mem.eql(u8, declared.name, field.name)) break declared.type == .non_null;
        } else false;
        nulled = nulled or required;
        // A null nobody accounts for is a failure, not an answer.
        if (answer == null or (!explained and (given == null or required))) try operated.errors.append(a, try failure(a, key));
    }
    return nulled;
}

/// The session as headers, which v2 sends every service. Ahead of the client's
/// own, so that they replace them.
fn sessionHeaders(a: std.mem.Allocator, variables: Value) ![]const std.http.Header {
    var out: std.ArrayListUnmanaged(std.http.Header) = .empty;
    for (variables.object.keys(), variables.object.values()) |name, given| {
        const value = if (given == .string) given.string else try std.json.Stringify.valueAlloc(a, given, .{});
        // A claim is not to write headers of its own.
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidSessionClaim;
        for (value) |c| if (c == '\r' or c == '\n' or c == 0) return error.InvalidSessionClaim;
        try out.append(a, .{ .name = name, .value = value });
    }
    return out.items;
}

/// The `data` one service answered, its own errors added to `errors`. Null,
/// and logged, where there was no usable answer.
fn ask(operated: *Operated, index: usize, fields: []const Field) !?std.json.ObjectMap {
    const a = operated.a;
    const io = operated.io;
    const errors = &operated.errors;
    const declared = &operated.remotes.items[index].declared;
    const trace = pg_gql.pg_wire.trace.id();
    const bound: ?engine.remotes.Bound = if (operated.session) |scoped| .{
        .presets = &(operated.remotes.presets.get(scoped.role.name) orelse return error.InvalidRemoteSchema)[index],
        .session = operated.variables,
    } else null;
    const call = try engine.remotes.document(a, operated.remotes, index, operated.operation, declared.namespace, fields, operated.unset, bound);
    const remaining = operated.deadline - pg_gql.pg_wire.monotonicMs();
    if (remaining <= 0) return null;
    var passed: std.ArrayListUnmanaged(std.http.Header) = .empty;
    try passed.appendSlice(a, try sessionHeaders(a, operated.variables));
    if (declared.forward_client_headers) for (try handler_call.clientHeaders(a)) |header| {
        // The session's variables are already there. Any other `x-hasura-*`
        // header is a caller's claim about itself, which a service would believe.
        if (!std.ascii.startsWithIgnoreCase(header.name, "x-hasura-")) try passed.append(a, header);
    };
    const headers = try handler_call.headers(a, operated.environment, declared.headers, passed.items) orelse return null;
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
