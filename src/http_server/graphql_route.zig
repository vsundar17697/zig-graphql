//! `/v1/graphql`: the real-client-compatible surface, distinct from the
//! NDC-native `/query`/`/mutation` (see docs/decisions/0014-graphql-post-endpoint.md).
//! Reuses the existing parse -> resolve -> lower -> executor pipeline per
//! root field and reshapes NDC's JSON into `{"data": ..., "errors": [...]}`
//! via `graphql_schema/envelope.zig` -- a pure post-processing pass, so
//! `/query`/`/mutation` stay byte-exact and untouched.

const std = @import("std");
const pg_gql = @import("pg_gql");
const routes = @import("routes.zig");
const rest_route = @import("rest_route.zig");
const graphql_media = @import("graphql_media.zig");
const Media = graphql_media.Media;
const engine = pg_gql.engine;
const session_headers = @import("session_headers.zig");

/// Bundles what every request needs. `pool` is a lease source (see
/// docs/decisions/0015-connection-pool.md) -- every handler acquires exactly
/// one lease per request and releases it once at the end, marking it broken
/// if any operation on it hit anything other than a clean SQL-level error.
pub const ServerContext = struct {
    pool: *pg_gql.pg_wire.Pool,
    metrics: *@import("metrics.zig").Metrics,
    schema_model: *const pg_gql.schema.SchemaModel,
    type_system: *const pg_gql.graphql_schema.TypeSystem,
    admin_secret: ?@import("admin_auth.zig").Secrets = null,
    roles: engine.Registry = .{},
    anonymous_role: ?*const engine.Role = null,
    commands: engine.Commands = .{},
    endpoints: []const engine.endpoints.Endpoint = &.{},
    documents: engine.persisted.Documents = .empty,
    /// A batch stops executing once its answers reach this many bytes.
    batch_response_limit: usize = 32 * 1024 * 1024,
    routes: []const Route = &.{},
    /// Non-null requires a signed identity and a pinned tenant.
    tenancy: ?*const engine.tenancy.Tenancy = null,
    /// False serves REST bindings only.
    graphql: bool = true,
    jwt: ?@import("jwt.zig").Config = null,
    auth_hook: ?@import("auth_hook.zig").Config = null,
    surface: enum { public, management } = .public,
    /// Comma-separated, validated at startup. Empty serves no browser origin.
    cors_origins: []const u8 = "",
    /// Loopback-only, unauthenticated local development.
    dev_mode: bool = false,
    /// From arrival to the last database answer.
    request_timeout_ms: i64 = 30 * std.time.ms_per_s,
    /// How long a command's idempotency receipt is kept.
    receipt_seconds: u32 = 24 * 60 * 60,
    /// Set for a loopback-bound management listener.
    open_metrics: bool = false,
};

const Session = engine.Session;

/// An application's own handler on the public listener.
pub const Route = struct {
    method: std.http.Method,
    /// Matched exactly, without the query string.
    path: []const u8,
    context: ?*anyopaque = null,
    handler: *const fn (*RouteContext) anyerror!void,
};

pub const RouteContext = struct {
    arena: std.mem.Allocator,
    context: ?*anyopaque,
    target: []const u8,
    headers: []const std.http.Header,
    /// At most 64 KiB.
    body: []const u8,
    request: *std.http.Server.Request,
    respondFn: *const fn (*std.http.Server.Request, []const u8, std.http.Server.Request.RespondOptions) std.http.Server.Request.ExpectContinueError!void,
    responded: bool = false,

    /// Answers the request. Call at most once.
    pub fn respond(self: *RouteContext, status: std.http.Status, content_type: []const u8, content: []const u8) !void {
        std.debug.assert(!self.responded);
        self.responded = true;
        try self.respondFn(self.request, content, .{
            .status = status,
            .extra_headers = &.{.{ .name = "content-type", .value = content_type }},
        });
    }
};

pub const Access = struct {
    role: *const engine.Role,
    signed_claims: ?std.json.ObjectMap = null,
    tenant: ?engine.tenancy.Pinned = null,
};

/// A request also ends within the time its tenant placement may be relied on.
pub fn requestTimeout(ctx: *const ServerContext, access: ?Access) i64 {
    const limit: i64 = ctx.request_timeout_ms;
    const scoped = access orelse return limit;
    return if (scoped.tenant) |pinned| @min(limit, pinned.valid_ms) else limit;
}

/// Requests in one batch.
pub const max_batch = 10;

/// Where an operation's answer goes: the response, or its place in a batch.
const Reply = struct {
    request: *std.http.Server.Request,
    media: Media,
    gzip: bool = false,
    slot: ?*std.json.Value = null,
};

pub fn handle(allocator: std.mem.Allocator, io: std.Io, request: *std.http.Server.Request, ctx: *const ServerContext, access: ?Access) !void {
    const deadline = pg_gql.pg_wire.monotonicMs() + requestTimeout(ctx, access);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const media = graphql_media.negotiate(request) orelse return routes.respondJson(
        request,
        "{\"errors\":[{\"message\":\"no supported GraphQL response media type is acceptable\"}]}",
        .not_acceptable,
    );
    // Read now: header memory is invalid once the body has been read.
    const reply: Reply = .{ .request = request, .media = media, .gzip = graphql_media.acceptsGzip(request) };

    const session: ?Session = if (access) |scoped| .{
        .role = scoped.role,
        .tenant = scoped.tenant,
        .claims = if (scoped.signed_claims) |claims|
            .{ .signed = claims }
        else
            .{ .headers = session_headers.collectHeaders(a, request, scoped.role) catch |err|
                return respondRequestError(reply, a, .bad_request, try errMessage(a, "invalid session headers", err)) },
    } else null;
    const work: Work = .{ .a = a, .io = io, .ctx = ctx, .session = session, .deadline = deadline };

    if (request.head.method == .GET) {
        const parameters = parseGetParameters(a, request.head.target) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return respondRequestError(reply, a, .bad_request, try errMessage(a, "invalid GraphQL request parameters", err)),
        };
        return execute(work, reply, parameters, true);
    }
    if (!hasJsonContentType(request)) return routes.respondJson(
        request,
        "{\"errors\":[{\"message\":\"GraphQL POST requires application/json encoded as UTF-8\"}]}",
        .unsupported_media_type,
    );
    if (hasContentEncoding(request)) return routes.respondJson(
        request,
        "{\"errors\":[{\"message\":\"send the request body without Content-Encoding\"}]}",
        .unsupported_media_type,
    );
    const parsed = try routes.readJsonBody(a, request) orelse return;
    switch (parsed.value) {
        .object => |object| return execute(work, reply, object, false),
        .array => |entries| return executeBatch(work, reply, entries.items),
        else => return respondRequestError(reply, a, .bad_request, "request body must be a JSON object"),
    }
}

const Work = struct {
    a: std.mem.Allocator,
    io: std.Io,
    ctx: *const ServerContext,
    session: ?Session,
    deadline: i64,
};

/// Runs each entry in order, each in its own transaction, and answers in the
/// same order. One entry's errors stay in its place.
fn executeBatch(work: Work, reply: Reply, entries: []const std.json.Value) !void {
    const a = work.a;
    if (entries.len == 0 or entries.len > max_batch)
        return respondRequestError(reply, a, .bad_request, try std.fmt.allocPrint(a, "a batch holds 1 to {d} requests", .{max_batch}));
    if (work.session) |scoped| if (scoped.role.controls.limits.batch) |limit| if (entries.len > limit)
        return respondRequestError(reply, a, .bad_request, try std.fmt.allocPrint(a, "a batch holds 1 to {d} requests", .{limit}));
    if (routes.idempotency_key != null) return respondRequestError(reply, a, .bad_request, "an Idempotency-Key covers one request");
    // All shapes first: a malformed batch runs nothing.
    for (entries) |entry| if (entry != .object)
        return respondRequestError(reply, a, .bad_request, "every batch entry must be a JSON object");

    var body: std.ArrayListUnmanaged(u8) = .empty;
    try body.append(a, '[');
    for (entries, 0..) |entry, index| {
        var slot: std.json.Value = .null;
        var one = reply;
        one.slot = &slot;
        if (body.items.len >= work.ctx.batch_response_limit) {
            try respondRequestError(one, a, .ok, "not run: the batch response limit was reached; send this request alone");
        } else try execute(work, one, entry.object, false);
        if (index != 0) try body.append(a, ',');
        try body.appendSlice(a, try std.json.Stringify.valueAlloc(a, slot, .{}));
    }
    try body.append(a, ']');
    return write(reply, a, .ok, "application/json", body.items);
}

/// The hash a request names, if it names one.
fn persistedHash(parameters: std.json.ObjectMap) error{InvalidPersistedQuery}!?[]const u8 {
    const extensions = parameters.get("extensions") orelse return null;
    if (extensions != .object) return null;
    const persisted = extensions.object.get("persistedQuery") orelse return null;
    if (persisted != .object) return error.InvalidPersistedQuery;
    const version = persisted.object.get("version") orelse return error.InvalidPersistedQuery;
    const hash = persisted.object.get("sha256Hash") orelse return error.InvalidPersistedQuery;
    if (version != .integer or version.integer != 1 or hash != .string or hash.string.len != 64)
        return error.InvalidPersistedQuery;
    return hash.string;
}

fn execute(work: Work, reply: Reply, parameters: std.json.ObjectMap, is_get: bool) !void {
    const a = work.a;
    const ctx = work.ctx;
    const session = work.session;
    const media = reply.media;

    if (session) |scoped| if (!scoped.role.controls.admit(pg_gql.pg_wire.monotonicMs()))
        return respondCodedError(reply, a, .too_many_requests, "rate-limit-exceeded", "rate limit exceeded");
    if (parameters.get("extensions")) |value| {
        if (value != .object and value != .null)
            return respondRequestError(reply, a, .bad_request, "\"extensions\" must be an object");
    }
    const named = persistedHash(parameters) catch
        return respondRequestError(reply, a, .bad_request, "\"persistedQuery\" needs version 1 and a sha256Hash");
    const query_text = if (parameters.get("query")) |value| blk: {
        if (value != .string) return respondRequestError(reply, a, .bad_request, "\"query\" must be a string");
        if (named) |hash| if (!std.mem.eql(u8, hash, &engine.persisted.hash(value.string)))
            return respondRequestError(reply, a, .bad_request, "provided sha does not match query");
        break :blk value.string;
    } else blk: {
        const hash = named orelse return respondRequestError(reply, a, .bad_request, "missing \"query\"");
        break :blk ctx.documents.get(hash) orelse return respondUnknownDocument(reply, a);
    };
    const operation_name: ?[]const u8 = if (parameters.get("operationName")) |v| switch (v) {
        .string => |s| s,
        .null => null,
        else => return respondRequestError(reply, a, .bad_request, "\"operationName\" must be a string"),
    } else null;
    const variables: ?std.json.Value = if (parameters.get("variables")) |value| switch (value) {
        .object => value,
        .null => null,
        else => return respondRequestError(reply, a, .bad_request, "\"variables\" must be an object"),
    } else null;

    const document = pg_gql.graphql_parser.parse(a, query_text) catch |err| {
        // v2 reports a directive it does not accept as a validation failure.
        const code = if (err == error.UnknownDirective or err == error.DuplicateDirective) "validation-failed" else "parse-failed";
        return respondCodedError(reply, a, if (media != .legacy) .bad_request else .ok, code, try errMessage(a, "invalid GraphQL syntax", err));
    };
    const refused: std.http.Status = if (media != .legacy) .bad_request else .ok;
    if (session) |scoped| if (!try scoped.role.controls.allows(a, &document))
        return respondCodedError(reply, a, refused, "validation-failed", "query is not allowed");
    if (is_get) {
        const operation = pg_gql.graphql_parser.selectOperation(&document, operation_name) catch |err| {
            return respondCodedError(reply, a, if (media != .legacy) .unprocessable_entity else .ok, "validation-failed", try errMessage(a, "failed to select operation", err));
        };
        if (operation.operation_type == .mutation) {
            return routes.methodNotAllowed(reply.request, "{\"errors\":[{\"message\":\"GraphQL mutations require POST\"}]}", "POST, OPTIONS");
        }
    }
    const inputs = if (session) |scoped| &scoped.role.type_system else ctx.type_system;
    const coerced = pg_gql.graphql_schema.resolveOperation(a, &document, operation_name, variables, inputs) catch |err| {
        // GraphQL over HTTP asks for 400 when variables cannot be coerced.
        return respondCodedError(reply, a, if (media != .legacy) .bad_request else .ok, "validation-failed", try errMessage(a, "failed to resolve operation", err));
    };

    const resolved = pg_gql.graphql_schema.validateArguments(a, coerced, inputs) catch |err| {
        return respondCodedError(reply, a, if (media != .legacy) .unprocessable_entity else .ok, "validation-failed", try errMessage(a, "invalid GraphQL selection", err));
    };

    if (session) |scoped| if (scoped.role.controls.check(resolved.root_fields)) |refusal|
        return respondCodedError(reply, a, refused, "validation-failed", refusalMessage(refusal));
    if (resolved.operation_type == .mutation)
        return handleMutationOperation(a, work.io, reply, ctx, resolved.root_fields, session, work.deadline, false);
    // Registered queries run like commands, in one read-only transaction.
    var operations: usize = 0;
    for (resolved.root_fields) |field| operations += @intFromBool(ctx.commands.field(field.name) != null);
    if (operations > 0) {
        if (operations != resolved.root_fields.len) return respondRequestError(reply, a, planStatus(media, error.Mixed), "registered queries cannot be combined with other root fields");
        return handleMutationOperation(a, work.io, reply, ctx, resolved.root_fields, session, work.deadline, true);
    }
    return handleQueryOperation(a, work.io, reply, ctx, resolved.root_fields, session, work.deadline);
}

fn refusalMessage(refusal: engine.controls.Controls.Refusal) []const u8 {
    return switch (refusal) {
        .introspection => "introspection is disabled for this role",
        .depth => "the query is deeper than the role's limit",
        .nodes => "the query selects more fields than the role's limit",
    };
}

/// The wording and code persisted-query clients retry on.
fn respondUnknownDocument(reply: Reply, a: std.mem.Allocator) !void {
    const envelope = try pg_gql.graphql_schema.buildRequestErrorEnvelope(a, "PersistedQueryNotFound");
    var extensions: std.json.ObjectMap = .empty;
    try extensions.put(a, "code", .{ .string = "PERSISTED_QUERY_NOT_FOUND" });
    try envelope.object.get("errors").?.array.items[0].object.put(a, "extensions", .{ .object = extensions });
    return respondEnvelope(reply, a, if (reply.media == .graphql) .bad_request else .ok, envelope);
}

fn hasContentEncoding(request: *std.http.Server.Request) bool {
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "content-encoding") and
            !std.ascii.eqlIgnoreCase(std.mem.trim(u8, header.value, " \t"), "identity")) return true;
    }
    return false;
}

pub fn hasJsonContentType(request: *std.http.Server.Request) bool {
    var headers = request.iterateHeaders();
    var seen = false;
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "content-type")) continue;
        if (seen) return false;
        seen = true;

        var parts = std.mem.splitScalar(u8, header.value, ';');
        const media_type = std.mem.trim(u8, parts.first(), " \t");
        if (!std.ascii.eqlIgnoreCase(media_type, "application/json")) return false;

        var charset_seen = false;
        while (parts.next()) |part| {
            const equals = std.mem.indexOfScalar(u8, part, '=') orelse return false;
            const name = std.mem.trim(u8, part[0..equals], " \t");
            if (!std.ascii.eqlIgnoreCase(name, "charset")) continue;
            if (charset_seen) return false;
            charset_seen = true;
            const charset = std.mem.trim(u8, part[equals + 1 ..], " \t");
            if (!std.ascii.eqlIgnoreCase(charset, "utf-8") and
                !std.ascii.eqlIgnoreCase(charset, "\"utf-8\"")) return false;
        }
    }
    return seen;
}

fn decodeFormComponent(a: std.mem.Allocator, encoded: []const u8) ![]const u8 {
    const buffer = try a.dupe(u8, encoded);
    for (buffer, 0..) |*byte, index| {
        switch (byte.*) {
            '+' => byte.* = ' ',
            '%' => {
                if (index + 2 >= buffer.len or !std.ascii.isHex(buffer[index + 1]) or
                    !std.ascii.isHex(buffer[index + 2])) return error.InvalidPercentEscape;
            },
            else => {},
        }
    }
    const decoded = std.Uri.percentDecodeInPlace(buffer);
    if (!std.unicode.utf8ValidateSlice(decoded)) return error.InvalidUtf8;
    return decoded;
}

fn parseGetParameters(a: std.mem.Allocator, target: []const u8) !std.json.ObjectMap {
    var parameters: std.json.ObjectMap = .empty;
    const start = std.mem.indexOfScalar(u8, target, '?') orelse return parameters;
    var pairs = std.mem.splitScalar(u8, target[start + 1 ..], '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        const name = try decodeFormComponent(a, pair[0..equals]);
        const query = std.mem.eql(u8, name, "query");
        const operation_name = std.mem.eql(u8, name, "operationName");
        const json_parameter = std.mem.eql(u8, name, "variables") or std.mem.eql(u8, name, "extensions");
        if (!query and !operation_name and !json_parameter) continue;
        if (parameters.contains(name)) return error.DuplicateParameter;
        const raw = if (equals == pair.len) "" else pair[equals + 1 ..];
        const value = try decodeFormComponent(a, raw);
        const parsed: std.json.Value = if (query)
            .{ .string = value }
        else if (value.len == 0)
            .null
        else if (operation_name)
            .{ .string = value }
        else blk: {
            const json = try pg_gql.ndc_ir.numbers.parse(a, value);
            if (json != .object) return error.InvalidParameterType;
            break :blk json;
        };
        try parameters.put(a, name, parsed);
    }
    return parameters;
}

fn respondConnectionError(reply: Reply, allocator: std.mem.Allocator, err: anyerror) !void {
    const message = try errMessage(allocator, "no database connection available", err);
    return respondRequestError(reply, allocator, if (reply.media == .graphql) .service_unavailable else .ok, message);
}

fn errMessage(a: std.mem.Allocator, prefix: []const u8, err: anyerror) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}: {t}", .{ prefix, err });
}

fn isIntrospectionField(field: pg_gql.graphql_parser.Field) bool {
    return std.mem.startsWith(u8, field.name, "__");
}

fn handleQueryOperation(
    a: std.mem.Allocator,
    io: std.Io,
    reply: Reply,
    ctx: *const ServerContext,
    root_fields: []const pg_gql.graphql_parser.Field,
    session: ?Session,
    deadline: i64,
) !void {
    var data_fields: std.ArrayListUnmanaged(pg_gql.graphql_parser.Field) = .empty;
    var introspection_fields: std.ArrayListUnmanaged(pg_gql.graphql_parser.Field) = .empty;
    for (root_fields) |field| {
        if (isIntrospectionField(field)) try introspection_fields.append(a, field) else try data_fields.append(a, field);
    }

    const queries = try a.alloc(pg_gql.ndc_ir.Query, data_fields.items.len);
    for (data_fields.items, queries) |field, *query| {
        query.* = engine.planRead(a, ctx.schema_model, field, session) catch |err| {
            return respondPlanError(reply, a, err);
        };
    }

    var lease: ?pg_gql.pg_wire.Pool.Lease = if (data_fields.items.len == 0)
        null
    else
        ctx.pool.acquire(io) catch |err| return respondConnectionError(reply, a, err);
    defer if (lease) |*connection| connection.release(io);
    if (lease) |*connection| {
        connection.conn.deadline_ms = deadline;
        connection.conn.row_budget = connection.conn.max_result_rows;
    }

    // Every executor.run call owns its own arena (see executor/run.zig) --
    // those must outlive the envelope-building/serialization below, so they
    // aren't deinited until this whole function returns, not per-iteration.
    var parsed_results: std.ArrayListUnmanaged(std.json.Parsed(std.json.Value)) = .empty;
    defer for (parsed_results.items) |*p| p.deinit();

    const types = if (session) |scoped| &scoped.role.type_system else ctx.type_system;
    var outcomes: std.ArrayListUnmanaged(pg_gql.graphql_schema.FieldOutcome) = .empty;
    // One per failed field, in the order of the envelope's errors.
    var codes: std.ArrayListUnmanaged(?[]const u8) = .empty;
    var non_null_failed = false;
    for (queries, data_fields.items) |*query, field| {
        const outcome = executeDataField(a, ctx, lease.?.conn, query, &parsed_results) catch |err| blk: {
            if (lease) |*connection| connection.markBrokenUnless(err);
            try codes.append(a, databaseCode(err));
            non_null_failed = non_null_failed or isNonNullRoot(types, field.name);
            break :blk pg_gql.graphql_schema.FieldOutcome{ .err = try errMessage(a, "execution failed", err) };
        };
        try outcomes.append(a, outcome);
    }

    const visible = if (session) |scoped| &scoped.role.schema_model else ctx.schema_model;
    const envelope_value = try pg_gql.graphql_schema.buildQueryEnvelope(a, visible, data_fields.items, outcomes.items);

    if (envelope_value.object.get("errors")) |errors| {
        for (errors.array.items, codes.items) |*item, code| if (code) |found| try setCode(a, item, found);
    }

    if (introspection_fields.items.len > 0) {
        const introspection_data = pg_gql.graphql_schema.executeIntrospection(a, types, introspection_fields.items) catch |err| {
            return respondRequestError(reply, a, if (reply.media != .legacy) .internal_server_error else .ok, try errMessage(a, "introspection failed", err));
        };
        var it = introspection_data.object.iterator();
        while (it.next()) |entry| try envelope_value.object.getPtr("data").?.object.put(a, entry.key_ptr.*, entry.value_ptr.*);
        const data = envelope_value.object.getPtr("data").?;
        var ordered: std.json.ObjectMap = .empty;
        for (root_fields) |field| {
            if (data.object.get(field.responseKey())) |value| try ordered.put(a, field.responseKey(), value);
        }
        data.* = .{ .object = ordered };
    }
    // A failed field that may not be null takes its parent with it.
    if (non_null_failed) envelope_value.object.getPtr("data").?.* = .null;

    return respondEnvelope(reply, a, .ok, envelope_value);
}

fn isNonNullRoot(types: *const pg_gql.graphql_schema.TypeSystem, name: []const u8) bool {
    const root = types.types.get(types.query_type_name) orelse return false;
    for (root.object.fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return field.type == .non_null;
    }
    return false;
}

/// Hasura v2's code for a database refusal. The message never quotes a row.
fn databaseCode(err: anyerror) ?[]const u8 {
    if (err != error.ServerError) return null;
    const state = pg_gql.pg_wire.trace.sqlstate() orelse return null;
    if (std.mem.eql(u8, state[0..2], "23")) return "constraint-violation";
    if (std.mem.eql(u8, state[0..2], "22")) return "data-exception";
    if (std.mem.eql(u8, &state, "42501")) return "permission-error";
    return null;
}

fn setCode(a: std.mem.Allocator, item: *std.json.Value, code: []const u8) !void {
    var extensions: std.json.ObjectMap = .empty;
    try extensions.put(a, "code", .{ .string = code });
    try item.object.put(a, "extensions", .{ .object = extensions });
}

/// Policy denials are 403; anything else wrong with the request is 422.
fn planStatus(media: Media, err: anyerror) std.http.Status {
    if (media == .legacy) return .ok;
    return switch (err) {
        error.SelectDenied, error.ColumnDenied, error.AggregateDenied, error.MissingSessionClaim, error.InvalidSessionClaim => .forbidden,
        error.InsertDenied, error.InsertColumnDenied, error.UpdateDenied, error.UpdateColumnDenied, error.DeleteDenied => .forbidden,
        else => .unprocessable_entity,
    };
}

fn executeDataField(
    a: std.mem.Allocator,
    ctx: *const ServerContext,
    conn: *pg_gql.pg_wire.Connection,
    query: *const pg_gql.ndc_ir.Query,
    parsed_results: *std.ArrayListUnmanaged(std.json.Parsed(std.json.Value)),
) !pg_gql.graphql_schema.FieldOutcome {
    var result = try pg_gql.executor.run(a, conn, query, ctx.schema_model);
    errdefer result.deinit();
    try parsed_results.append(a, result);
    // executor.run always returns a one-element response array for a single
    // query with no variables (see docs/decisions/0005) -- NDC variable-set
    // batching has no `/v1/graphql` equivalent (request-level `$variables`
    // resolve at lowering time instead, see docs/decisions/0014).
    return .{ .ok = result.value.array.items[0] };
}

fn handleMutationOperation(
    a: std.mem.Allocator,
    io: std.Io,
    reply: Reply,
    ctx: *const ServerContext,
    root_fields: []const pg_gql.graphql_parser.Field,
    session: ?Session,
    deadline: i64,
    read_only: bool,
) !void {
    if (!read_only) routes.observed.write = true;
    // Every mutation root field in one GraphQL document becomes one NDC
    // MutationOperation in one MutationRequest -- the same all-or-nothing
    // transaction `mutation { op1 op2 }` GraphQL text already gets via
    // `graphql_parser.lowerMutation` (see docs/decisions/0011), just built
    // from the already-resolved fields instead of re-parsing.
    const operations = try a.alloc(pg_gql.ndc_ir.MutationOperation, root_fields.len);
    for (root_fields, operations) |field, *out| {
        if (ctx.commands.field(field.name)) |published| routes.observed.operation = published.command.name;
        const planned = if (ctx.commands.field(field.name)) |published|
            engine.planCommand(a, published, field, session)
        else
            engine.planWrite(a, ctx.schema_model, field, session);
        out.* = planned catch |err| {
            return respondPlanError(reply, a, err);
        };
    }

    const mutation_request = pg_gql.ndc_ir.MutationRequest{
        .operations = operations,
        .session = if (read_only) null else try engine.sessionDocument(a, session),
    };

    var invocation: engine.Invocation = .{};
    if (!read_only) {
        if (routes.invalid_key) return respondRequestError(reply, a, .bad_request, "invalid Idempotency-Key");
        if (routes.idempotency_key) |key| {
            if (root_fields.len != 1 or ctx.commands.field(root_fields[0].name) == null)
                return respondRequestError(reply, a, .bad_request, "an Idempotency-Key covers one command");
            invocation.idempotency = .{ .key = key, .seconds = ctx.receipt_seconds };
        }
    }
    const procedures = try invocation.bind(a, &ctx.commands, operations, session, engine.surface(ctx.schema_model, ctx.type_system));

    var lease = ctx.pool.acquire(io) catch |err| return respondConnectionError(reply, a, err);
    defer lease.release(io);
    lease.conn.deadline_ms = deadline;

    const executed_result = if (read_only)
        pg_gql.executor.runReadOnlyWith(a, lease.conn, &mutation_request, ctx.schema_model, procedures)
    else
        pg_gql.executor.runMutationWith(a, lease.conn, &mutation_request, ctx.schema_model, procedures);
    var result = executed_result catch |err| {
        lease.markBrokenUnless(err);
        const message = if (invocation.rejection) |code|
            try std.fmt.allocPrint(a, "command rejected: {s}", .{code})
        else if (err == error.CommitUnknown)
            "mutation outcome unknown: the commit was not confirmed; verify before retrying"
        else
            try errMessage(a, "mutation failed", err);
        const envelope = try pg_gql.graphql_schema.buildRequestErrorEnvelope(a, message);
        if (invocation.rejection orelse databaseCode(err)) |code|
            try setCode(a, &envelope.object.get("errors").?.array.items[0], code);
        if (reply.media != .legacy) {
            var executed = envelope;
            try executed.object.put(a, "data", .null);
            return respondEnvelope(reply, a, .ok, executed);
        }
        return respondEnvelope(reply, a, .ok, envelope);
    };
    defer result.deinit();
    // The writes are durable from here on; a failure below must not look like
    // a rejected mutation in diagnostics.
    respondMutation(a, reply, ctx, root_fields, operations, result.value) catch |err| {
        std.log.err("mutation committed but its response failed trace={s}: {t}", .{ pg_gql.pg_wire.trace.id(), err });
        return err;
    };
}

fn respondMutation(
    a: std.mem.Allocator,
    reply: Reply,
    ctx: *const ServerContext,
    root_fields: []const pg_gql.graphql_parser.Field,
    operations: []const pg_gql.ndc_ir.MutationOperation,
    result: std.json.Value,
) !void {
    const operation_results = result.object.get("operation_results").?.array;
    var data: std.json.ObjectMap = .empty;
    for (root_fields, operations, operation_results.items) |field, operation, op_result| {
        if (ctx.commands.field(operation.name) != null) {
            // The executor already projected the selection.
            const shaped = try pg_gql.graphql_schema.inSelectionOrder(a, field.selection_set, op_result, try std.fmt.allocPrint(a, "{s}_result", .{field.name}));
            try data.put(a, field.responseKey(), shaped);
            continue;
        }
        if (operation.call != null) {
            try data.put(a, field.responseKey(), try pg_gql.graphql_schema.reshapeRootField(a, ctx.schema_model, field, op_result));
            continue;
        }
        const procedure = try pg_gql.schema.resolveProcedure(ctx.schema_model, operation.name);
        const shaped: std.json.Value = if (operation.batch) |batch| many: {
            var responses = try std.json.Array.initCapacity(a, batch.len);
            for (batch, op_result.array.items) |entry, entry_result|
                try responses.append(try projectMutationResponse(a, ctx.schema_model, field, procedure.collection, entry, entry_result));
            break :many .{ .array = responses };
        } else if (!std.mem.eql(u8, operation.name, field.name) or procedure.kind == .update_by_pk or procedure.kind == .delete_by_pk) one: {
            if (operation.returning.len == 0)
                break :one try pg_gql.graphql_schema.projectMutationRow(a, field, op_result, procedure.collection);
            const rows = try returnedRows(a, ctx.schema_model, procedure.collection, field.selection_set, operation.returning[0].key, op_result);
            break :one if (rows.array.items.len == 0) .null else rows.array.items[0];
        } else if (pg_gql.graphql_parser.usesMutationResponse(field))
            try projectMutationResponse(a, ctx.schema_model, field, procedure.collection, operation, op_result)
        else
            op_result;
        try data.put(a, field.responseKey(), shaped);
    }
    var envelope_obj: std.json.ObjectMap = .empty;
    try envelope_obj.put(a, "data", .{ .object = data });

    return respondEnvelope(reply, a, .ok, .{ .object = envelope_obj });
}

fn returnedRows(
    a: std.mem.Allocator,
    model: *const pg_gql.schema.SchemaModel,
    collection: []const u8,
    selections: []const pg_gql.graphql_parser.Field,
    key: []const u8,
    result: std.json.Value,
) !std.json.Value {
    const row_set = result.object.get("returned").?.object.get(key).?;
    return pg_gql.graphql_schema.returnedRows(a, model, collection, selections, row_set);
}

fn projectMutationResponse(
    a: std.mem.Allocator,
    model: *const pg_gql.schema.SchemaModel,
    root: pg_gql.graphql_parser.Field,
    collection: []const u8,
    operation: pg_gql.ndc_ir.MutationOperation,
    result: std.json.Value,
) !std.json.Value {
    var projected: std.json.ObjectMap = .empty;
    for (root.selection_set) |field| {
        const value: std.json.Value = if (std.mem.eql(u8, field.name, "returning") and operation.returning.len != 0)
            try returnedRows(a, model, collection, field.selection_set, field.responseKey(), result)
        else if (std.mem.eql(u8, field.name, "returning")) blk: {
            const rows = result.object.get("returning").?.array.items;
            var returning = try std.json.Array.initCapacity(a, rows.len);
            for (rows) |row| {
                var columns: std.json.ObjectMap = .empty;
                for (field.selection_set) |column| {
                    const cell: std.json.Value = if (std.mem.eql(u8, column.name, "__typename"))
                        .{ .string = collection }
                    else
                        row.object.get(column.name).?;
                    try columns.put(a, column.responseKey(), cell);
                }
                try returning.append(.{ .object = columns });
            }
            break :blk .{ .array = returning };
        } else if (std.mem.eql(u8, field.name, "__typename"))
            .{ .string = try std.fmt.allocPrint(a, "{s}_mutation_response", .{collection}) }
        else
            result.object.get("affected_rows").?;
        try projected.put(a, field.responseKey(), value);
    }
    return .{ .object = projected };
}

fn respondEnvelope(reply: Reply, a: std.mem.Allocator, status: std.http.Status, envelope: std.json.Value) !void {
    // Failures answered with HTTP 200 must still be visible.
    if (envelope.object.get("errors")) |errors| {
        routes.observed.errors +|= @intCast(errors.array.items.len);
        std.log.warn("graphql request failed trace={s} status={d} errors={d}", .{
            pg_gql.pg_wire.trace.id(), @backingInt(status), errors.array.items.len,
        });
    }
    if (reply.slot) |slot| {
        slot.* = envelope;
        return;
    }
    if (reply.media == .endpoint) return respondEndpoint(reply.request, a, status, envelope);
    return write(reply, a, status, reply.media.contentType(), try std.json.Stringify.valueAlloc(a, envelope, .{}));
}

/// Answers below this are not worth compressing.
const gzip_threshold = 1024;

fn write(reply: Reply, a: std.mem.Allocator, status: std.http.Status, content_type: []const u8, text: []const u8) !void {
    const compressed = reply.gzip and text.len >= gzip_threshold;
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = content_type },
        .{ .name = "vary", .value = "Accept, Accept-Encoding" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "content-encoding", .value = "gzip" },
    };
    return routes.respond(reply.request, if (compressed) try gzip(a, text) else text, .{
        .status = status,
        .extra_headers = headers[0..if (compressed) 4 else 3],
    });
}

fn gzip(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(a, 4096);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var compressor: std.compress.flate.Compress = try .init(&out.writer, window, .gzip, .level_4);
    try compressor.writer.writeAll(text);
    try compressor.finish();
    return out.written();
}

test "compressed answers read back unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try a.alloc(u8, 200_000);
    for (text, 0..) |*byte, index| byte.* = "{\"data\":1}"[index % 10] +% @as(u8, @truncate(index / 4096));
    const compressed = try gzip(a, text);
    try std.testing.expect(compressed.len < text.len / 2);
    var input: std.Io.Reader = .fixed(compressed);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var decompress: std.compress.flate.Decompress = .init(&input, .gzip, window);
    try std.testing.expectEqualSlices(u8, text, try decompress.reader.allocRemaining(a, .unlimited));
}

/// A REST endpoint answers with the data alone; any error is a problem.
fn respondEndpoint(request: *std.http.Server.Request, a: std.mem.Allocator, status: std.http.Status, envelope: std.json.Value) !void {
    if (envelope.object.get("errors")) |errors| {
        const first = errors.array.items[0].object;
        const code = if (first.get("extensions")) |extensions| extensions.object.get("code").?.string else first.get("message").?.string;
        return rest_route.problem(request, if (status == .ok) .bad_request else status, code);
    }
    return routes.respond(request, try std.json.Stringify.valueAlloc(a, envelope.object.get("data").?, .{}), .{
        .status = status,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

/// A stored operation behind a method and path. Planned and authorized exactly
/// as if the caller had sent it to `/v1/graphql`.
pub fn handleEndpoint(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: *std.http.Server.Request,
    ctx: *const ServerContext,
    endpoint: *const engine.endpoints.Endpoint,
    access: ?Access,
) !void {
    const deadline = pg_gql.pg_wire.monotonicMs() + requestTimeout(ctx, access);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (access) |scoped| if (!endpoint.allows(scoped.role.name)) return rest_route.problem(request, .forbidden, "forbidden");

    const session: ?Session = if (access) |scoped| .{
        .role = scoped.role,
        .tenant = scoped.tenant,
        .claims = if (scoped.signed_claims) |claims|
            .{ .signed = claims }
        else
            .{ .headers = session_headers.collectHeaders(a, request, scoped.role) catch
                return rest_route.problem(request, .bad_request, "invalid_session_headers") },
    } else null;
    if (session) |scoped| {
        if (!scoped.role.controls.admit(pg_gql.pg_wire.monotonicMs()))
            return rest_route.problem(request, .too_many_requests, "rate_limit_exceeded");
        if (!try scoped.role.controls.allows(a, &endpoint.document))
            return rest_route.problem(request, .bad_request, "query_not_allowed");
    }

    // Copied: header memory is invalid once the body has been read.
    const target = try a.dupe(u8, request.head.target);
    var body: ?std.json.ObjectMap = null;
    if ((request.head.content_length orelse 0) != 0) {
        // Never dropped in silence.
        if (!request.head.method.requestHasBody()) return rest_route.problem(request, .bad_request, "invalid_body");
        if (!hasJsonContentType(request)) return rest_route.problem(request, .unsupported_media_type, "unsupported_media_type");
        const parsed = try routes.readJsonBody(a, request) orelse return;
        if (parsed.value != .object) return rest_route.problem(request, .bad_request, "invalid_body");
        body = parsed.value.object;
    }
    const variables = engine.endpoints.variables(a, endpoint, target, body) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return rest_route.problem(request, .bad_request, "invalid_parameters"),
    };

    const inputs = if (session) |scoped| &scoped.role.type_system else ctx.type_system;
    const coerced = pg_gql.graphql_schema.resolveOperation(a, &endpoint.document, null, .{ .object = variables }, inputs) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return rest_route.problem(request, .bad_request, "invalid_parameters"),
    };
    const resolved = pg_gql.graphql_schema.validateArguments(a, coerced, inputs) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return rest_route.problem(request, .bad_request, "invalid_parameters"),
    };
    if (session) |scoped| if (scoped.role.controls.check(resolved.root_fields)) |_|
        return rest_route.problem(request, .bad_request, "query_over_limit");
    if (endpoint.mutation)
        return handleMutationOperation(a, io, .{ .request = request, .media = .endpoint }, ctx, resolved.root_fields, session, deadline, false);
    return handleQueryOperation(a, io, .{ .request = request, .media = .endpoint }, ctx, resolved.root_fields, session, deadline);
}

fn respondCodedError(reply: Reply, a: std.mem.Allocator, status: std.http.Status, code: []const u8, message: []const u8) !void {
    const envelope = try pg_gql.graphql_schema.buildRequestErrorEnvelope(a, message);
    try setCode(a, &envelope.object.get("errors").?.array.items[0], code);
    return respondEnvelope(reply, a, status, envelope);
}

fn respondPlanError(reply: Reply, a: std.mem.Allocator, err: anyerror) !void {
    const status = planStatus(reply.media, err);
    const message = try errMessage(a, "request rejected", err);
    // A REST problem names the refusal itself.
    if (reply.media == .endpoint) return respondRequestError(reply, a, status, message);
    const denied = planStatus(.graphql, err) == .forbidden;
    return respondCodedError(reply, a, status, if (denied) "access-denied" else "validation-failed", message);
}

fn respondRequestError(reply: Reply, a: std.mem.Allocator, status: std.http.Status, message: []const u8) !void {
    return respondEnvelope(reply, a, status, try pg_gql.graphql_schema.buildRequestErrorEnvelope(a, message));
}
