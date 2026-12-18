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

/// A row a join field is to be put on.
const Waiting = struct {
    row: *Value,
    /// From the response's `data` to the row.
    path: []const Value,
    /// Which distinct key, or null where a column of it is.
    key: ?usize,
};

/// Answers each remote join field of an operation whose rows are read, in
/// `data`, adding what failed to `errors`. `committed` where the operation
/// wrote, which a failure has to say.
pub fn join(
    a: std.mem.Allocator,
    io: std.Io,
    environment: handler_call.Environment,
    remotes: *const engine.remotes.Remotes,
    uses: []const engine.joins.Use,
    session: ?engine.Session,
    deadline: i64,
    committed: bool,
    data: *Value,
    errors: *std.ArrayListUnmanaged(Value),
) !void {
    var operated: Operated = .{
        .a = a,
        .io = io,
        .environment = environment,
        .remotes = remotes,
        .operation = .query,
        .unset = &.{},
        .types = undefined,
        .session = session,
        .variables = try handler_call.sessionVariables(a, session),
        .deadline = deadline,
    };
    // In order: a later field's rows may be inside an earlier one's.
    for (uses) |use| try joinOne(&operated, use, data, committed, errors);
}

fn gather(
    a: std.mem.Allocator,
    value: *Value,
    steps: []const []const u8,
    path: *std.ArrayListUnmanaged(Value),
    out: *std.ArrayListUnmanaged(Waiting),
) !void {
    switch (value.*) {
        .array => |*list| for (list.items, 0..) |*item, index| {
            try path.append(a, .{ .integer = @intCast(index) });
            defer _ = path.pop();
            try gather(a, item, steps, path, out);
        },
        .object => |*object| {
            if (steps.len == 0) return out.append(a, .{ .row = value, .path = try a.dupe(Value, path.items), .key = null });
            const child = object.getPtr(steps[0]) orelse return;
            try path.append(a, .{ .string = steps[0] });
            defer _ = path.pop();
            try gather(a, child, steps[1..], path, out);
        },
        else => {},
    }
}

fn joinOne(operated: *Operated, use: engine.joins.Use, data: *Value, committed: bool, errors: *std.ArrayListUnmanaged(Value)) !void {
    const a = operated.a;
    var path: std.ArrayListUnmanaged(Value) = .empty;
    var rows: std.ArrayListUnmanaged(Waiting) = .empty;
    try gather(a, data, use.path, &path, &rows);

    var keys: std.StringArrayHashMapUnmanaged([]const Value) = .empty;
    var waiting: std.ArrayListUnmanaged(Waiting) = .empty;
    for (rows.items) |row| {
        const values = try a.alloc(Value, use.aliases.len);
        // A row of another type under the same key has no such column.
        const present = for (use.aliases, values) |alias, *into| {
            into.* = row.row.object.get(alias) orelse break false;
        } else true;
        if (!present) continue;
        var copy = row;
        const null_key = for (values) |value| {
            if (value == .null) break true;
        } else false;
        if (!null_key) {
            const entry = try keys.getOrPut(a, try std.json.Stringify.valueAlloc(a, values, .{}));
            if (!entry.found_existing) entry.value_ptr.* = values;
            copy.key = entry.index;
        }
        try waiting.append(a, copy);
    }
    if (waiting.items.len == 0) return;

    const answers = try a.alloc(Value, keys.count());
    @memset(answers, .null);
    var failed: std.ArrayListUnmanaged(Failed) = .empty;
    if (keys.count() > use.join.max_keys) {
        try failed.append(a, .{ .key = 0, .message = "remote join exceeds its limit of distinct keys" });
    } else if (keys.count() != 0) {
        try askJoin(operated, use, keys.values(), answers, &failed);
    }

    const name = use.field.responseKey();
    for (failed.items) |problem| {
        const first = for (waiting.items) |row| {
            if (row.key == problem.key) break row;
        } else continue;
        var at: std.json.Array = .init(a);
        try at.appendSlice(first.path);
        try at.append(.{ .string = name });
        try at.appendSlice(problem.rest);
        var extensions: std.json.ObjectMap = .empty;
        try extensions.put(a, "code", .{ .string = "remote-schema-error" });
        if (committed) try extensions.put(a, "committed", .{ .bool = true });
        var item: std.json.ObjectMap = .empty;
        try item.put(a, "message", .{ .string = if (committed)
            try std.fmt.allocPrint(a, "{s}; the write was committed", .{problem.message})
        else
            problem.message });
        try item.put(a, "path", .{ .array = at });
        try item.put(a, "extensions", .{ .object = extensions });
        try errors.append(a, .{ .object = item });
    }

    for (waiting.items) |row| {
        var rebuilt: std.json.ObjectMap = .empty;
        for (row.row.object.keys(), row.row.object.values()) |key, value| {
            const hidden = for (use.aliases, 0..) |alias, index| {
                if (std.mem.eql(u8, alias, key)) break index;
            } else {
                try rebuilt.put(a, key, value);
                continue;
            };
            // The first hidden column holds the field's place.
            if (hidden == 0) try rebuilt.put(a, name, if (row.key) |index| answers[index] else .null);
        }
        row.row.object = rebuilt;
    }
}

const Failed = struct {
    /// Which distinct key it is about.
    key: usize,
    message: []const u8,
    /// Where within the joined value.
    rest: []const Value = &.{},
};

/// One document for the distinct keys, each asked once.
fn askJoin(operated: *Operated, use: engine.joins.Use, keys: []const []const Value, answers: []Value, failed: *std.ArrayListUnmanaged(Failed)) !void {
    const a = operated.a;
    const fields = try a.alloc(Field, keys.len);
    for (keys, fields, 0..) |key, *field, index|
        field.* = try engine.joins.request(a, use, key, try std.fmt.allocPrint(a, "f{d}", .{index}));

    const before = operated.errors.items.len;
    const answer = ask(operated, use.join.remote, fields) catch |err| blk: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // The rows are read, or written: only this field is lost.
        std.log.warn("remote join failed trace={s}: {t}", .{ pg_gql.pg_wire.trace.id(), err });
        break :blk null;
    };
    const explained = try a.alloc(bool, keys.len);
    @memset(explained, false);
    var general: ?[]const u8 = null;
    for (operated.errors.items[before..]) |item| {
        const message = item.object.get("message").?.string;
        const path = item.object.get("path") orelse {
            general = message;
            continue;
        };
        const steps = path.array.items;
        const index = keyOf(steps, keys.len) orelse {
            general = message;
            continue;
        };
        explained[index] = true;
        // Past the alias and the fields that only lead to the value.
        try failed.append(a, .{ .key = index, .message = message, .rest = if (steps.len > use.join.path.len) steps[use.join.path.len..] else &.{} });
    }
    operated.errors.shrinkRetainingCapacity(before);

    const reported = failed.items.len;
    const remote = &operated.remotes.items[use.join.remote];
    for (answers, 0..) |*out, index| {
        const alias = fields[index].responseKey();
        var found: ?Value = if (answer) |map| map.get(alias) else null;
        for (use.join.path[1..]) |step| {
            const inside = found orelse break;
            found = if (inside == .object) inside.object.get(step.name) else if (inside == .null) inside else null;
        }
        if (found) |value| out.* = try engine.remotes.answer(a, remote, use.field.selection_set, value);
        // A null nobody accounts for is a failure, not an answer.
        if (found == null and !explained[index]) try failed.append(a, .{ .key = index, .message = general orelse "remote request failed" });
    }
    // An error about no particular key is still the service's, and is said.
    if (general) |message| if (failed.items.len == reported) try failed.append(a, .{ .key = 0, .message = message });
}

/// The key an error path of the service is about: `f<index>` first.
fn keyOf(path: []const Value, count: usize) ?usize {
    if (path.len == 0 or path[0] != .string or !std.mem.startsWith(u8, path[0].string, "f")) return null;
    const index = std.fmt.parseInt(usize, path[0].string[1..], 10) catch return null;
    return if (index < count) index else null;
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
