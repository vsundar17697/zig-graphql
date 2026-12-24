//! REST endpoints: a method and path bound to one stored GraphQL operation.
//! Compiled against the schema before serving, so a binding that cannot work is
//! refused at activation. A request supplies only variable values; it is then
//! planned and authorized like any other operation of its caller.

const std = @import("std");
const log = std.log.scoped(.engine);
const schema = @import("schema");
const graphql_schema = @import("graphql_schema");
const graphql_parser = @import("graphql_parser");
const engine = @import("root.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Declaration = schema.metadata.Endpoint;

/// Stored operations answer as resources and keep their shape within a
/// version. A write here has no receipt: a command does.
pub const prefix = "/api/v1/";
/// Segments beyond this match nothing.
const max_segments = 16;

pub const Error = error{
    InvalidEndpointName,
    DuplicateEndpoint,
    InvalidEndpointPath,
    InvalidEndpointMethod,
    InvalidEndpointDocument,
    /// Two endpoints could answer one request.
    AmbiguousEndpoint,
    /// A GET that writes, or a read that is not a GET.
    UnsafeEndpoint,
    InvalidEndpointSunset,
    /// The schema does not accept the operation.
    InvalidEndpoint,
    /// A path parameter without a scalar variable of the same name.
    EndpointParameter,
};

pub const Endpoint = struct {
    name: []const u8,
    method: std.http.Method,
    path: []const u8,
    query: []const u8,
    document: graphql_parser.Document,
    mutation: bool,
    /// Roles whose schema serves it, in name order. The operator always may.
    roles: []const []const u8 = &.{},
    /// The path as declared, `{name}` and all.
    declared: []const u8 = "",
    sunset: []const u8 = "",

    pub fn allows(self: *const Endpoint, role: []const u8) bool {
        for (self.roles) |allowed| if (std.mem.eql(u8, allowed, role)) return true;
        return false;
    }
};

fn isName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0]) or std.mem.startsWith(u8, name, "__")) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

fn isDate(text: []const u8) bool {
    if (text.len != 10) return false;
    for (text, 0..) |byte, index| {
        if (if (index == 4 or index == 7) byte != '-' else !std.ascii.isDigit(byte)) return false;
    }
    return true;
}

/// `/api/v1/a/{id}` as the matcher reads it, `/api/v1/a/:id`.
pub fn colons(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var segments = std.mem.splitScalar(u8, path, '/');
    var first = true;
    while (segments.next()) |segment| : (first = false) {
        if (!first) try out.append(arena, '/');
        if (engine.commands.parameter(segment)) |name|
            try out.print(arena, ":{s}", .{name})
        else
            try out.appendSlice(arena, segment);
    }
    return out.items;
}

fn checkPath(path: []const u8) Error!void {
    if (!std.mem.startsWith(u8, path, prefix)) return error.InvalidEndpointPath;
    var segments = std.mem.splitScalar(u8, path[prefix.len..], '/');
    var count: usize = 0;
    while (segments.next()) |segment| : (count += 1) {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.InvalidEndpointPath;
        if (segment[0] == ':') {
            if (!isName(segment[1..])) return error.InvalidEndpointPath;
            var earlier = std.mem.splitScalar(u8, path[prefix.len..], '/');
            for (0..count) |_| {
                if (std.mem.eql(u8, earlier.next().?, segment)) return error.InvalidEndpointPath;
            }
        } else for (segment) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "._-", byte) == null) return error.InvalidEndpointPath;
        }
    }
    if (count > max_segments) return error.InvalidEndpointPath;
}

pub fn overlaps(a: []const u8, b: []const u8) bool {
    var left = std.mem.splitScalar(u8, a, '/');
    var right = std.mem.splitScalar(u8, b, '/');
    while (true) {
        const x = left.next() orelse return right.next() == null;
        const y = right.next() orelse return false;
        const parameter = (x.len != 0 and x[0] == ':') or (y.len != 0 and y[0] == ':');
        if (!parameter and !std.mem.eql(u8, x, y)) return false;
    }
}

/// The variable's type without `!`, and whether a single value.
fn baseType(name: []const u8) struct { []const u8, bool } {
    const bare = std.mem.trimEnd(u8, name, "!");
    return .{ bare, bare.len != 0 and bare[0] != '[' };
}

/// A value that stands for any value of the type while compiling.
fn placeholder(arena: Allocator, types: *const graphql_schema.TypeSystem, type_name: []const u8) Allocator.Error!Value {
    const name, const single = baseType(type_name);
    if (!single) return .{ .array = .init(arena) };
    return named(arena, types, name, 0);
}

/// An input object holds what it requires, so that it is one.
fn named(arena: Allocator, types: *const graphql_schema.TypeSystem, name: []const u8, depth: usize) Allocator.Error!Value {
    const eql = std.mem.eql;
    for ([_][]const u8{ "smallint", "Int", "bigint", "numeric", "money" }) |number| {
        if (eql(u8, name, number)) return .{ .integer = 0 };
    }
    if (eql(u8, name, "Float") or eql(u8, name, "float8")) return .{ .float = 0.5 };
    if (eql(u8, name, "Boolean")) return .{ .bool = false };
    if (eql(u8, name, "uuid")) return .{ .string = "00000000-0000-0000-0000-000000000000" };
    if (types.get(name)) |definition| switch (definition) {
        .enum_ => |enumeration| if (enumeration.values.len != 0) return .{ .string = enumeration.values[0] },
        .input_object => |input| {
            var object: std.json.ObjectMap = .empty;
            // A type that requires itself has no value at all.
            if (depth < 8) for (input.fields) |field| {
                if (field.type != .non_null or field.default_value != null) continue;
                const required: Value = switch (field.type.non_null.*) {
                    .named => |inner| try named(arena, types, inner, depth + 1),
                    else => .{ .array = .init(arena) },
                };
                try object.put(arena, field.name, required);
            };
            return .{ .object = object };
        },
        // Only compiled, never read by PostgreSQL.
        .scalar => return .{ .string = "2000-01-01T00:00:00Z" },
        else => {},
    };
    return .{ .string = "x" };
}

/// Whether `types` accepts the operation with any values of its variables.
fn accepts(
    arena: Allocator,
    types: *const graphql_schema.TypeSystem,
    endpoint: *const Endpoint,
) Allocator.Error!?graphql_parser.ResolvedOperation {
    var values: std.json.ObjectMap = .empty;
    for (endpoint.document.operations[0].variable_definitions) |definition| {
        try values.put(arena, definition.name, try placeholder(arena, types, definition.type_name));
    }
    const coerced = graphql_schema.resolveOperation(arena, &endpoint.document, null, .{ .object = values }, types) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const resolved = graphql_schema.validateArguments(arena, coerced, types) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return resolved;
}

/// The operation as `types` accepts it, or null where they do not.
pub fn operationOf(arena: Allocator, types: *const graphql_schema.TypeSystem, endpoint: *const Endpoint) Allocator.Error!?graphql_parser.ResolvedOperation {
    return accepts(arena, types, endpoint);
}

/// One declaration, with the roles that may use it. It must work for someone:
/// the operator, or a role whose presets supply what the operator would have to.
pub fn check(
    arena: Allocator,
    model: *const schema.SchemaModel,
    types: *const graphql_schema.TypeSystem,
    roles: *const engine.Registry,
    declaration: Declaration,
) (Error || Allocator.Error)!Endpoint {
    if (declaration.name.len == 0 or declaration.name.len > 64) return error.InvalidEndpointName;
    const method: std.http.Method = for ([_]std.http.Method{ .GET, .POST, .PUT, .PATCH, .DELETE }) |candidate| {
        if (std.mem.eql(u8, @tagName(candidate), declaration.method)) break candidate;
    } else return error.InvalidEndpointMethod;
    const declared = try arena.dupe(u8, declaration.path);
    // `:name` is how the engine reads a parameter, not how one is declared.
    if (std.mem.indexOfScalar(u8, declared, ':') != null) return error.InvalidEndpointPath;
    const path = try colons(arena, declared);
    try checkPath(path);
    for ([_][]const u8{ "/api/v1/pages/", "/api/v1/objects/" }) |own| {
        if (std.mem.startsWith(u8, path, own)) return error.InvalidEndpointPath;
    }
    if (declaration.sunset.len != 0 and !isDate(declaration.sunset)) return error.InvalidEndpointSunset;

    const query = try arena.dupe(u8, declaration.query);
    const document = graphql_parser.parse(arena, query) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidEndpointDocument;
    if (document.operations.len != 1 or document.operations[0].operation_type == .subscription) return error.InvalidEndpointDocument;
    const mutation = document.operations[0].operation_type == .mutation;
    // The method says which: only a read is a GET.
    if (mutation == (method == .GET)) return error.UnsafeEndpoint;

    var endpoint: Endpoint = .{
        .name = try arena.dupe(u8, declaration.name),
        .method = method,
        .path = path,
        .declared = declared,
        .sunset = try arena.dupe(u8, declaration.sunset),
        .query = query,
        .document = document,
        .mutation = mutation,
    };

    var segments = std.mem.splitScalar(u8, endpoint.path[prefix.len..], '/');
    while (segments.next()) |segment| {
        if (segment[0] != ':') continue;
        const variable = for (document.operations[0].variable_definitions) |definition| {
            if (std.mem.eql(u8, definition.name, segment[1..])) break definition;
        } else return error.EndpointParameter;
        const name, const single = baseType(variable.type_name);
        if (!single) return error.EndpointParameter;
        if (types.get(name)) |definition| if (definition == .input_object) return error.EndpointParameter;
    }

    var accepted = try accepts(arena, types, &endpoint);
    var allowed: std.ArrayListUnmanaged([]const u8) = .empty;
    var iterator = roles.iterator();
    while (iterator.next()) |entry| {
        const found = try accepts(arena, &entry.value_ptr.type_system, &endpoint) orelse continue;
        try allowed.append(arena, entry.key_ptr.*);
        if (accepted == null) accepted = found;
    }
    std.mem.sort([]const u8, allowed.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    endpoint.roles = allowed.items;

    const roots = (accepted orelse return error.InvalidEndpoint).root_fields;
    // The answer is that one value, so there is one.
    if (roots.len != 1) return error.InvalidEndpointDocument;
    for (roots) |field| {
        // Introspection has its own route.
        if (std.mem.startsWith(u8, field.name, "__")) return error.InvalidEndpointDocument;
        if (!mutation) _ = graphql_parser.lowerRootField(arena, .query, field, model) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidEndpoint;
    }
    return endpoint;
}

pub fn compile(
    arena: Allocator,
    model: *const schema.SchemaModel,
    types: *const graphql_schema.TypeSystem,
    roles: *const engine.Registry,
    declarations: []const Declaration,
) (Error || Allocator.Error)![]const Endpoint {
    const out = try arena.alloc(Endpoint, declarations.len);
    for (declarations, out, 0..) |declaration, *endpoint, index| {
        errdefer log.warn("endpoint \"{s}\" was refused", .{declaration.name});
        endpoint.* = try check(arena, model, types, roles, declaration);
        for (out[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, endpoint.name)) return error.DuplicateEndpoint;
            if (earlier.method == endpoint.method and overlaps(earlier.path, endpoint.path)) return error.AmbiguousEndpoint;
            // A path names its parameters one way, whatever its methods:
            // OpenAPI cannot say both.
            if (renames(earlier.path, endpoint.path)) return error.AmbiguousEndpoint;
        }
    }
    return out;
}

/// The same path with a parameter under another name.
fn renames(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return false;
    var left = std.mem.splitScalar(u8, a, '/');
    var right = std.mem.splitScalar(u8, b, '/');
    while (left.next()) |x| {
        const y = right.next() orelse return false;
        const parameter = std.mem.startsWith(u8, x, ":");
        if (parameter != std.mem.startsWith(u8, y, ":")) return false;
        if (!parameter and !std.mem.eql(u8, x, y)) return false;
    }
    return right.next() == null;
}

/// The path of a request target matches the endpoint's, parameters included.
pub fn matches(endpoint: *const Endpoint, path: []const u8) bool {
    var declared = std.mem.splitScalar(u8, endpoint.path, '/');
    var requested = std.mem.splitScalar(u8, path, '/');
    while (true) {
        const expected = declared.next() orelse return requested.next() == null;
        const actual = requested.next() orelse return false;
        if (expected.len != 0 and expected[0] == ':') {
            if (actual.len == 0) return false;
        } else if (!std.mem.eql(u8, expected, actual)) return false;
    }
}

pub fn find(endpoints: []const Endpoint, method: std.http.Method, path: []const u8) ?*const Endpoint {
    for (endpoints) |*endpoint| {
        if (endpoint.method == method and matches(endpoint, path)) return endpoint;
    }
    return null;
}

pub const RequestError = error{ InvalidParameter, UnknownParameter, DuplicateParameter } || Allocator.Error;

fn decode(arena: Allocator, encoded: []const u8, plus_is_space: bool) RequestError![]const u8 {
    const raw = try arena.dupe(u8, encoded);
    if (plus_is_space) std.mem.replaceScalar(u8, raw, '+', ' ');
    const text = std.Uri.percentDecodeInPlace(raw);
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidParameter;
    return text;
}

/// A value from the URL, as the type the variable declares.
fn typed(arena: Allocator, type_name: []const u8, text: []const u8) RequestError!Value {
    const name, const single = baseType(type_name);
    if (!single) return error.InvalidParameter;
    const eql = std.mem.eql;
    if (eql(u8, name, "Int")) return .{ .integer = std.fmt.parseInt(i32, text, 10) catch return error.InvalidParameter };
    if (eql(u8, name, "Float")) {
        const number = std.fmt.parseFloat(f64, text) catch return error.InvalidParameter;
        if (!std.math.isFinite(number)) return error.InvalidParameter;
        return .{ .float = number };
    }
    if (eql(u8, name, "Boolean")) {
        if (eql(u8, text, "true")) return .{ .bool = true };
        if (eql(u8, text, "false")) return .{ .bool = false };
        return error.InvalidParameter;
    }
    // A place is GeoJSON, whose text can be nothing else.
    if (schema.isGeoScalar(name)) {
        const value = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return error.InvalidParameter;
        return if (value == .object) value else error.InvalidParameter;
    }
    // Strings, ids, enums and the scalars that accept text.
    return .{ .string = text };
}

fn typeOf(endpoint: *const Endpoint, name: []const u8) RequestError![]const u8 {
    for (endpoint.document.operations[0].variable_definitions) |definition| {
        if (std.mem.eql(u8, definition.name, name)) return definition.type_name;
    }
    return error.UnknownParameter;
}

fn put(arena: Allocator, out: *std.json.ObjectMap, name: []const u8, value: Value) RequestError!void {
    const entry = try out.getOrPut(arena, name);
    if (entry.found_existing) return error.DuplicateParameter;
    entry.value_ptr.* = value;
}

/// The operation's variables, from the path, the query string and a JSON body.
/// A name may arrive only once, and only if the operation declares it.
pub fn variables(
    arena: Allocator,
    endpoint: *const Endpoint,
    target: []const u8,
    body: ?std.json.ObjectMap,
) RequestError!std.json.ObjectMap {
    var out: std.json.ObjectMap = .empty;
    const query_start = std.mem.indexOfScalar(u8, target, '?');
    var expected = std.mem.splitScalar(u8, endpoint.path, '/');
    var actual = std.mem.splitScalar(u8, target[0 .. query_start orelse target.len], '/');
    while (expected.next()) |segment| {
        const value = actual.next() orelse return error.InvalidParameter;
        if (segment.len == 0 or segment[0] != ':') continue;
        const name = segment[1..];
        try put(arena, &out, name, try typed(arena, try typeOf(endpoint, name), try decode(arena, value, false)));
    }
    if (query_start) |start| {
        var pairs = std.mem.splitScalar(u8, target[start + 1 ..], '&');
        while (pairs.next()) |pair| {
            if (pair.len == 0) continue;
            const equals = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidParameter;
            const name = try decode(arena, pair[0..equals], true);
            const type_name = try typeOf(endpoint, name);
            try put(arena, &out, name, try typed(arena, type_name, try decode(arena, pair[equals + 1 ..], true)));
        }
    }
    if (body) |object| for (object.keys(), object.values()) |name, value| {
        _ = try typeOf(endpoint, name);
        try put(arena, &out, name, value);
    };
    return out;
}

test "paths match by segment and overlap is detected" {
    try checkPath("/api/v1/todo/:id/notes");
    for ([_][]const u8{ "/api/rest/todo", "/api/v1/", "/api/v1/a//b", "/api/v1/a/..", "/api/v1/:id/:id", "/api/v1/a b", "/api/v1/:1" }) |path|
        try std.testing.expectError(error.InvalidEndpointPath, checkPath(path));
    try std.testing.expect(overlaps("/api/v1/todo/:id", "/api/v1/todo/open"));
    try std.testing.expect(overlaps("/api/v1/:kind/1", "/api/v1/todo/:id"));
    try std.testing.expect(!overlaps("/api/v1/todo/:id", "/api/v1/todo"));
    try std.testing.expect(!overlaps("/api/v1/todo", "/api/v1/note"));
}
