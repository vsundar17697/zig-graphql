//! OpenAPI 3.1.1 for the native REST routes under `/api/v1/`, as one caller
//! sees them: typed commands, stored reads, cursor pages and objects by ID.
//! The same project and role give the same bytes. `breaking` compares two such
//! documents, which is what holds a version still.

const std = @import("std");
const schema = @import("schema");
const graphql_schema = @import("graphql_schema");
const graphql_parser = @import("graphql_parser");
const engine = @import("root.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;
const Types = graphql_schema.TypeSystem;
const TypeRef = graphql_schema.TypeRef;

pub const version = "v1";

/// A JSON value written as a Zig literal.
fn literal(arena: Allocator, anything: anytype) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, try std.json.Stringify.valueAlloc(arena, anything, .{}), .{ .allocate = .alloc_always });
}

fn object(arena: Allocator, entries: []const struct { []const u8, Value }) !Value {
    var out: Object = .empty;
    for (entries) |entry| try out.put(arena, entry[0], entry[1]);
    return .{ .object = out };
}

fn isName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

fn scalar(arena: Allocator, types: *const Types, name: []const u8) !Value {
    if (isName(&.{ "Int", "smallint" }, name)) return literal(arena, .{ .type = "integer", .format = "int32" });
    if (std.mem.eql(u8, name, "bigint")) return literal(arena, .{ .type = "integer", .format = "int64" });
    if (isName(&.{ "Float", "float8", "float4", "real", "numeric" }, name)) return literal(arena, .{ .type = "number" });
    if (std.mem.eql(u8, name, "Boolean")) return literal(arena, .{ .type = "boolean" });
    if (std.mem.eql(u8, name, "uuid")) return literal(arena, .{ .type = "string", .format = "uuid" });
    if (std.mem.eql(u8, name, "date")) return literal(arena, .{ .type = "string", .format = "date" });
    if (std.mem.eql(u8, name, "timestamptz")) return literal(arena, .{ .type = "string", .format = "date-time" });
    // No closed list: an enum can gain a value while this version is served.
    if (types.get(name)) |definition| if (definition == .enum_) return literal(arena, .{ .type = "string" });
    if (isName(&.{ "String", "ID", "text", "varchar", "bpchar", "citext", "name", "timestamp", "time", "timetz", "interval", "inet", "cidr", "macaddr", "bytea", "money", "oid", "ltree" }, name))
        return literal(arena, .{ .type = "string" });
    // `jsonb`, geometry and whatever else may be any JSON.
    return .{ .object = .empty };
}

/// `value`, or null.
fn nullable(arena: Allocator, value: Value) !Value {
    var out = value.object;
    if (out.get("type")) |kind| {
        if (kind != .string) return value;
        out = try out.clone(arena);
        try out.put(arena, "type", try literal(arena, [_][]const u8{ kind.string, "null" }));
        if (out.get("enum")) |values| {
            var more = try values.array.clone();
            try more.append(.null);
            try out.put(arena, "enum", .{ .array = more });
        }
        return .{ .object = out };
    }
    if (out.count() == 0) return value;
    return literal(arena, .{ .anyOf = .{ value, .{ .type = "null" } } });
}

/// The shape of a selected value: what the type says, narrowed to what was asked.
fn shape(arena: Allocator, types: *const Types, kind: TypeRef, selection: []const graphql_parser.Field) anyerror!Value {
    if (kind == .non_null) return required(arena, types, kind.non_null.*, selection);
    return nullable(arena, try required(arena, types, kind, selection));
}

fn required(arena: Allocator, types: *const Types, kind: TypeRef, selection: []const graphql_parser.Field) anyerror!Value {
    switch (kind) {
        .non_null => |inner| return required(arena, types, inner.*, selection),
        .list => |inner| return object(arena, &.{
            .{ "type", .{ .string = "array" } },
            .{ "items", try shape(arena, types, inner.*, selection) },
        }),
        .named => |name| {
            const definition = types.get(name) orelse return scalar(arena, types, name);
            if (!definition.isComposite()) return scalar(arena, types, name);
            var properties: Object = .empty;
            var keys = std.json.Array.init(arena);
            for (selection) |child| {
                const within = if (child.fragment_types.len == 0) definition else types.get(child.fragment_types[0]) orelse continue;
                const child_shape = if (std.mem.eql(u8, child.name, "__typename"))
                    try literal(arena, .{ .type = "string" })
                else for (within.selectable() orelse continue) |field| {
                    if (std.mem.eql(u8, field.name, child.name)) break try shape(arena, types, field.type, child.selection_set);
                } else continue;
                try properties.put(arena, child.responseKey(), child_shape);
                // Of an interface or a union, a fragment's fields are only some answers'.
                if (definition == .object or child.fragment_types.len == 0) try keys.append(.{ .string = child.responseKey() });
            }
            return object(arena, &.{
                .{ "type", .{ .string = "object" } },
                .{ "properties", .{ .object = properties } },
                .{ "required", .{ .array = keys } },
            });
        },
    }
}

/// Whether a field of a row is a value and not another row.
fn isColumn(types: *const Types, kind: TypeRef) bool {
    return switch (kind) {
        .non_null, .list => |inner| isColumn(types, inner.*),
        .named => |name| if (types.get(name)) |found| found == .scalar or found == .enum_ else false,
    };
}

/// Every column the caller sees of a table. None is required: `fields` narrows.
fn row(arena: Allocator, types: *const Types, table: []const u8) !Value {
    var properties: Object = .empty;
    for (types.get(table).?.object.fields) |field| {
        // A `jsonb` column takes a `path` argument and is a column all the same.
        if (isColumn(types, field.type))
            try properties.put(arena, field.name, try shape(arena, types, field.type, &.{}));
    }
    return object(arena, &.{
        .{ "title", .{ .string = table } },
        .{ "type", .{ .string = "object" } },
        .{ "properties", .{ .object = properties } },
    });
}

/// A value of the shape `kind` allows, to show what one looks like.
fn sample(arena: Allocator, kind: Value) anyerror!Value {
    if (get(kind, "oneOf") orelse get(kind, "anyOf")) |alternatives| return sample(arena, alternatives.array.items[0]);
    const named = get(kind, "type") orelse return .{ .object = .empty };
    const name = if (named == .string) named.string else named.array.items[0].string;
    if (std.mem.eql(u8, name, "integer")) return .{ .integer = 1 };
    if (std.mem.eql(u8, name, "number")) return .{ .float = 1.5 };
    if (std.mem.eql(u8, name, "boolean")) return .{ .bool = true };
    if (std.mem.eql(u8, name, "null")) return .null;
    if (std.mem.eql(u8, name, "array")) {
        var out = std.json.Array.init(arena);
        if (get(kind, "items")) |items| try out.append(try sample(arena, items));
        return .{ .array = out };
    }
    if (std.mem.eql(u8, name, "object")) {
        var out: Object = .empty;
        if (get(kind, "properties")) |properties| for (properties.object.keys(), properties.object.values()) |key, property| {
            try out.put(arena, key, try sample(arena, property));
        };
        return .{ .object = out };
    }
    if (get(kind, "contentMediaType") != null) return .{ .string = "{}" };
    const format = if (get(kind, "format")) |found| found.string else "";
    if (std.mem.eql(u8, format, "uuid")) return .{ .string = "00000000-0000-4000-8000-000000000001" };
    if (std.mem.eql(u8, format, "date")) return .{ .string = "2026-01-31" };
    if (std.mem.eql(u8, format, "date-time")) return .{ .string = "2026-01-31T12:00:00Z" };
    return .{ .string = "text" };
}

fn parameter(arena: Allocator, name: []const u8, in: []const u8, mandatory: bool, kind: Value) !Value {
    var out = try object(arena, &.{
        .{ "name", .{ .string = name } },
        .{ "in", .{ .string = in } },
        .{ "required", .{ .bool = mandatory } },
        .{ "schema", kind },
    });
    // Cursors, tags and IDs are the server's to make: an invented one misleads.
    if (std.mem.eql(u8, name, "Idempotency-Key"))
        try out.object.put(arena, "example", .{ .string = "00000000-0000-4000-8000-000000000001" })
    else if (!isName(&.{ "after", "before", "fields", "If-Match", "If-None-Match", engine.identity.column }, name))
        try out.object.put(arena, "example", try sample(arena, kind));
    return out;
}

fn jsonContent(arena: Allocator, kind: Value) !Value {
    return object(arena, &.{.{ "application/json", try object(arena, &.{ .{ "schema", kind }, .{ "example", try sample(arena, kind) } }) }});
}

fn json(arena: Allocator, description: []const u8, kind: Value) !Value {
    return object(arena, &.{
        .{ "description", .{ .string = description } },
        .{ "content", try jsonContent(arena, kind) },
    });
}

/// The success answer and every refusal `problem` answers for.
fn responses(arena: Allocator, status: u10, success: Value, refusals: []const []const u8) !Value {
    var out: Object = .empty;
    try out.put(arena, try std.fmt.allocPrint(arena, "{d}", .{status}), success);
    const problem = try literal(arena, .{ .@"$ref" = "#/components/responses/problem" });
    for (refusals) |code| try out.put(arena, code, problem);
    try out.put(arena, "default", problem);
    return .{ .object = out };
}

const Operation = struct { path: []const u8, method: []const u8, value: Value };

fn operation(arena: Allocator, id: []const u8, parameters: std.json.Array, body: ?Value, answers: Value, sunset: []const u8) !Value {
    var out: Object = .empty;
    try out.put(arena, "operationId", .{ .string = id });
    if (parameters.items.len != 0) try out.put(arena, "parameters", .{ .array = parameters });
    if (body) |value| try out.put(arena, "requestBody", value);
    try out.put(arena, "responses", answers);
    if (sunset.len != 0) {
        try out.put(arena, "deprecated", .{ .bool = true });
        try out.put(arena, "x-sunset", .{ .string = sunset });
    }
    return .{ .object = out };
}

fn command(arena: Allocator, types: *const Types, declared: *const engine.Command) !Operation {
    const rest = declared.rest.?;
    const reads = rest.method == .GET;
    var parameters = std.json.Array.init(arena);
    var properties: Object = .empty;
    var mandatory = std.json.Array.init(arena);
    for (declared.arguments) |argument| {
        const kind = try scalar(arena, types, @tagName(argument.type));
        var segments = std.mem.splitScalar(u8, rest.path, '/');
        const in_path = while (segments.next()) |segment| {
            if (engine.commands.parameter(segment)) |name| if (std.mem.eql(u8, name, argument.name)) break true;
        } else false;
        if (in_path) {
            try parameters.append(try parameter(arena, argument.name, "path", true, kind));
        } else if (reads) {
            try parameters.append(try parameter(arena, argument.name, "query", true, kind));
        } else {
            try properties.put(arena, argument.name, kind);
            try mandatory.append(.{ .string = argument.name });
        }
    }
    const effect = declared.kind == .command and rest.method == .POST;
    const guarded = rest.method == .PUT or rest.method == .DELETE;
    const string = try literal(arena, .{ .type = "string" });
    if (effect) try parameters.append(try parameter(arena, "Idempotency-Key", "header", true, string));
    if (guarded) try parameters.append(try parameter(arena, "If-Match", "header", true, string));
    if (rest.validator) try parameters.append(try parameter(arena, "If-None-Match", "header", false, string));

    const body: ?Value = if (properties.count() == 0) null else try object(arena, &.{
        .{ "required", .{ .bool = true } },
        .{ "content", try jsonContent(arena, try object(arena, &.{
            .{ "type", .{ .string = "object" } },
            .{ "properties", .{ .object = properties } },
            .{ "required", .{ .array = mandatory } },
            .{ "additionalProperties", .{ .bool = false } },
        })) },
    });

    var result: Object = .empty;
    var keys = std.json.Array.init(arena);
    for (declared.result) |field| {
        try result.put(arena, field.name, try scalar(arena, types, @tagName(field.type)));
        try keys.append(.{ .string = field.name });
    }
    const status: u10 = @backingInt(rest.status);
    var success: Object = if (status == 204)
        (try literal(arena, .{ .description = "Done" })).object
    else
        (try json(arena, "Done", try object(arena, &.{
            .{ "type", .{ .string = "object" } },
            .{ "properties", .{ .object = result } },
            .{ "required", .{ .array = keys } },
        }))).object;
    var headers: Object = .empty;
    if (rest.location.len != 0) try headers.put(arena, "Location", try literal(arena, .{ .schema = .{ .type = "string" } }));
    if (rest.validator) try headers.put(arena, "ETag", try literal(arena, .{ .schema = .{ .type = "string" } }));
    if (headers.count() != 0) try success.put(arena, "headers", .{ .object = headers });

    var refusals: std.ArrayListUnmanaged([]const u8) = .empty;
    try refusals.appendSlice(arena, &.{ "400", "401", "403" });
    if (std.mem.indexOfScalar(u8, rest.path, '{') != null) try refusals.append(arena, "404");
    if (effect) try refusals.append(arena, "409");
    if (guarded) try refusals.appendSlice(arena, &.{ "412", "428" });
    var answers = try responses(arena, status, .{ .object = success }, refusals.items);
    if (rest.validator) try answers.object.put(arena, "304", try literal(arena, .{ .description = "Unchanged" }));

    return .{
        .path = rest.path,
        .method = try std.ascii.allocLowerString(arena, @tagName(rest.method)),
        .value = try operation(arena, declared.name, parameters, body, answers, ""),
    };
}

/// A variable's type as written, `name` or `name!`, if a URL can carry it.
fn variable(arena: Allocator, types: *const Types, written: []const u8) !?Value {
    const name = std.mem.trimEnd(u8, written, "!");
    if (name.len == 0 or name[0] == '[') return null;
    if (types.get(name)) |definition| if (definition == .input_object) return null;
    return try scalar(arena, types, name);
}

/// What a JSON body may carry for a variable of type `kind`. Input types refer
/// to themselves, so past a few levels an object is just an object.
fn input(arena: Allocator, types: *const Types, kind: TypeRef, depth: usize) anyerror!Value {
    switch (kind) {
        .non_null => |inner| return input(arena, types, inner.*, depth),
        .list => |inner| return object(arena, &.{
            .{ "type", .{ .string = "array" } },
            .{ "items", try input(arena, types, inner.*, depth) },
        }),
        .named => |name| {
            const definition = types.get(name) orelse return scalar(arena, types, name);
            if (definition != .input_object) return scalar(arena, types, name);
            var properties: Object = .empty;
            var keys = std.json.Array.init(arena);
            if (depth < 2) for (definition.input_object.fields) |field| {
                try properties.put(arena, field.name, try input(arena, types, field.type, depth + 1));
                if (field.type == .non_null) try keys.append(.{ .string = field.name });
            };
            var out: Object = .empty;
            try out.put(arena, "type", .{ .string = "object" });
            if (properties.count() != 0) try out.put(arena, "properties", .{ .object = properties });
            if (keys.items.len != 0) try out.put(arena, "required", .{ .array = keys });
            return .{ .object = out };
        },
    }
}

/// A variable's type from how it is written, such as `[Int!]!`.
fn declaredRef(arena: Allocator, name: []const u8) !TypeRef {
    if (std.mem.endsWith(u8, name, "!")) {
        const inner = try arena.create(TypeRef);
        inner.* = try declaredRef(arena, name[0 .. name.len - 1]);
        return .{ .non_null = inner };
    }
    if (name.len >= 2 and name[0] == '[' and name[name.len - 1] == ']') {
        const inner = try arena.create(TypeRef);
        inner.* = try declaredRef(arena, name[1 .. name.len - 1]);
        return .{ .list = inner };
    }
    return .{ .named = name };
}

/// A route under `/api/v1/` bound to a stored operation.
fn stored(arena: Allocator, types: *const Types, endpoint: *const engine.endpoints.Endpoint) !?Operation {
    const resolved = try engine.endpoints.operationOf(arena, types, endpoint) orelse return null;
    const root = types.get((if (endpoint.mutation) types.mutation_type_name orelse return null else types.query_type_name)) orelse return null;
    const field = resolved.root_fields[0];
    const kind = for (root.object.fields) |candidate| {
        if (std.mem.eql(u8, candidate.name, field.name)) break candidate.type;
    } else return null;

    var parameters = std.json.Array.init(arena);
    var properties: Object = .empty;
    var needed = std.json.Array.init(arena);
    for (endpoint.document.operations[0].variable_definitions) |definition| {
        const marker = try std.fmt.allocPrint(arena, ":{s}", .{definition.name});
        var segments = std.mem.splitScalar(u8, endpoint.path, '/');
        const in_path = while (segments.next()) |segment| {
            if (std.mem.eql(u8, segment, marker)) break true;
        } else false;
        const mandatory = in_path or (std.mem.endsWith(u8, definition.type_name, "!") and definition.default_value == null);
        if (in_path or !endpoint.mutation) {
            const value = try variable(arena, types, definition.type_name) orelse continue;
            try parameters.append(try parameter(arena, definition.name, if (in_path) "path" else "query", mandatory, value));
        } else {
            try properties.put(arena, definition.name, try input(arena, types, try declaredRef(arena, definition.type_name), 0));
            if (mandatory) try needed.append(.{ .string = definition.name });
        }
    }
    const body: ?Value = if (properties.count() == 0) null else try object(arena, &.{
        .{ "required", .{ .bool = needed.items.len != 0 } },
        .{ "content", try jsonContent(arena, try object(arena, &.{
            .{ "type", .{ .string = "object" } },
            .{ "properties", .{ .object = properties } },
            .{ "required", .{ .array = needed } },
            .{ "additionalProperties", .{ .bool = false } },
        })) },
    });
    // A missing row is a 404, so the answer itself is never null.
    const success = try json(arena, if (endpoint.mutation) "Done" else "The resource", try required(arena, types, kind, field.selection_set));
    var answers = try responses(arena, 200, success, if (endpoint.mutation) &.{ "400", "401", "403", "404", "409" } else &.{ "400", "401", "403", "404" });
    if (endpoint.mutation and std.mem.startsWith(u8, field.name, "insert_"))
        try answers.object.put(arena, "204", try literal(arena, .{ .description = "The conflict clause wrote nothing" }));
    return .{
        .path = endpoint.declared,
        .method = try std.ascii.allocLowerString(arena, @tagName(endpoint.method)),
        .value = try operation(arena, endpoint.name, parameters, body, answers, endpoint.sunset),
    };
}

fn page(arena: Allocator, types: *const Types, table: []const u8) !Operation {
    const integer = try literal(arena, .{ .type = "integer", .minimum = 1, .maximum = engine.pages.max_size });
    const string = try literal(arena, .{ .type = "string" });
    const encoded = try literal(arena, .{ .type = "string", .contentMediaType = "application/json" });
    var parameters = std.json.Array.init(arena);
    for ([_]struct { []const u8, Value }{
        .{ "first", integer }, .{ "after", string },     .{ "last", integer },  .{ "before", string },
        .{ "where", encoded }, .{ "order_by", encoded }, .{ "fields", string },
    }) |entry| try parameters.append(try parameter(arena, entry[0], "query", false, entry[1]));
    const cursor = try literal(arena, .{ .type = [_][]const u8{ "string", "null" } });
    const answer = try object(arena, &.{
        .{ "type", .{ .string = "object" } },
        .{ "properties", try object(arena, &.{
            .{ "items", try object(arena, &.{ .{ "type", .{ .string = "array" } }, .{ "items", try row(arena, types, table) } }) },
            .{ "nextCursor", cursor },
            .{ "previousCursor", cursor },
        }) },
        .{ "required", try literal(arena, [_][]const u8{ "items", "nextCursor", "previousCursor" }) },
    });
    return .{
        .path = try std.fmt.allocPrint(arena, "/api/v1/pages/{s}", .{table}),
        .method = "get",
        .value = try operation(arena, try std.fmt.allocPrint(arena, "list_{s}_page", .{table}), parameters, null, try responses(arena, 200, try json(arena, "A page", answer), &.{ "400", "401", "403" }), ""),
    };
}

fn objects(arena: Allocator, types: *const Types, tables: []const []const u8) !Operation {
    var alternatives = std.json.Array.init(arena);
    for (tables) |table| try alternatives.append(try row(arena, types, table));
    var parameters = std.json.Array.init(arena);
    const string = try literal(arena, .{ .type = "string" });
    try parameters.append(try parameter(arena, engine.identity.column, "path", true, string));
    try parameters.append(try parameter(arena, "fields", "query", false, string));
    const success = try json(arena, "The object", try object(arena, &.{.{ "oneOf", .{ .array = alternatives } }}));
    return .{
        .path = "/api/v1/objects/{globalId}",
        .method = "get",
        .value = try operation(arena, "get_object", parameters, null, try responses(arena, 200, success, &.{ "400", "401", "403", "404" }), ""),
    };
}

fn sorted(arena: Allocator, names: []const []const u8) ![]const []const u8 {
    const out = try arena.dupe([]const u8, names);
    std.mem.sort([]const u8, out, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return out;
}

fn has(types: *const Types, root: []const u8) bool {
    const query = types.get(types.query_type_name) orelse return false;
    for (query.object.fields) |field| if (std.mem.eql(u8, field.name, root)) return true;
    return false;
}

/// The document for `role`, or with null for the operator.
pub fn document(arena: Allocator, project: *const engine.Project, role: ?[]const u8) !Value {
    var local = if (role) |name| (project.roles.getPtr(name) orelse return error.UnknownRole).type_system else project.types;
    // A database enum is a scalar of its own to GraphQL, and a string here.
    local.types = try local.types.clone(arena);
    var scalars = project.model.scalar_types.valueIterator();
    while (scalars.next()) |found| if (found.text_enum and local.types.contains(found.name))
        try local.types.put(arena, found.name, .{ .enum_ = .{ .name = found.name, .values = &.{} } });
    const types = &local;
    var operations: std.ArrayListUnmanaged(Operation) = .empty;
    for (project.commands.items) |published| {
        if (published.command.rest == null) continue;
        if (role) |name| if (!isName(published.command.roles, name)) continue;
        try operations.append(arena, try command(arena, types, published.command));
    }
    for (project.endpoints) |*endpoint| {
        if (role) |name| if (!endpoint.allows(name)) continue;
        if (try stored(arena, types, endpoint)) |found| try operations.append(arena, found);
    }
    for (project.pages) |table| {
        const root = try std.fmt.allocPrint(arena, "{s}" ++ engine.pages.suffix, .{table});
        if (has(types, root)) try operations.append(arena, try page(arena, types, table));
    }
    var identified: std.ArrayListUnmanaged([]const u8) = .empty;
    var collections = project.model.collections.keyIterator();
    while (collections.next()) |table| {
        const root = try std.fmt.allocPrint(arena, "{s}" ++ engine.identity.suffix, .{table.*});
        if (engine.identity.table(&project.model, root) != null and has(types, root)) try identified.append(arena, table.*);
    }
    if (identified.items.len != 0) try operations.append(arena, try objects(arena, types, try sorted(arena, identified.items)));

    std.mem.sort(Operation, operations.items, {}, struct {
        fn less(_: void, a: Operation, b: Operation) bool {
            return switch (std.mem.order(u8, a.path, b.path)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, a.method, b.method),
            };
        }
    }.less);
    var paths: Object = .empty;
    for (operations.items) |entry| {
        const item = try paths.getOrPut(arena, entry.path);
        if (!item.found_existing) item.value_ptr.* = .{ .object = .empty };
        try item.value_ptr.object.put(arena, entry.method, entry.value);
    }
    return object(arena, &.{
        .{ "openapi", .{ .string = "3.1.1" } },
        .{ "info", try literal(arena, .{ .title = "pg-gql application", .version = version, .@"x-role" = role orelse "admin" }) },
        .{ "paths", .{ .object = paths } },
        .{ "security", try std.json.parseFromSliceLeaky(Value, arena, "[{\"bearerAuth\":[]},{\"adminSecret\":[]}]", .{}) },
        .{ "components", try literal(arena, .{
            .securitySchemes = .{
                .bearerAuth = .{ .type = "http", .scheme = "bearer", .bearerFormat = "JWT" },
                .adminSecret = .{ .type = "apiKey", .in = "header", .name = "x-hasura-admin-secret" },
            },
            .responses = .{ .problem = .{
                .description = "Refused",
                .content = .{ .@"application/problem+json" = .{
                    .schema = .{ .@"$ref" = "#/components/schemas/problem" },
                    .example = .{ .type = "about:blank", .title = "Bad Request", .status = 400, .code = "bad_request", .requestId = "0123456789abcdef0123456789abcdef" },
                } },
            } },
            .schemas = .{ .problem = .{
                .type = "object",
                .properties = .{
                    .type = .{ .type = "string" },
                    .title = .{ .type = "string" },
                    .status = .{ .type = "integer" },
                    .code = .{ .type = "string" },
                    .detail = .{ .type = "string" },
                    .requestId = .{ .type = "string" },
                },
                .required = [_][]const u8{ "type", "title", "status", "code", "requestId" },
            } },
        }) },
    });
}

pub fn text(arena: Allocator, project: *const engine.Project, role: ?[]const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, try document(arena, project, role), .{ .whitespace = .indent_1 });
}

fn get(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

fn same(arena: Allocator, a: Value, b: Value) !bool {
    return std.mem.eql(u8, try std.json.Stringify.valueAlloc(arena, a, .{}), try std.json.Stringify.valueAlloc(arena, b, .{}));
}

/// The type names a schema allows; empty for any.
fn kinds(arena: Allocator, value: Value) ![]const []const u8 {
    const kind = get(value, "type") orelse return &.{};
    if (kind == .string) return arena.dupe([]const u8, &.{kind.string});
    const out = try arena.alloc([]const u8, kind.array.items.len);
    for (kind.array.items, out) |item, *name| name.* = item.string;
    return out;
}

const Direction = enum { request, response };

/// Whether a client written for `old` still works against `new`: a request it
/// sends is still taken, or a response it gets still has what it reads.
fn compatible(arena: Allocator, direction: Direction, old: Value, new: Value) anyerror!bool {
    if (get(old, "oneOf")) |alternatives| {
        const offered = get(new, "oneOf") orelse return false;
        for (alternatives.array.items) |before| {
            const title = get(before, "title").?.string;
            const after = for (offered.array.items) |candidate| {
                if (std.mem.eql(u8, get(candidate, "title").?.string, title)) break candidate;
            } else return false;
            if (!try compatible(arena, direction, before, after)) return false;
        }
        return true;
    }
    if (get(old, "anyOf") != null or get(new, "anyOf") != null) return same(arena, old, new);
    const before = try kinds(arena, old);
    const after = try kinds(arena, new);
    if ((before.len == 0) != (after.len == 0)) return false;
    // A request may widen what is taken; a response may only narrow.
    const narrow = if (direction == .request) before else after;
    const wide = if (direction == .request) after else before;
    for (narrow) |name| if (!isName(wide, name)) return false;
    if (get(old, "format")) |format| if (!try same(arena, format, get(new, "format") orelse .null)) return false;
    if (get(old, "enum") != null or get(new, "enum") != null) {
        const small = get(if (direction == .request) old else new, "enum") orelse return false;
        const large = get(if (direction == .request) new else old, "enum") orelse return direction == .response;
        for (small.array.items) |item| {
            for (large.array.items) |candidate| {
                if (try same(arena, item, candidate)) break;
            } else return false;
        }
    }
    if (get(old, "items")) |items| if (!try compatible(arena, direction, items, get(new, "items") orelse return false)) return false;
    if (get(old, "properties")) |properties| {
        const offered = get(new, "properties") orelse return false;
        for (properties.object.keys(), properties.object.values()) |name, property| {
            if (!try compatible(arena, direction, property, offered.object.get(name) orelse return false)) return false;
        }
    }
    if (direction == .request) if (get(new, "required")) |names| {
        // Something an old client does not send.
        const earlier = get(old, "required") orelse Value{ .array = .init(arena) };
        for (names.array.items) |name| {
            for (earlier.array.items) |candidate| {
                if (std.mem.eql(u8, candidate.string, name.string)) break;
            } else return false;
        }
    };
    return true;
}

fn content(value: Value) ?Value {
    const media = get(value, "content") orelse return null;
    return get(get(media, "application/json") orelse return null, "schema");
}

fn matching(parameters: []const Value, wanted: Value) ?Value {
    for (parameters) |candidate| {
        if (std.mem.eql(u8, get(candidate, "name").?.string, get(wanted, "name").?.string) and
            std.mem.eql(u8, get(candidate, "in").?.string, get(wanted, "in").?.string)) return candidate;
    }
    return null;
}

fn holds(arena: Allocator, old: Value, new: Value) !bool {
    const before: []const Value = if (get(old, "parameters")) |found| found.array.items else &.{};
    const after: []const Value = if (get(new, "parameters")) |found| found.array.items else &.{};
    for (before) |sent| {
        const taken = matching(after, sent) orelse return false;
        if (!try compatible(arena, .request, get(sent, "schema").?, get(taken, "schema").?)) return false;
    }
    for (after) |needed| {
        if (!get(needed, "required").?.bool) continue;
        const sent = matching(before, needed) orelse return false;
        if (!get(sent, "required").?.bool) return false;
    }
    const old_body = if (get(old, "requestBody")) |body| content(body) else null;
    const new_body = if (get(new, "requestBody")) |body| content(body) else null;
    if ((old_body == null) != (new_body == null)) return false;
    if (old_body) |body| if (!try compatible(arena, .request, body, new_body.?)) return false;

    const answers = get(old, "responses").?.object;
    for (answers.keys(), answers.values()) |status, answer| {
        if (status.len != 3 or status[0] != '2') continue;
        const offered = get(get(new, "responses").?, status) orelse return false;
        if (content(answer)) |expected| if (!try compatible(arena, .response, expected, content(offered) orelse return false)) return false;
    }
    return true;
}

/// The operations of `old` that `new` no longer serves to an old client, as
/// "METHOD path". One whose `x-sunset` date is `today` or earlier may go.
pub fn breaking(arena: Allocator, old: Value, new: Value, today: []const u8) ![]const []const u8 {
    var found: std.ArrayListUnmanaged([]const u8) = .empty;
    const paths = get(old, "paths") orelse return error.NotOpenApi;
    const offered = get(new, "paths") orelse return error.NotOpenApi;
    for (paths.object.keys(), paths.object.values()) |path, item| {
        for (item.object.keys(), item.object.values()) |method, before| {
            if (get(before, "x-sunset")) |sunset| if (std.mem.order(u8, sunset.string, today) != .gt) continue;
            const after = if (offered.object.get(path)) |later| get(later, method) else null;
            if (after == null or !try holds(arena, before, after.?))
                try found.append(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ try std.ascii.allocUpperString(arena, method), path }));
        }
    }
    return found.items;
}

/// `seconds` since the epoch as `YYYY-MM-DD`, UTC.
pub fn date(arena: Allocator, seconds: i64) ![]const u8 {
    const day = (std.time.epoch.EpochSeconds{ .secs = @intCast(@max(seconds, 0)) }).getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ day.year, month.month.numeric(), @as(u32, month.day_index) + 1 });
}

test "openapi: what an old client relies on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base =
        \\{"paths":{"/api/v1/a/{id}":{"get":{
        \\ "parameters":[{"name":"id","in":"path","required":true,"schema":{"type":"integer"}}],
        \\ "responses":{"200":{"content":{"application/json":{"schema":{"type":"object",
        \\  "properties":{"name":{"type":"string"},"kind":{"type":"string","enum":["a","b"]}}}}}}}}}}}
    ;
    const parse = struct {
        fn call(gpa: Allocator, source: []const u8) !Value {
            return std.json.parseFromSliceLeaky(Value, gpa, source, .{});
        }
    }.call;
    const changed = struct {
        fn call(gpa: Allocator, from: []const u8, needle: []const u8, to: []const u8) ![]const []const u8 {
            const after = try std.mem.replaceOwned(u8, gpa, from, needle, to);
            try std.testing.expect(!std.mem.eql(u8, after, from));
            return breaking(gpa, try parse(gpa, from), try parse(gpa, after), "2026-06-01");
        }
    }.call;
    try std.testing.expectEqual(0, (try breaking(a, try parse(a, base), try parse(a, base), "2026-06-01")).len);
    // Removed, retyped, made nullable or newly demanded.
    for ([_][2][]const u8{
        .{ "\"name\":{\"type\":\"string\"},", "" },
        .{ "\"name\":{\"type\":\"string\"}", "\"name\":{\"type\":\"integer\"}" },
        .{ "\"name\":{\"type\":\"string\"}", "\"name\":{\"type\":[\"string\",\"null\"]}" },
        .{ "[\"a\",\"b\"]", "[\"a\",\"b\",\"c\"]" },
        .{ "\"schema\":{\"type\":\"integer\"}}]", "\"schema\":{\"type\":\"string\"}}]" },
        .{ "\"schema\":{\"type\":\"integer\"}}]", "\"schema\":{\"type\":\"integer\"}},{\"name\":\"q\",\"in\":\"query\",\"required\":true,\"schema\":{}}]" },
        .{ "/api/v1/a/{id}", "/api/v1/b/{id}" },
    }) |edit| try std.testing.expectEqual(1, (try changed(a, base, edit[0], edit[1])).len);
    // Added, or narrowed in a response: an old client is unaffected.
    for ([_][2][]const u8{
        .{ "\"name\":{\"type\":\"string\"}", "\"more\":{},\"name\":{\"type\":\"string\"}" },
        .{ "[\"a\",\"b\"]", "[\"a\"]" },
        .{ "\"schema\":{\"type\":\"integer\"}}]", "\"schema\":{\"type\":\"integer\"}},{\"name\":\"q\",\"in\":\"query\",\"required\":false,\"schema\":{}}]" },
    }) |edit| try std.testing.expectEqual(0, (try changed(a, base, edit[0], edit[1])).len);
    // A route past its sunset may be removed; one before it may not.
    const retiring = try std.mem.replaceOwned(u8, a, base, "\"get\":{", "\"get\":{\"x-sunset\":\"2026-03-01\",");
    const empty = try parse(a, "{\"paths\":{}}");
    try std.testing.expectEqual(0, (try breaking(a, try parse(a, retiring), empty, "2026-03-01")).len);
    try std.testing.expectEqual(1, (try breaking(a, try parse(a, retiring), empty, "2026-02-28")).len);
    try std.testing.expectEqualStrings("2024-02-29", try date(a, 1709164800));
}
