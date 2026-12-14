//! Input validation webhooks (v2's `validate_input`): which hooks a mutation
//! root field must satisfy, what each is told, and what its answer means. The
//! caller makes the calls, before it takes a database connection.

const std = @import("std");
const schema = @import("schema");
const graphql_parser = @import("graphql_parser");

const Grant = schema.metadata.SelectGrant;
const Validation = schema.metadata.Validation;
const Value = std.json.Value;
pub const Grants = std.StringHashMapUnmanaged(Grant);

pub const max_timeout_seconds = 60;

/// Inputs and identities leave the process, so only over TLS or loopback.
pub fn secureUrl(url: []const u8) bool {
    for ([_][]const u8{ "https://", "http://127.0.0.1:", "http://localhost:", "http://[::1]:" }) |prefix| {
        if (std.mem.startsWith(u8, url, prefix)) return true;
    }
    return false;
}

/// A hook belongs to a write the grant gives, and says where and how to ask.
pub fn check(grant: Grant) error{InvalidGrant}!void {
    if (grant.insert_validation != null and grant.insert_columns == null) return error.InvalidGrant;
    if (grant.update_validation != null and grant.update_columns == null) return error.InvalidGrant;
    if (grant.delete_validation != null and !grant.allow_delete) return error.InvalidGrant;
    for ([_]?Validation{ grant.insert_validation, grant.update_validation, grant.delete_validation }) |declared| {
        const hook = declared orelse continue;
        if (!secureUrl(hook.url) or hook.timeout_seconds == 0 or hook.timeout_seconds > max_timeout_seconds) return error.InvalidGrant;
        if (!soundHeaders(hook.headers)) return error.InvalidGrant;
    }
}

/// Headers an outgoing call may carry: each named, with one source of a value.
pub fn soundHeaders(headers: []const Validation.Header) bool {
    for (headers) |header| {
        if ((header.value == null) == (header.value_from_env == null)) return false;
        if (header.name.len == 0) return false;
        // Otherwise metadata could send the server's own secrets anywhere.
        if (header.value_from_env) |name| if (name.len == 0 or std.mem.startsWith(u8, name, "PG")) return false;
        for (header.name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
        if (header.value) |value| if (std.mem.indexOfAny(u8, value, "\r\n") != null) return false;
    }
    return true;
}

pub const Call = struct {
    hook: Validation,
    /// The caller's own input: no presets.
    input: Value,
};

/// The hooks `field` must satisfy, in the order they are asked.
pub fn calls(arena: std.mem.Allocator, model: *const schema.SchemaModel, grants: *const Grants, field: graphql_parser.Field) anyerror![]const Call {
    var out: std.ArrayListUnmanaged(Call) = .empty;
    const one_row = std.mem.startsWith(u8, field.name, "insert_") and std.mem.endsWith(u8, field.name, "_one") and
        argument(field, "object") != null;
    const name = if (one_row) field.name[0 .. field.name.len - "_one".len] else field.name;
    const procedure = schema.resolveProcedure(model, name) catch return out.items;
    switch (procedure.kind) {
        .insert => {
            const rows = argument(field, if (one_row) "object" else "objects") orelse return out.items;
            var seen: usize = 0;
            try inserted(arena, model, grants, procedure.collection, try list(arena, rows), &out, &seen);
        },
        .update_where, .update_by_pk, .update_many => {
            const hook = (grants.get(procedure.collection) orelse return out.items).update_validation orelse return out.items;
            const input = if (procedure.kind == .update_many)
                try list(arena, argument(field, "updates") orelse return out.items)
            else
                try single(arena, try arguments(arena, field.arguments));
            try out.append(arena, .{ .hook = hook, .input = input });
        },
        .delete_where, .delete_by_pk => {
            const hook = (grants.get(procedure.collection) orelse return out.items).delete_validation orelse return out.items;
            var input = try arguments(arena, field.arguments);
            if (procedure.kind == .delete_by_pk) {
                var wrapped: std.json.ObjectMap = .empty;
                try wrapped.put(arena, "pk_columns", input);
                input = .{ .object = wrapped };
            }
            try out.append(arena, .{ .hook = hook, .input = try single(arena, input) });
        },
    }
    return out.items;
}

/// Whether writing through `operation`, a name such as `insert_album`, has a
/// hook. A write made where no hook can be asked must then be refused.
pub fn guards(model: *const schema.SchemaModel, grants: *const Grants, operation: []const u8) bool {
    const procedure = schema.resolveProcedure(model, operation) catch return false;
    const grant = grants.get(procedure.collection) orelse return false;
    return null != switch (procedure.kind) {
        .insert => grant.insert_validation,
        .update_where, .update_by_pk, .update_many => grant.update_validation,
        .delete_where, .delete_by_pk => grant.delete_validation,
    };
}

/// A table's rows, then the rows they carry for related tables.
fn inserted(
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    grants: *const Grants,
    collection: []const u8,
    rows: Value,
    out: *std.ArrayListUnmanaged(Call),
    seen: *usize,
) anyerror!void {
    // Planning has already bounded the depth and the number of rows.
    seen.* += 1;
    if (seen.* > 10_000) return error.UnsupportedArgumentValue;
    if (grants.get(collection)) |grant| {
        if (grant.insert_validation) |hook| try out.append(arena, .{ .hook = hook, .input = rows });
    }
    const relationships = model.relationships.get(collection) orelse return;
    var iterator = relationships.iterator();
    while (iterator.next()) |entry| {
        var nested: std.json.Array = .init(arena);
        for (rows.array.items) |row| {
            if (row != .object) continue;
            const carried = row.object.get(entry.key_ptr.*) orelse continue;
            if (carried != .object) continue;
            const data = carried.object.get("data") orelse continue;
            if (data == .array) try nested.appendSlice(data.array.items) else try nested.append(data);
        }
        if (nested.items.len != 0)
            try inserted(arena, model, grants, entry.value_ptr.target_collection, .{ .array = nested }, out, seen);
    }
}

fn argument(field: graphql_parser.Field, name: []const u8) ?graphql_parser.Value {
    for (field.arguments) |found| {
        if (std.mem.eql(u8, found.name, name)) return found.value;
    }
    return null;
}

fn arguments(arena: std.mem.Allocator, given: []const graphql_parser.Argument) anyerror!Value {
    var object: std.json.ObjectMap = .empty;
    for (given) |found| try object.put(arena, found.name, try graphql_parser.toJson(arena, found.value));
    return .{ .object = object };
}

fn single(arena: std.mem.Allocator, value: Value) !Value {
    var items: std.json.Array = .init(arena);
    try items.append(value);
    return .{ .array = items };
}

/// A list argument, which may have been written as its one element.
fn list(arena: std.mem.Allocator, value: graphql_parser.Value) anyerror!Value {
    const converted = try graphql_parser.toJson(arena, value);
    return if (converted == .array) converted else single(arena, converted);
}

pub const Verdict = union(enum) {
    allowed,
    /// The service's own words to the client.
    refused: []const u8,
    /// It answered, but not as the protocol says.
    invalid,
    /// Whether it answered at all.
    failed: bool,
};

/// What a hook's answer means, as under v2.
pub fn verdict(arena: std.mem.Allocator, status: u16, body: []const u8) Verdict {
    if (status == 200) return .allowed;
    if (status != 400) return .{ .failed = true };
    const answered = std.json.parseFromSliceLeaky(struct { message: []const u8 }, arena, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return .invalid;
    return .{ .refused = answered.message };
}

test "an answer is allowed, refused in the service's words, or a failure" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(verdict(arena, 200, "") == .allowed);
    try std.testing.expectEqualStrings("no", verdict(arena, 400, "{\"message\":\"no\",\"x\":1}").refused);
    try std.testing.expect(verdict(arena, 400, "\"no\"") == .invalid);
    try std.testing.expect(verdict(arena, 400, "{}") == .invalid);
    try std.testing.expect(verdict(arena, 204, "") == .failed);
    try std.testing.expect(verdict(arena, 500, "{\"message\":\"no\"}") == .failed);
}

test "a hook needs its write, a safe address and well-formed headers" {
    const hook: Validation = .{ .url = "https://check.example/v" };
    try check(.{ .collection = "t", .columns = &.{}, .insert_columns = &.{}, .insert_validation = hook });
    const refused = [_]Grant{
        .{ .collection = "t", .columns = &.{}, .insert_validation = hook },
        .{ .collection = "t", .columns = &.{}, .update_validation = hook },
        .{ .collection = "t", .columns = &.{}, .delete_validation = hook },
        .{ .collection = "t", .columns = &.{}, .allow_delete = true, .delete_validation = .{ .url = "http://check.example/v" } },
        .{ .collection = "t", .columns = &.{}, .allow_delete = true, .delete_validation = .{ .url = "https://a", .timeout_seconds = 61 } },
        .{ .collection = "t", .columns = &.{}, .allow_delete = true, .delete_validation = .{ .url = "https://a", .headers = &.{.{ .name = "x" }} } },
        .{ .collection = "t", .columns = &.{}, .allow_delete = true, .delete_validation = .{ .url = "https://a", .headers = &.{.{ .name = "x", .value_from_env = "PG_GQL_DB_PASSWORD" }} } },
        .{ .collection = "t", .columns = &.{}, .allow_delete = true, .delete_validation = .{ .url = "https://a", .headers = &.{.{ .name = "a b", .value = "v" }} } },
    };
    for (refused) |grant| try std.testing.expectError(error.InvalidGrant, check(grant));
}

test "hooks follow the write into composed roles and are refused inside a command" {
    const engine = @import("root.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows: schema.IntrospectionRows = .{
        .tables = &.{ .{ .schema_name = "public", .table_name = "list" }, .{ .schema_name = "public", .table_name = "item" } },
        .columns = &.{
            .{ .table_name = "list", .column_name = "id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "item", .column_name = "id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "item", .column_name = "list_id", .pg_type = "integer", .nullable = true },
        },
        .primary_keys = &.{ .{ .table_name = "list", .column_name = "id" }, .{ .table_name = "item", .column_name = "id" } },
        .foreign_keys = &.{.{ .constraint_name = "item_list_fk", .table_name = "item", .column_name = "list_id", .foreign_table_name = "list", .foreign_column_name = "id" }},
    };
    const metadata = try schema.metadata.parse(arena,
        \\{"version":1,"tables":["list","item"],"roles":[{"name":"editor","select":[
        \\ {"collection":"list","columns":["id"],"predicate":{},"insert_columns":["id"],"allow_delete":true,
        \\  "insert_validation":{"url":"https://check.example/list"}},
        \\ {"collection":"item","columns":["id","list_id"],"predicate":{},"insert_columns":["id"],
        \\  "insert_validation":{"url":"https://check.example/item"}}]}],
        \\ "inherited_roles":[{"name":"both","roles":["editor"]}]}
    );
    const project = try engine.compileProject(arena, rows, null, metadata);
    const role = project.roles.getPtr("both").?;
    const document = try graphql_parser.parse(arena,
        \\mutation { insert_list_one(object: {id: 1, item_by_list_id: {data: [{id: 2}, {id: 3}]}}) { id } }
    );
    const resolved = try @import("graphql_schema").resolveOperation(arena, &document, null, null, &project.types);
    const nested = resolved.root_fields[0];
    const found = try calls(arena, &project.model, &role.grants, nested);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("https://check.example/list", found[0].hook.url);
    try std.testing.expectEqual(@as(usize, 2), found[1].input.array.items.len);
    try std.testing.expect(guards(&project.model, &role.grants, "insert_item"));
    try std.testing.expect(!guards(&project.model, &role.grants, "delete_list"));

    const surface = engine.surface(&project.model, &project.types);
    const session: engine.Session = .{ .role = role, .claims = undefined };
    try std.testing.expectError(error.ValidatedWriteInCommand, surface.planWriteFn(arena, &project.model, &project.types, "mutation { insert_item_one(object: {id: 1}) { id } }", session));
}
