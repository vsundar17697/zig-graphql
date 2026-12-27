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
const handler_call = @import("handler_call.zig");
const remote_forward = @import("remote_forward.zig");
const action_delivery = @import("action_delivery.zig");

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
    /// The revision's routes, and the standbys they may name.
    routing: []const pg_gql.schema.metadata.Metadata.Route = &.{},
    standbys: []const *@import("replica.zig").Replica = &.{},
    /// Set where the database publishes a revision this replica cannot serve.
    behind: ?*const std.atomic.Value(bool) = null,
    /// Who else may use the management listener.
    operators: ?*const @import("operators.zig").Config = null,
    roles: engine.Registry = .{},
    anonymous_role: ?*const engine.Role = null,
    commands: engine.Commands = .{},
    actions: engine.actions.Actions = .{},
    remotes: engine.remotes.Remotes = .{},
    results: ?*engine.cache.Cache = null,
    hook_cache: ?*engine.cache.Cache = null,
    /// What servers share of `results`, and what this revision's are named by.
    shared_cache: ?*@import("shared_cache.zig").Shared = null,
    shared_scope: *const [32]u8 = undefined,
    /// Event triggers, whose backlog the metrics report.
    subscriptions: []const engine.events.Published = &.{},
    joins: engine.joins.Joins = .empty,
    entities: engine.federation.Entities = .empty,
    endpoints: []const engine.endpoints.Endpoint = &.{},
    documents: engine.persisted.Documents = .empty,
    /// A batch stops executing once its answers reach this many bytes.
    batch_response_limit: usize = 32 * 1024 * 1024,
    /// The most one request body may hold. The tree it parses into is larger.
    max_request_bytes: usize = 1024 * 1024,
    routes: []const Route = &.{},
    /// Non-null requires a signed identity and a pinned tenant.
    tenancy: ?*const engine.tenancy.Tenancy = null,
    /// False serves REST bindings only.
    graphql: bool = true,
    /// The token providers; empty where tokens are not accepted.
    jwt: []const @import("jwt_session.zig").Config = &.{},
    auth_hook: ?@import("auth_hook.zig").Config = null,
    surface: enum { public, management } = .public,
    /// Comma-separated, validated at startup. Empty serves no browser origin.
    cors_origins: []const u8 = "",
    /// The header a proxy in front puts the caller's address in; empty for none.
    client_ip_header: []const u8 = "",
    /// Loopback-only, unauthenticated local development.
    dev_mode: bool = false,
    /// From arrival to the last database answer.
    request_timeout_ms: i64 = 30 * std.time.ms_per_s,
    /// How long a command's idempotency receipt is kept.
    receipt_seconds: u32 = 24 * 60 * 60,
    pages: []const []const u8 = &.{},
    cursor_keys: []const []const u8 = &.{},
    cursor_seconds: u32 = 24 * 60 * 60,
    /// Set for a loopback-bound management listener.
    open_metrics: bool = false,
    /// Set to learn who sent a request without serving it.
    identify: ?*@import("live.zig").Identify = null,
    /// What calls to other services are made with.
    environment: @import("handler_call.zig").Environment = .{},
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
    /// When what identified the caller stops doing so, in Unix seconds.
    expires: ?i64 = null,
};

/// A request also ends within its role's time limit, and within the time its
/// tenant placement may be relied on.
pub fn requestTimeout(ctx: *const ServerContext, access: ?Access) i64 {
    var limit: i64 = ctx.request_timeout_ms;
    const scoped = access orelse return limit;
    if (scoped.role.controls.limits.timeout_seconds) |seconds| limit = @min(limit, @as(i64, seconds) * std.time.ms_per_s);
    return if (scoped.tenant) |pinned| @min(limit, pinned.valid_ms) else limit;
}

/// Requests in one batch.
pub const max_batch = 10;
const rate = @import("rate.zig");
const cache = @import("cache.zig");

/// Where an operation's answer goes: the response, or its place in a batch.
const Reply = struct {
    /// None where the answer goes to a `slot`.
    request: ?*std.http.Server.Request,
    media: Media,
    gzip: bool = false,
    slot: ?*std.json.Value = null,
    /// Answered as one `/api/v1/` resource.
    resource: bool = false,
    /// Remote join fields to answer before the response goes.
    joined: ?*const Joined = null,
    /// Where a `@cached` query's answer is to be kept.
    keep: ?cache.Keep = null,
    /// Whose answer this is, where it is a subscription's.
    subscribed: ?*Subscribed = null,
};

const Joined = struct {
    io: std.Io,
    ctx: *const ServerContext,
    uses: []const engine.joins.Use,
    session: ?Session,
    deadline: i64,
    /// The operation wrote.
    committed: bool,
};

/// Rewrites an operation that selects remote join fields, so that the rows are
/// read with their keys and the services are asked once they are.
fn joining(
    a: std.mem.Allocator,
    io: std.Io,
    reply: *Reply,
    ctx: *const ServerContext,
    operation: pg_gql.graphql_parser.OperationType,
    root_fields: []const pg_gql.graphql_parser.Field,
    unset: []const []const u8,
    session: ?Session,
    deadline: i64,
    committed: bool,
) ![]const pg_gql.graphql_parser.Field {
    if (ctx.joins.count() == 0) return root_fields;
    const types = if (session) |scoped| &scoped.role.type_system else ctx.type_system;
    const root = switch (operation) {
        .query => types.query_type_name,
        .mutation => types.mutation_type_name orelse return root_fields,
        .subscription => types.subscription_type_name.?,
    };
    const rewritten = try engine.joins.rewrite(a, types, &ctx.joins, unset, root, root_fields);
    if (rewritten.uses.len == 0) return root_fields;
    const joined = try a.create(Joined);
    joined.* = .{ .io = io, .ctx = ctx, .uses = rewritten.uses, .session = session, .deadline = deadline, .committed = committed };
    reply.joined = joined;
    return rewritten.fields;
}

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
    const parsed = try routes.readJsonBody(a, request, ctx.max_request_bytes) orelse return;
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
    /// Set where a subscription can be answered.
    subscribed: ?*Subscribed = null,
    /// Read again for a subscription, which was counted when it was made.
    again: bool = false,
};

/// What the one who keeps a subscription learns of it.
pub const Subscribed = struct {
    /// Whether the operation was one.
    is: bool = false,
    stream: ?Stream = null,
    /// How to ask whether its answer has changed, if that can be asked.
    probe: ?Probe = null,

    pub const Probe = struct {
        read: pg_gql.executor.probe.Probe,
        /// Where it was read. Null is the primary.
        standby: ?*@import("replica.zig").Replica,
    };

    pub const Stream = struct {
        /// What it asks for, whatever its cursor.
        asks: []const u8,
        /// Where the next read starts, as JSON.
        cursor: []const u8,
        rows: usize = 0,
    };
};

/// What an operation sent over a WebSocket answers now. A stream is read from
/// `cursor` where it has got to one.
pub fn answerNow(
    a: std.mem.Allocator,
    io: std.Io,
    ctx: *const ServerContext,
    access: ?Access,
    parameters: std.json.ObjectMap,
    again: ?struct { cursor: ?[]const u8 },
    subscribed: *Subscribed,
) !std.json.Value {
    const session: ?Session = if (access) |scoped| .{ .role = scoped.role, .tenant = scoped.tenant, .claims = .{ .signed = scoped.signed_claims.? } } else null;
    var envelope: std.json.Value = .null;
    if (again) |from| if (from.cursor) |cursor| {
        subscribed.stream = .{ .asks = "", .cursor = cursor };
    };
    try execute(.{
        .a = a,
        .io = io,
        .ctx = ctx,
        .session = session,
        .deadline = pg_gql.pg_wire.monotonicMs() + requestTimeout(ctx, access),
        .subscribed = subscribed,
        .again = again != null,
    }, .{ .request = null, .media = .graphql, .slot = &envelope, .subscribed = subscribed }, parameters, false);
    return envelope;
}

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
    var documents: usize = 0;
    for (entries) |entry| {
        if (entry != .object) return respondRequestError(reply, a, .bad_request, "every batch entry must be a JSON object");
        if (entry.object.get("query")) |text| if (text == .string) {
            documents += text.string.len;
        };
    }
    if (documents > max_document) return respondRequestError(reply, a, .bad_request, document_too_long);

    var body: std.ArrayListUnmanaged(u8) = .empty;
    try body.append(a, '[');
    for (entries, 0..) |entry, index| {
        // What one takes is given back before the next.
        var scratch: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        defer scratch.deinit();
        defer routes.operation_name = "";
        var alone = work;
        alone.a = scratch.allocator();
        var slot: std.json.Value = .null;
        var one = reply;
        one.slot = &slot;
        if (body.items.len >= work.ctx.batch_response_limit) {
            try respondRequestError(one, a, .ok, "not run: the batch response limit was reached; send this request alone");
        } else try execute(alone, one, entry.object, false);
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

    if (session) |scoped| if (!work.again) switch (rate.take(work.io, ctx, scoped)) {
        .admitted => {},
        .limited => return respondCodedError(reply, a, .too_many_requests, "rate-limit-exceeded", "rate limit exceeded"),
        .unavailable => return respondCodedError(reply, a, .service_unavailable, "rate-limit-unavailable", "the rate limit cannot be checked"),
    };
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
        if (value.string.len > max_document) return respondRequestError(reply, a, .bad_request, document_too_long);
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
            return routes.methodNotAllowed(reply.request.?, "{\"errors\":[{\"message\":\"GraphQL mutations require POST\"}]}", "POST, OPTIONS");
        }
    }
    if (pg_gql.graphql_parser.selectOperation(&document, operation_name)) |operation| {
        routes.operation_name = operation.name orelse "";
    } else |_| {}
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
    if (resolved.operation_type == .subscription) {
        const subscribed = work.subscribed orelse
            return respondCodedError(reply, a, refused, "validation-failed", "subscriptions are answered over a WebSocket");
        if (resolved.root_fields.len != 1 or isIntrospectionField(resolved.root_fields[0]))
            return respondCodedError(reply, a, refused, "validation-failed", "a subscription selects one field");
        subscribed.is = true;
        const visible = if (session) |scoped| &scoped.role.schema_model else ctx.schema_model;
        if (pg_gql.graphql_parser.streamed(visible, resolved.root_fields[0].name) != null)
            return handleStream(work, reply, subscribed, resolved.root_fields[0], resolved.unset_variables, parameters);
        return handleQueryOperation(a, work.io, reply, ctx, .subscription, resolved.root_fields, resolved.unset_variables, session, work.deadline);
    }
    var selects_action = false;
    for (resolved.root_fields) |field| selects_action = selects_action or ctx.actions.find(field.name) != null;
    if (selects_action) {
        // No receipt is kept, so a repeat would call the handler again.
        if (routes.idempotency_key != null or routes.invalid_key)
            return respondRequestError(reply, a, .bad_request, "an Idempotency-Key does not cover actions");
        // Refused before any handler is called.
        if (ctx.joins.count() != 0) {
            const root = if (resolved.operation_type == .query) inputs.query_type_name else inputs.mutation_type_name.?;
            if ((try engine.joins.rewrite(a, inputs, &ctx.joins, resolved.unset_variables, root, resolved.root_fields)).uses.len != 0)
                return respondCodedError(reply, a, refused, "validation-failed", "a remote join is not answered beneath an action");
        }
        if (resolved.operation_type == .mutation) stillPlaced(work.io, ctx, work.deadline) catch |err|
            return respondCodedError(reply, a, refused, "unexpected", try std.fmt.allocPrint(a, "mutation failed: {t}", .{err}));
        return switch (try runActions(a, work.io, ctx, resolved, query_text, session, work.deadline)) {
            .none => unreachable,
            .mixed => respondCodedError(reply, a, refused, "validation-failed", "an operation with an action can select only actions"),
            .data => |data| respondActed(reply, a, data, "", null),
            .refused => |answer| respondActed(reply, a, null, answer.message, answer.extensions),
            .failed => respondActed(reply, a, null, "action failed", null),
        };
    }
    if (resolved.operation_type == .mutation) {
        var service: ?usize = null;
        var remote_fields: usize = 0;
        var others: usize = 0;
        for (resolved.root_fields) |field| {
            if (ctx.remotes.find(.mutation, field.name)) |root| {
                // Two services are no more one transaction than a service and
                // the database.
                if (service != null and service.? != root.remote) others += 1;
                service = root.remote;
                remote_fields += 1;
            } else if (!std.mem.eql(u8, field.name, "__typename")) others += 1;
        }
        if (remote_fields == 0)
            return handleMutationOperation(a, work.io, reply, ctx, resolved.root_fields, session, work.deadline, false);
        if (others != 0)
            return respondCodedError(reply, a, refused, "validation-failed", "a mutation of a remote service can select only its fields");
        if (routes.idempotency_key != null or routes.invalid_key)
            return respondRequestError(reply, a, .bad_request, "an Idempotency-Key does not cover remote schemas");
        routes.observed.write = true;
        stillPlaced(work.io, ctx, work.deadline) catch |err|
            return respondCodedError(reply, a, refused, "unexpected", try std.fmt.allocPrint(a, "mutation failed: {t}", .{err}));
        const types = if (session) |scoped| &scoped.role.type_system else ctx.type_system;
        const answered = remote_forward.run(a, work.io, ctx.environment, &ctx.remotes, .mutation, resolved.root_fields, resolved.unset_variables, types, session, work.deadline) catch |err| switch (err) {
            error.MissingSessionClaim, error.InvalidSessionClaim => return respondPlanError(reply, a, err),
            else => return err,
        };
        var ordered: std.json.ObjectMap = .empty;
        for (resolved.root_fields) |field| {
            if (answered.data.get(field.responseKey())) |value| try ordered.put(a, field.responseKey(), value);
        }
        var envelope: std.json.ObjectMap = .empty;
        try envelope.put(a, "data", if (answered.nulled) .null else .{ .object = ordered });
        var value: std.json.Value = .{ .object = envelope };
        try addErrors(a, &value, answered.errors.items);
        return respondEnvelope(reply, a, .ok, value);
    }
    // Registered queries run like commands, in one read-only transaction.
    var operations: usize = 0;
    for (resolved.root_fields) |field| operations += @intFromBool(ctx.commands.field(field.name) != null);
    if (operations > 0) {
        if (operations != resolved.root_fields.len) return respondRequestError(reply, a, planStatus(media, error.Mixed), "registered queries cannot be combined with other root fields");
        return handleMutationOperation(a, work.io, reply, ctx, resolved.root_fields, session, work.deadline, true);
    }
    var answering = reply;
    // Another service's answer is not this revision's to keep.
    for (resolved.root_fields) |field| {
        if (ctx.remotes.find(.query, field.name) != null) break;
    } else if (ctx.results) |results| {
        const wanted = pg_gql.graphql_parser.selectOperation(&document, operation_name) catch unreachable;
        if (wanted.cached) |arguments| {
            const options = cache.options(arguments) orelse
                return respondCodedError(reply, a, refused, "validation-failed", "@cached takes a ttl of 1 to 300 seconds and a boolean refresh");
            const key = try cache.key(a, &document, operation_name, variables, session, routedTo(ctx, session));
            const keep: cache.Keep = .{ .io = work.io, .results = results, .key = key, .ttl_ms = options.ttl_ms, .shared = ctx.shared_cache, .scope = ctx.shared_scope };
            // A kept answer may be older than the primary's.
            if (!options.refresh and !routes.primary_reads) if (try keep.get(a)) |kept| {
                _ = ctx.metrics.cache_hits.fetchAdd(1, .monotonic);
                if (reply.slot) |slot| {
                    slot.* = try std.json.parseFromSliceLeaky(std.json.Value, a, kept, .{ .parse_numbers = false });
                    return;
                }
                return write(reply, a, .ok, reply.media.contentType(), kept);
            };
            _ = ctx.metrics.cache_misses.fetchAdd(1, .monotonic);
            answering.keep = keep;
        }
    }
    return handleQueryOperation(a, work.io, answering, ctx, .query, resolved.root_fields, resolved.unset_variables, session, work.deadline);
}

fn refusalMessage(refusal: engine.controls.Controls.Refusal) []const u8 {
    return switch (refusal) {
        .introspection => "introspection is disabled for this role",
        .depth => "the query is deeper than the role's limit",
        .nodes => "the query selects more fields than the role's limit",
        .objects => "the query selects more objects than the role's limit",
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
    if (err == error.TooManyValues) return std.fmt.allocPrint(a, "{s}: over {d} values in one statement, send it in parts", .{ prefix, routes.max_values });
    return std.fmt.allocPrint(a, "{s}: {t}", .{ prefix, err });
}

fn readMessage(a: std.mem.Allocator, ctx: *const ServerContext, err: anyerror) ![]const u8 {
    if (err != error.ResultTooLarge) return errMessage(a, "execution failed", err);
    return std.fmt.allocPrint(a, "the result is over {d} rows, nested ones included, or {d} bytes: ask for a smaller page with limit", .{
        ctx.pool.options.max_result_rows, ctx.pool.options.max_answer_bytes,
    });
}

/// A read that failed whole.
fn respondReadError(reply: Reply, a: std.mem.Allocator, ctx: *const ServerContext, err: anyerror) !void {
    const message = try readMessage(a, ctx, err);
    if (err == error.ResultTooLarge)
        return respondCodedError(reply, a, if (reply.media == .legacy) .ok else .unprocessable_entity, "result-too-large", message);
    return respondRequestError(reply, a, if (reply.media != .legacy) .internal_server_error else .ok, message);
}

fn isIntrospectionField(field: pg_gql.graphql_parser.Field) bool {
    return std.mem.startsWith(u8, field.name, "__");
}

/// What a caller's queries read: that of the first route to match, otherwise
/// the replica.
pub fn routedTo(ctx: *const ServerContext, session: ?Session) []const u8 {
    for (ctx.routing) |route| {
        if (takes(route, session)) return route.to;
    }
    return "replica";
}

/// The standby of that name. None is the primary.
fn destination(ctx: *const ServerContext, session: ?Session) ?*@import("replica.zig").Replica {
    const name = routedTo(ctx, session);
    for (ctx.standbys) |standby| {
        if (std.mem.eql(u8, standby.name, name)) return standby;
    }
    return null;
}

fn takes(route: pg_gql.schema.metadata.Metadata.Route, session: ?Session) bool {
    if (route.role) |role| {
        if (!std.mem.eql(u8, role, if (session) |bound| bound.role.name else "admin")) return false;
    }
    if (route.operation) |name| if (!std.mem.eql(u8, name, routes.operation_name)) return false;
    headers: for (route.headers.map.keys(), route.headers.map.values()) |name, wanted| {
        var sent = std.http.HeaderIterator.init(routes.client_head);
        while (sent.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name) and std.mem.eql(u8, header.value, wanted)) continue :headers;
        }
        return false;
    }
    for (route.session.map.keys(), route.session.map.values()) |name, wanted| {
        const held = (session orelse return false).claims.rawValue(name) catch return false;
        if (held != .string or !std.mem.eql(u8, held.string, wanted)) return false;
    }
    return true;
}

const Reading = struct { lease: pg_gql.pg_wire.Pool.Lease, standby: bool = false };

/// A connection for a query: a standby's while it may be read, or the
/// primary's.
fn reading(io: std.Io, ctx: *const ServerContext, session: ?Session) !Reading {
    if (destination(ctx, session)) |replica| if (!routes.primary_reads and replica.usable.load(.monotonic)) {
        if (replica.pool.acquire(io)) |lease| {
            _ = ctx.metrics.replica_reads.fetchAdd(1, .monotonic);
            return .{ .lease = lease, .standby = true };
        } else |err| if (err == error.Canceled) return err;
    };
    return .{ .lease = try ctx.pool.acquire(io) };
}

/// No document can name it.
const cursor_key = " cursor";

/// The next rows of a stream, and where they end.
fn handleStream(
    work: Work,
    reply: Reply,
    subscribed: *Subscribed,
    asked: pg_gql.graphql_parser.Field,
    unset: []const []const u8,
    parameters: std.json.ObjectMap,
) !void {
    const a = work.a;
    var cursor = pg_gql.graphql_parser.streamCursor(asked) catch |err| return respondPlanError(reply, a, err);
    const start = if (subscribed.stream) |from| from.cursor else blk: {
        const value = try pg_gql.graphql_parser.toJson(a, cursor.after);
        break :blk try std.json.Stringify.valueAlloc(a, value, .{});
    };
    cursor.after = try pg_gql.graphql_parser.fromJson(a, try pg_gql.ndc_ir.numbers.parse(a, start));

    var field = asked;
    var others: std.ArrayListUnmanaged(pg_gql.graphql_parser.Argument) = .empty;
    for (asked.arguments) |argument| if (!std.mem.eql(u8, argument.name, "cursor")) try others.append(a, argument);
    field.arguments = others.items;
    const asks = try std.json.Stringify.valueAlloc(a, .{
        .query = parameters.get("query"),
        .operation = parameters.get("operationName"),
        .extensions = parameters.get("extensions"),
        .field = field,
        .column = cursor.column,
        .descending = cursor.descending,
    }, .{});

    try others.append(a, try pg_gql.graphql_parser.cursorArgument(a, cursor));
    field.arguments = others.items;
    field.selection_set = try std.mem.concat(a, pg_gql.graphql_parser.Field, &.{ asked.selection_set, &.{.{ .name = cursor.column, .alias = cursor_key }} });
    try handleQueryOperation(a, work.io, reply, work.ctx, .subscription, &.{field}, unset, work.session, work.deadline);

    var stream: Subscribed.Stream = .{ .asks = asks, .cursor = start };
    defer subscribed.stream = stream;
    const data = reply.slot.?.object.getPtr("data") orelse return;
    if (data.* != .object) return;
    const rows = data.object.get(asked.responseKey()) orelse return;
    if (rows != .array) return;
    for (rows.array.items) |*row| {
        const reached = (row.object.fetchOrderedRemove(cursor_key) orelse continue).value;
        // A null is past no cursor, and one is read only where a rule hides it.
        if (reached == .null) continue;
        stream.cursor = try std.json.Stringify.valueAlloc(a, reached, .{});
        stream.rows += 1;
    }
}

fn handleQueryOperation(
    a: std.mem.Allocator,
    io: std.Io,
    given: Reply,
    ctx: *const ServerContext,
    /// Of a subscription: its fields are all rows of the database.
    operation: pg_gql.graphql_parser.OperationType,
    selected: []const pg_gql.graphql_parser.Field,
    unset: []const []const u8,
    session: ?Session,
    deadline: i64,
) !void {
    var reply = given;
    const root_fields = try joining(a, io, &reply, ctx, operation, selected, unset, session, deadline, false);
    var remote_fields: std.ArrayListUnmanaged(pg_gql.graphql_parser.Field) = .empty;
    var data_fields: std.ArrayListUnmanaged(pg_gql.graphql_parser.Field) = .empty;
    var introspection_fields: std.ArrayListUnmanaged(pg_gql.graphql_parser.Field) = .empty;
    var page_fields: std.ArrayListUnmanaged(pg_gql.graphql_parser.Field) = .empty;
    var object_fields: std.ArrayListUnmanaged(pg_gql.graphql_parser.Field) = .empty;
    var federation_fields: std.ArrayListUnmanaged(pg_gql.graphql_parser.Field) = .empty;
    for (root_fields) |field| {
        if (operation == .subscription)
            try data_fields.append(a, field)
        else if (isIntrospectionField(field))
            try introspection_fields.append(a, field)
        else if (ctx.entities.count() != 0 and (std.mem.eql(u8, field.name, engine.federation.service_field) or
            std.mem.eql(u8, field.name, engine.federation.entities_field)))
            try federation_fields.append(a, field)
        else if (ctx.remotes.find(.query, field.name) != null)
            try remote_fields.append(a, field)
        else if (engine.pages.table(ctx.pages, field.name) != null)
            try page_fields.append(a, field)
        else if (engine.identity.table(ctx.schema_model, field.name) != null)
            try object_fields.append(a, field)
        else
            try data_fields.append(a, field);
    }

    const codec: engine.pages.Codec = .{ .keys = ctx.cursor_keys, .lifetime_seconds = ctx.cursor_seconds, .now = std.Io.Clock.real.now(io).toSeconds() };
    const paged = try a.alloc(engine.pages.Planned, page_fields.items.len);
    for (page_fields.items, paged) |field, *out| {
        const name = engine.pages.table(ctx.pages, field.name).?;
        const inputs = if (session) |scoped| &scoped.role.type_system else ctx.type_system;
        out.* = engine.planPage(a, ctx.schema_model, inputs, name, field, session, codec) catch |err| {
            const code: []const u8 = switch (err) {
                error.InvalidPage => "invalid-page",
                error.InvalidCursor => "invalid-cursor",
                error.ExpiredCursor => "expired-cursor",
                else => return respondPlanError(reply, a, err),
            };
            return respondCodedError(reply, a, if (reply.media == .legacy) .ok else .unprocessable_entity, code, try errMessage(a, "request rejected", err));
        };
    }

    const queries = try a.alloc(pg_gql.ndc_ir.Query, data_fields.items.len);
    for (data_fields.items, queries) |field, *query| {
        query.* = engine.planRead(a, ctx.schema_model, operation, field, session) catch |err| {
            return respondPlanError(reply, a, err);
        };
    }

    const objects = try a.alloc(pg_gql.ndc_ir.Query, object_fields.items.len);
    for (object_fields.items, objects) |field, *out| {
        out.* = engine.planObject(a, ctx.schema_model, engine.identity.table(ctx.schema_model, field.name).?, field, session) catch |err| {
            if (err != error.InvalidGlobalId) return respondPlanError(reply, a, err);
            return respondCodedError(reply, a, if (reply.media == .legacy) .ok else .unprocessable_entity, "invalid-global-id", try errMessage(a, "request rejected", err));
        };
    }
    const types = if (session) |scoped| &scoped.role.type_system else ctx.type_system;
    // Every representation is planned before any row is read.
    const federated = try a.alloc(Federated, federation_fields.items.len);
    var lookups: usize = 0;
    var budget: usize = pg_gql.graphql_parser.max_expanded_values;
    for (federation_fields.items, federated) |field, *out| {
        out.* = .{ .field = field };
        if (!std.mem.eql(u8, field.name, engine.federation.entities_field)) continue;
        out.rows = planEntities(a, ctx, types, field, session, &budget) catch |err| return respondPlanError(reply, a, err);
        for (out.rows) |row| switch (row) {
            .refused => |why| return respondCodedError(reply, a, if (reply.media == .legacy) .ok else .unprocessable_entity, "validation-failed", why),
            .read => lookups += 1,
            .absent => {},
        };
    }
    // Before a connection is taken: a service may be slow.
    const remote: remote_forward.Answered = if (remote_fields.items.len == 0)
        .{}
    else
        remote_forward.run(a, io, ctx.environment, &ctx.remotes, .query, remote_fields.items, unset, types, session, deadline) catch |err| switch (err) {
            error.MissingSessionClaim, error.InvalidSessionClaim => return respondPlanError(reply, a, err),
            else => return err,
        };
    var lease: ?pg_gql.pg_wire.Pool.Lease = null;
    var standby = false;
    if (data_fields.items.len != 0 or page_fields.items.len != 0 or object_fields.items.len != 0 or lookups != 0) {
        const found = reading(io, ctx, session) catch |err| return respondConnectionError(reply, a, err);
        lease = found.lease;
        standby = found.standby;
    }
    defer if (lease) |*connection| connection.release(io);
    if (lease) |*connection| {
        connection.conn.deadline_ms = deadline;
        connection.conn.row_budget = connection.conn.max_result_rows;
        connection.conn.byte_budget = connection.conn.max_answer_bytes;
    }

    // Every executor.run call owns its own arena (see executor/run.zig) --
    // those must outlive the envelope-building/serialization below, so they
    // aren't deinited until this whole function returns, not per-iteration.
    var parsed_results: std.ArrayListUnmanaged(std.json.Parsed(std.json.Value)) = .empty;
    defer for (parsed_results.items) |*p| p.deinit();

    var outcomes: std.ArrayListUnmanaged(pg_gql.graphql_schema.FieldOutcome) = .empty;
    // One per failed field, in the order of the envelope's errors.
    var codes: std.ArrayListUnmanaged(?[]const u8) = .empty;
    var non_null_failed = false;
    const visible = if (session) |scoped| &scoped.role.schema_model else ctx.schema_model;
    // Rows that go straight to a client need not be read into a tree.
    const written = reply.slot == null and reply.joined == null;
    for (queries, data_fields.items) |*query, field| {
        const shaped = if (written) try pg_gql.graphql_schema.shape.plan(a, visible, field) else null;
        // What a service adds to the rows is not PostgreSQL's to compare.
        const watched = if (operation == .subscription and reply.joined == null) reply.subscribed else null;
        var digest: pg_gql.executor.probe.Digest = undefined;
        const outcome = executeDataField(a, ctx, lease.?.conn, query, shaped, &parsed_results, if (watched != null) &digest else null) catch |first| blk: {
            var err = first;
            lease.?.markBrokenUnless(err);
            // A standby that went away mid-read: a read can be asked again, of
            // the primary.
            if (standby and lease.?.broken) {
                lease.?.release(io);
                lease = null;
                standby = false;
                lease = ctx.pool.acquire(io) catch |refused| return respondConnectionError(reply, a, refused);
                lease.?.conn.deadline_ms = deadline;
                lease.?.conn.row_budget = lease.?.conn.max_result_rows;
                lease.?.conn.byte_budget = lease.?.conn.max_answer_bytes;
                if (executeDataField(a, ctx, lease.?.conn, query, shaped, &parsed_results, if (watched != null) &digest else null)) |answered| {
                    break :blk answered;
                } else |again| {
                    err = again;
                    lease.?.markBrokenUnless(err);
                }
            }
            try codes.append(a, databaseCode(err));
            non_null_failed = non_null_failed or isNonNullRoot(types, if (operation == .subscription) types.subscription_type_name.? else types.query_type_name, field.name);
            break :blk pg_gql.graphql_schema.FieldOutcome{ .err = try readMessage(a, ctx, err) };
        };
        try outcomes.append(a, outcome);
        if (watched) |by| if (outcome == .ok) if (try pg_gql.executor.probe.of(a, query, ctx.schema_model, digest)) |read| {
            by.probe = .{ .read = read, .standby = if (standby) destination(ctx, session) else null };
        };
    }

    var envelope_value = try pg_gql.graphql_schema.buildQueryEnvelope(a, visible, data_fields.items, outcomes.items);

    if (envelope_value.object.get("errors")) |errors| {
        for (errors.array.items, codes.items) |*item, code| if (code) |found| try setCode(a, item, found);
    }

    var remote_data = remote.data.iterator();
    while (remote_data.next()) |entry| try envelope_value.object.getPtr("data").?.object.put(a, entry.key_ptr.*, entry.value_ptr.*);
    try addErrors(a, &envelope_value, remote.errors.items);
    non_null_failed = non_null_failed or remote.nulled;

    for (paged, page_fields.items) |*planned, field| {
        const value = runPage(a, ctx, lease.?.conn, planned, field, codec, visible, &parsed_results) catch |err| {
            // The order chosen puts a value in the cursor that is too long for one.
            if (err == error.CursorTooLarge)
                return respondCodedError(reply, a, if (reply.media == .legacy) .ok else .unprocessable_entity, "invalid-page", try errMessage(a, "request rejected", err));
            if (lease) |*connection| connection.markBrokenUnless(err);
            return respondReadError(reply, a, ctx, err);
        };
        try envelope_value.object.getPtr("data").?.object.put(a, field.responseKey(), value);
    }

    for (objects, object_fields.items) |*query, field| {
        const value = runObject(a, ctx, lease.?.conn, query, engine.identity.table(ctx.schema_model, field.name).?, field, visible, &parsed_results) catch |err| {
            // A key of the wrong kind for its column, in an ID made by hand.
            if (databaseCode(err)) |code| if (std.mem.eql(u8, code, "data-exception"))
                return respondCodedError(reply, a, if (reply.media == .legacy) .ok else .unprocessable_entity, "invalid-global-id", "request rejected: InvalidGlobalId");
            if (lease) |*connection| connection.markBrokenUnless(err);
            return respondReadError(reply, a, ctx, err);
        };
        try envelope_value.object.getPtr("data").?.object.put(a, field.responseKey(), value);
    }

    // One row is read once, however often it is named.
    var seen: std.StringHashMapUnmanaged(std.json.Value) = .empty;
    for (federated) |*planned| {
        const field = planned.field;
        var value: std.json.Value = undefined;
        if (std.mem.eql(u8, field.name, engine.federation.service_field)) {
            var out: std.json.ObjectMap = .empty;
            for (field.selection_set) |child| try out.put(a, child.responseKey(), .{ .string = if (std.mem.eql(u8, child.name, "sdl"))
                try engine.federation.sdl(a, ctx.schema_model, types)
            else
                "_Service" });
            value = .{ .object = out };
        } else {
            var rows: std.json.Array = .init(a);
            for (planned.rows) |*row| switch (row.*) {
                .read => |*read| {
                    const found = seen.get(read.key) orelse blk: {
                        const answered = runObject(a, ctx, lease.?.conn, &read.query, read.table, read.field, visible, &parsed_results) catch |err| {
                            if (lease) |*connection| connection.markBrokenUnless(err);
                            // A key of the wrong kind for its column.
                            if (err != error.ResultTooLarge) if (databaseCode(err)) |code|
                                return respondCodedError(reply, a, if (reply.media == .legacy) .ok else .unprocessable_entity, code, try errMessage(a, "request rejected", err));
                            return respondReadError(reply, a, ctx, err);
                        };
                        try seen.put(a, read.key, answered);
                        break :blk answered;
                    };
                    try rows.append(found);
                },
                .absent => try rows.append(.null),
                .refused => unreachable,
            };
            value = .{ .array = rows };
        }
        try envelope_value.object.getPtr("data").?.object.put(a, field.responseKey(), value);
    }

    if (introspection_fields.items.len > 0) {
        const introspection_data = pg_gql.graphql_schema.executeIntrospection(a, types, introspection_fields.items) catch |err| {
            return respondRequestError(reply, a, if (reply.media != .legacy) .internal_server_error else .ok, try errMessage(a, "introspection failed", err));
        };
        var it = introspection_data.object.iterator();
        while (it.next()) |entry| try envelope_value.object.getPtr("data").?.object.put(a, entry.key_ptr.*, entry.value_ptr.*);
    }
    if (introspection_fields.items.len > 0 or page_fields.items.len > 0 or object_fields.items.len > 0 or remote_fields.items.len > 0 or federation_fields.items.len > 0) {
        const data = envelope_value.object.getPtr("data").?;
        var ordered: std.json.ObjectMap = .empty;
        for (root_fields) |field| {
            if (data.object.get(field.responseKey())) |value| try ordered.put(a, field.responseKey(), value);
        }
        data.* = .{ .object = ordered };
    }
    // A failed field that may not be null takes its parent with it.
    if (non_null_failed) envelope_value.object.getPtr("data").?.* = .null;

    // No connection is held while a service answers or a slow client reads.
    if (lease) |*connection| {
        connection.release(io);
        lease = null;
    }
    return respondEnvelope(reply, a, .ok, envelope_value);
}

/// One of `_service` and `_entities`, with what the latter reads.
const Federated = struct { field: pg_gql.graphql_parser.Field, rows: []Representation = &.{} };

const Representation = union(enum) {
    read: struct {
        table: []const u8,
        field: pg_gql.graphql_parser.Field,
        query: pg_gql.ndc_ir.Query,
        /// Which row of which fields: equal keys read once.
        key: []const u8,
    },
    absent,
    refused: []const u8,
};

fn planEntities(
    a: std.mem.Allocator,
    ctx: *const ServerContext,
    types: *const pg_gql.graphql_schema.TypeSystem,
    field: pg_gql.graphql_parser.Field,
    session: ?Session,
    budget: *usize,
) ![]Representation {
    const given = for (field.arguments) |argument| {
        if (std.mem.eql(u8, argument.name, "representations")) break argument.value;
    } else return error.InvalidArgumentType;
    const items: []const pg_gql.graphql_parser.ast.Value = if (given == .list) given.list else &.{given};
    if (!engine.federation.spend(budget, items.len, field.selection_set)) return error.DocumentTooComplex;
    const out = try a.alloc(Representation, items.len);
    for (items, out) |item, *row| {
        row.* = switch (try engine.federation.lookup(a, ctx.schema_model, types, item, field.selection_set)) {
            .absent => .absent,
            .refused => |why| .{ .refused = why },
            .lookup => |found| .{
                .read = .{
                    .table = found.table,
                    .field = found.field,
                    .query = try engine.planRead(a, ctx.schema_model, .query, found.field, session),
                    // Each item's fields are the selection's, so the key is its values.
                    .key = try std.json.Stringify.valueAlloc(a, .{ field.responseKey(), found.table, found.field.arguments }, .{}),
                },
            },
        };
    }
    return out;
}

fn addErrors(a: std.mem.Allocator, envelope: *std.json.Value, errors: []const std.json.Value) !void {
    if (errors.len == 0) return;
    const entry = try envelope.object.getOrPut(a, "errors");
    if (!entry.found_existing) entry.value_ptr.* = .{ .array = .init(a) };
    try entry.value_ptr.array.appendSlice(errors);
}

/// Runs one page and shapes `{items, nextCursor, previousCursor}` as selected.
fn runPage(
    a: std.mem.Allocator,
    ctx: *const ServerContext,
    conn: *pg_gql.pg_wire.Connection,
    planned: *const engine.pages.Planned,
    field: pg_gql.graphql_parser.Field,
    codec: engine.pages.Codec,
    visible: *const pg_gql.schema.SchemaModel,
    parsed_results: *std.ArrayListUnmanaged(std.json.Parsed(std.json.Value)),
) !std.json.Value {
    var result = try pg_gql.executor.run(a, conn, &planned.query, ctx.schema_model);
    // Owned by `parsed_results` from here on.
    parsed_results.append(a, result) catch |err| {
        result.deinit();
        return err;
    };
    // One row set: a query without variable batches.
    const page = try engine.pages.finish(a, planned, codec, result.value.array.items[0]);
    const items = try pg_gql.graphql_schema.reshapeRootField(a, visible, planned.items, page.rows);
    var out: std.json.ObjectMap = .empty;
    for (field.selection_set) |child| {
        const value: std.json.Value = if (std.mem.eql(u8, child.name, "items"))
            items
        else if (std.mem.eql(u8, child.name, "nextCursor"))
            if (page.next) |cursor| .{ .string = cursor } else .null
        else if (std.mem.eql(u8, child.name, "previousCursor"))
            if (page.previous) |cursor| .{ .string = cursor } else .null
        else
            .{ .string = field.name };
        try out.put(a, child.responseKey(), value);
    }
    return .{ .object = out };
}

/// The one row an ID names, or null where the caller has none.
fn runObject(
    a: std.mem.Allocator,
    ctx: *const ServerContext,
    conn: *pg_gql.pg_wire.Connection,
    query: *const pg_gql.ndc_ir.Query,
    table: []const u8,
    field: pg_gql.graphql_parser.Field,
    visible: *const pg_gql.schema.SchemaModel,
    parsed_results: *std.ArrayListUnmanaged(std.json.Parsed(std.json.Value)),
) !std.json.Value {
    var result = try pg_gql.executor.run(a, conn, query, ctx.schema_model);
    parsed_results.append(a, result) catch |err| {
        result.deinit();
        return err;
    };
    const rows = try pg_gql.graphql_schema.reshapeRootField(a, visible, .{ .name = table, .selection_set = field.selection_set, .selected_children = true }, result.value.array.items[0]);
    return if (rows.array.items.len == 0) .null else rows.array.items[0];
}

/// `GET /api/v1/pages/<table>`: the same page, asked for as a REST resource.
/// It runs as the `<table>_page` document the parameters describe.
pub fn handlePage(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: *std.http.Server.Request,
    ctx: *const ServerContext,
    name: []const u8,
    access: ?Access,
) !void {
    const deadline = pg_gql.pg_wire.monotonicMs() + requestTimeout(ctx, access);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const session: ?Session = if (access) |scoped| .{
        .role = scoped.role,
        .tenant = scoped.tenant,
        .claims = if (scoped.signed_claims) |claims|
            .{ .signed = claims }
        else
            .{ .headers = session_headers.collectHeaders(a, request, scoped.role) catch
                return rest_route.problem(request, .bad_request, "invalid_session_headers") },
    } else null;
    const types = if (session) |scoped| &scoped.role.type_system else ctx.type_system;
    const row = types.get(name) orelse return rest_route.problem(request, .forbidden, "forbidden");
    const parameters = pageRequest(a, types, row.object, name, request.head.target) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return rest_route.problem(request, .bad_request, "invalid_parameters"),
    };
    var envelope: std.json.Value = .null;
    try execute(.{ .a = a, .io = io, .ctx = ctx, .session = session, .deadline = deadline }, .{ .request = request, .media = .graphql, .slot = &envelope }, parameters, false);
    if (envelope.object.get("errors")) |errors| return refusedProblem(a, request, errors);
    var key: [256]u8 = undefined;
    const data = envelope.object.get("data").?.object.get(try std.fmt.bufPrint(&key, "{s}" ++ engine.pages.suffix, .{name})).?;
    return routes.respondJson(request, try std.json.Stringify.valueAlloc(a, data, .{}), .ok);
}

/// `GET /api/v1/objects/<globalId>`: the row an ID names, whatever its type.
pub fn handleObject(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: *std.http.Server.Request,
    ctx: *const ServerContext,
    id: []const u8,
    access: ?Access,
) !void {
    const deadline = pg_gql.pg_wire.monotonicMs() + requestTimeout(ctx, access);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const session: ?Session = if (access) |scoped| .{
        .role = scoped.role,
        .tenant = scoped.tenant,
        .claims = if (scoped.signed_claims) |claims|
            .{ .signed = claims }
        else
            .{ .headers = session_headers.collectHeaders(a, request, scoped.role) catch
                return rest_route.problem(request, .bad_request, "invalid_session_headers") },
    } else null;
    // Copied: the request's memory is not ours once a response starts.
    const given = try a.dupe(u8, id);
    const decoded = engine.identity.decode(a, given) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return rest_route.problem(request, .bad_request, "invalid_global_id"),
    };
    const name = engine.identity.tableOfType(ctx.schema_model, decoded.type) orelse
        return rest_route.problem(request, .bad_request, "invalid_global_id");
    const types = if (session) |scoped| &scoped.role.type_system else ctx.type_system;
    const row = types.get(name) orelse return rest_route.problem(request, .forbidden, "forbidden");
    const parameters = objectRequest(a, types, row.object, name, given, request.head.target) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return rest_route.problem(request, .bad_request, "invalid_parameters"),
    };
    var envelope: std.json.Value = .null;
    try execute(.{ .a = a, .io = io, .ctx = ctx, .session = session, .deadline = deadline }, .{ .request = request, .media = .graphql, .slot = &envelope }, parameters, false);
    if (envelope.object.get("errors")) |errors| return refusedProblem(a, request, errors);
    var key: [256]u8 = undefined;
    const data = envelope.object.get("data").?.object.get(try std.fmt.bufPrint(&key, "{s}" ++ engine.identity.suffix, .{name})).?;
    if (data == .null) return rest_route.problem(request, .not_found, "not_found");
    return routes.respondJson(request, try std.json.Stringify.valueAlloc(a, data, .{}), .ok);
}

fn objectRequest(a: std.mem.Allocator, types: *const pg_gql.graphql_schema.TypeSystem, row: anytype, name: []const u8, id: []const u8, target: []const u8) !std.json.ObjectMap {
    var columns: std.ArrayListUnmanaged(u8) = .empty;
    const start = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    var pairs = std.mem.splitScalar(u8, target[@min(start + 1, target.len)..], '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        if (!std.mem.startsWith(u8, pair, "fields=") or columns.items.len != 0) return error.InvalidParameter;
        try appendColumns(a, &columns, try decodeFormComponent(a, pair["fields=".len..]));
    }
    if (columns.items.len == 0) try allColumns(a, &columns, types, row);
    const document = try std.fmt.allocPrint(a, "query($id:String!){{{s}" ++ engine.identity.suffix ++ "(globalId:$id){{{s}}}}}", .{ name, columns.items });
    var variables: std.json.ObjectMap = .empty;
    try variables.put(a, "id", .{ .string = id });
    var parameters: std.json.ObjectMap = .empty;
    try parameters.put(a, "query", .{ .string = document });
    try parameters.put(a, "variables", .{ .object = variables });
    return parameters;
}

fn appendColumns(a: std.mem.Allocator, columns: *std.ArrayListUnmanaged(u8), value: []const u8) !void {
    var names = std.mem.splitScalar(u8, value, ',');
    while (names.next()) |column| {
        if (!isName(column)) return error.InvalidParameter;
        try columns.print(a, "{s} ", .{column});
    }
}

fn allColumns(a: std.mem.Allocator, columns: *std.ArrayListUnmanaged(u8), types: *const pg_gql.graphql_schema.TypeSystem, row: anytype) !void {
    for (row.fields) |field| {
        if (isColumn(types, field.type)) try columns.print(a, "{s} ", .{field.name});
    }
}

/// A document's refusal as a problem document.
fn refusedProblem(a: std.mem.Allocator, request: *std.http.Server.Request, errors: std.json.Value) !void {
    const extensions = errors.array.items[0].object.get("extensions");
    const code = if (extensions) |found| found.object.get("code").?.string else "unavailable";
    const status: std.http.Status = if (std.mem.eql(u8, code, "access-denied") or std.mem.eql(u8, code, "permission-error"))
        .forbidden
    else if (std.mem.eql(u8, code, "constraint-violation"))
        .conflict
    else if (std.mem.eql(u8, code, "rate-limit-exceeded"))
        .too_many_requests
    else if (std.mem.startsWith(u8, code, "invalid-") or std.mem.eql(u8, code, "expired-cursor") or std.mem.eql(u8, code, "validation-failed") or
        // PostgreSQL's class 22: a value the caller sent does not parse.
        std.mem.eql(u8, code, "data-exception") or std.mem.eql(u8, code, "result-too-large"))
        .bad_request
    else if (extensions == null)
        .service_unavailable
    else
        .internal_server_error;
    // A write that ran must never look like one to try again.
    const committed = if (extensions) |found| found.object.get("committed") != null else false;
    const stable = if (committed) try std.mem.concat(a, u8, &.{ "committed-", code }) else try a.dupe(u8, code);
    std.mem.replaceScalar(u8, stable, '-', '_');
    return rest_route.problem(request, status, stable);
}

fn isName(text: []const u8) bool {
    if (text.len == 0 or std.ascii.isDigit(text[0])) return false;
    for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

/// Whether a field of `row` is a value and not another row.
fn isColumn(types: *const pg_gql.graphql_schema.TypeSystem, kind: anytype) bool {
    return switch (kind) {
        .non_null, .list => |inner| isColumn(types, inner.*),
        .named => |name| if (types.get(name)) |found| found == .scalar or found == .enum_ else false,
    };
}

/// The GraphQL request a page's query string stands for. Values travel as
/// variables, so they are coerced and checked as GraphQL's are.
fn pageRequest(a: std.mem.Allocator, types: *const pg_gql.graphql_schema.TypeSystem, row: anytype, name: []const u8, target: []const u8) !std.json.ObjectMap {
    var variables: std.json.ObjectMap = .empty;
    var declared: std.ArrayListUnmanaged(u8) = .empty;
    var passed: std.ArrayListUnmanaged(u8) = .empty;
    var columns: std.ArrayListUnmanaged(u8) = .empty;
    const start = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    var pairs = std.mem.splitScalar(u8, target[@min(start + 1, target.len)..], '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidParameter;
        const key = pair[0..equals];
        const value = try decodeFormComponent(a, pair[equals + 1 ..]);
        if (std.mem.eql(u8, key, "fields")) {
            if (columns.items.len != 0) return error.InvalidParameter;
            try appendColumns(a, &columns, value);
            continue;
        }
        const kind: []const u8, const parsed: std.json.Value = if (std.mem.eql(u8, key, "first") or std.mem.eql(u8, key, "last"))
            .{ "Int", .{ .integer = try std.fmt.parseInt(i32, value, 10) } }
        else if (std.mem.eql(u8, key, "after") or std.mem.eql(u8, key, "before"))
            .{ "String", .{ .string = value } }
        else if (std.mem.eql(u8, key, "where"))
            .{ try std.fmt.allocPrint(a, "{s}_bool_exp", .{name}), try pg_gql.ndc_ir.numbers.parse(a, value) }
        else if (std.mem.eql(u8, key, "order_by"))
            .{ try std.fmt.allocPrint(a, "[{s}_order_by!]", .{name}), try pg_gql.ndc_ir.numbers.parse(a, value) }
        else
            return error.InvalidParameter;
        if (variables.contains(key)) return error.InvalidParameter;
        try variables.put(a, try a.dupe(u8, key), parsed);
        try declared.print(a, "{s}${s}:{s}", .{ if (declared.items.len == 0) "" else ",", key, kind });
        try passed.print(a, "{s}{s}:${s}", .{ if (passed.items.len == 0) "" else ",", key, key });
    }
    if (columns.items.len == 0) try allColumns(a, &columns, types, row);
    // Without `first` or `last` the document still has to say what is wrong.
    const document = try std.fmt.allocPrint(a, "query{s}{s}{s}{{{s}" ++ engine.pages.suffix ++ "{s}{s}{s}{{items{{{s}}} nextCursor previousCursor}}}}", .{
        if (declared.items.len == 0) "" else "(",
        declared.items,
        if (declared.items.len == 0) "" else ")",
        name,
        if (passed.items.len == 0) "" else "(",
        passed.items,
        if (passed.items.len == 0) "" else ")",
        columns.items,
    });
    var parameters: std.json.ObjectMap = .empty;
    try parameters.put(a, "query", .{ .string = document });
    try parameters.put(a, "variables", .{ .object = variables });
    return parameters;
}

fn isNonNullRoot(types: *const pg_gql.graphql_schema.TypeSystem, root_name: []const u8, name: []const u8) bool {
    const root = types.types.get(root_name) orelse return false;
    for (root.object.fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return field.type == .non_null;
    }
    return false;
}

/// Data goes in variables: every value written here becomes a node to check.
const max_document = 64 * 1024;
const document_too_long = "\"query\" is over 64 KiB, all of a batch counted: send its values as variables";

/// Hasura v2's code for a database refusal. The message never quotes a row.
fn databaseCode(err: anyerror) ?[]const u8 {
    if (err == error.ResultTooLarge) return "result-too-large";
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
    shaped: ?pg_gql.graphql_schema.shape.Plan,
    parsed_results: *std.ArrayListUnmanaged(std.json.Parsed(std.json.Value)),
    digest: ?*pg_gql.executor.probe.Digest,
) !pg_gql.graphql_schema.FieldOutcome {
    var answer = try pg_gql.executor.ask(a, conn, query, ctx.schema_model);
    defer answer.deinit();
    if (digest) |out| out.* = pg_gql.executor.probe.digest(try answer.text());
    if (shaped) |*planned| if (try pg_gql.graphql_schema.shape.write(a, planned, try answer.text())) |found| {
        if (answer.charge(found.rows)) return .{ .shaped = found.text };
    };
    var result = try answer.decode(a);
    errdefer result.deinit();
    try parsed_results.append(a, result);
    // executor.run always returns a one-element response array for a single
    // query with no variables (see docs/decisions/0005) -- NDC variable-set
    // batching has no `/v1/graphql` equivalent (request-level `$variables`
    // resolve at lowering time instead, see docs/decisions/0014).
    return .{ .ok = result.value.array.items[0] };
}

/// One hook's verdict on one write. It sees the caller's input and session, and
/// the headers its definition names.
fn ask(a: std.mem.Allocator, io: std.Io, ctx: *const ServerContext, session: Session, call: engine.validation.Call, deadline: i64) !engine.validation.Verdict {
    const remaining = deadline - pg_gql.pg_wire.monotonicMs();
    if (remaining <= 0) return .{ .failed = false };

    const from_client = if (call.hook.forward_client_headers) try handler_call.clientHeaders(a) else &.{};
    const headers = try handler_call.headers(a, ctx.environment, call.hook.headers, from_client) orelse return .{ .failed = false };

    var data: std.json.ObjectMap = .empty;
    try data.put(a, "input", call.input);
    const payload = try std.json.Stringify.valueAlloc(a, .{
        .version = 1,
        .role = session.role.name,
        .session_variables = try engine.sessionVariables(a, session),
        .data = std.json.Value{ .object = data },
    }, .{});
    const answer = @import("http_client").fetch(io, a, .{
        .url = call.hook.url,
        .headers = headers,
        .payload = payload,
        .deadline_seconds = @min(call.hook.timeout_seconds, @divFloor(remaining + 999, 1000)),
    }) catch |err| {
        std.log.warn("input validation webhook failed: {t}", .{err});
        return .{ .failed = false };
    };
    return engine.validation.verdict(a, @backingInt(answer.status), answer.body);
}

/// What an operation's actions came to.
const Acted = union(enum) {
    /// The operation selects none.
    none,
    /// Actions beside something else, which no handler can join.
    mixed,
    data: std.json.ObjectMap,
    refused: engine.actions.Refusal,
    failed,
};

/// Actions answer in document order, and the first that fails ends the request.
fn runActions(
    a: std.mem.Allocator,
    io: std.Io,
    ctx: *const ServerContext,
    resolved: pg_gql.graphql_parser.ResolvedOperation,
    request_query: []const u8,
    session: ?Session,
    deadline: i64,
) !Acted {
    var acted: usize = 0;
    var other: usize = 0;
    for (resolved.root_fields) |field| {
        if (ctx.actions.find(field.name) != null) acted += 1 else if (!std.mem.eql(u8, field.name, "__typename")) other += 1;
    }
    if (acted == 0) return .none;
    if (other > 0) return .mixed;
    const types = if (session) |scoped| &scoped.role.type_system else ctx.type_system;
    const writes = resolved.operation_type == .mutation;
    if (writes) routes.observed.write = true;
    var data: std.json.ObjectMap = .empty;
    for (resolved.root_fields) |field| {
        const declared = ctx.actions.find(field.name) orelse {
            const root = if (writes) types.mutation_type_name.? else types.query_type_name;
            try data.put(a, field.responseKey(), .{ .string = root });
            continue;
        };
        routes.observed.operation = declared.declared.name;
        const tables: handler_call.Tables = .{ .pool = ctx.pool, .model = ctx.schema_model };
        const outcome: handler_call.Outcome = if (!declared.asynchronous())
            try handler_call.action(a, io, ctx.environment, session, declared, field, types, request_query, tables, deadline)
        else
            storedAction(a, io, ctx, session, declared, field, types, writes, tables, deadline) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                std.log.warn("action {s} not stored or read trace={s}: {t}", .{ declared.declared.name, pg_gql.pg_wire.trace.id(), err });
                break :blk .failed;
            };
        switch (outcome) {
            .value => |value| try data.put(a, field.responseKey(), value),
            .refused => |refused| return .{ .refused = refused },
            .failed => return .failed,
        }
    }
    return .{ .data = data };
}

fn stillPlaced(io: std.Io, ctx: *const ServerContext, deadline: i64) !void {
    if (ctx.schema_model.fence == null) return;
    var lease = try ctx.pool.acquire(io);
    defer lease.release(io);
    lease.conn.deadline_ms = deadline;
    pg_gql.executor.placed(lease.conn, ctx.schema_model) catch |err| {
        lease.markBrokenUnless(err);
        return err;
    };
}

/// The mutation of an asynchronous action stores a call; its query reads one.
fn storedAction(
    a: std.mem.Allocator,
    io: std.Io,
    ctx: *const ServerContext,
    session: ?Session,
    declared: *const engine.actions.Action,
    field: pg_gql.graphql_parser.Field,
    types: *const pg_gql.graphql_schema.TypeSystem,
    writes: bool,
    tables: handler_call.Tables,
    deadline: i64,
) !handler_call.Outcome {
    if (writes) return .{ .value = .{ .string = try action_delivery.submit(a, io, ctx.pool, ctx.schema_model, ctx.environment.tenant, session, declared, field) } };
    return switch (try action_delivery.read(a, io, ctx.pool, ctx.environment.tenant, session, declared, field, types, tables, deadline)) {
        .value => |value| .{ .value = value },
        .invalid => |why| blk: {
            std.log.warn("action {s} holds an answer of another shape: {s}", .{ declared.declared.name, why });
            break :blk .failed;
        },
    };
}

/// As v2 answers: the data, or the handler's own message and extensions, or
/// no detail.
fn respondActed(reply: Reply, a: std.mem.Allocator, data: ?std.json.ObjectMap, message: []const u8, extensions: ?std.json.Value) !void {
    if (data) |answered| {
        var envelope: std.json.ObjectMap = .empty;
        try envelope.put(a, "data", .{ .object = answered });
        return respondEnvelope(reply, a, .ok, .{ .object = envelope });
    }
    var envelope = try pg_gql.graphql_schema.buildRequestErrorEnvelope(a, message);
    const item = &envelope.object.get("errors").?.array.items[0];
    if (extensions) |found| try item.object.put(a, "extensions", found) else try setCode(a, item, "unexpected");
    if (reply.media != .legacy) try envelope.object.put(a, "data", .null);
    return respondEnvelope(reply, a, .ok, envelope);
}

fn handleMutationOperation(
    a: std.mem.Allocator,
    io: std.Io,
    given: Reply,
    ctx: *const ServerContext,
    selected: []const pg_gql.graphql_parser.Field,
    session: ?Session,
    deadline: i64,
    read_only: bool,
) !void {
    var reply = given;
    const root_fields = try joining(a, io, &reply, ctx, .mutation, selected, &.{}, session, deadline, !read_only);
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

    // Every write is authorized above and none has started: ask each hook now,
    // while no database connection is held.
    if (!read_only) if (session) |scoped| {
        for (root_fields) |field| {
            if (ctx.commands.field(field.name) != null) continue;
            for (try engine.validation.calls(a, ctx.schema_model, &scoped.role.grants, field)) |call| {
                const status: std.http.Status, const code: []const u8, const message: []const u8 = switch (try ask(a, io, ctx, scoped, call, deadline)) {
                    .allowed => continue,
                    .refused => |words| .{ .unprocessable_entity, "validation-failed", words },
                    .invalid => .{ .bad_gateway, "unexpected", "received invalid response from input validation webhook" },
                    // It answered with neither verdict, or not at all.
                    .failed => |answered| .{ .bad_gateway, "unexpected", if (answered) "internal error when validating input data" else "http exception when validating input data" },
                };
                return respondHookError(reply, a, status, code, message);
            }
        }
    };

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
        else if (read_only)
            try readMessage(a, ctx, err)
        else if (err == error.ResultTooLarge)
            try std.fmt.allocPrint(a, "nothing was written: the mutation is over {d} rows written, or {d} rows or {d} bytes returned", .{
                ctx.pool.options.max_written_rows, ctx.pool.options.max_result_rows, ctx.pool.options.max_answer_bytes,
            })
        else
            try errMessage(a, "mutation failed", err);
        const envelope = try pg_gql.graphql_schema.buildRequestErrorEnvelope(a, message);
        // A resource answer takes its status from the code, and a write that
        // ran must never look like one to try again.
        const code: ?[]const u8 = invocation.rejection orelse databaseCode(err) orelse
            if (err == error.WriteCheckFailed) @as(?[]const u8, "permission-error") else if (reply.resource and err == error.CommitUnknown) @as(?[]const u8, "commit-unknown") else if (reply.resource) @as(?[]const u8, "unexpected") else null;
        if (code) |found| try setCode(a, &envelope.object.get("errors").?.array.items[0], found);
        if (reply.media != .legacy) {
            var executed = envelope;
            try executed.object.put(a, "data", .null);
            return respondEnvelope(reply, a, .ok, executed);
        }
        return respondEnvelope(reply, a, .ok, envelope);
    };
    defer result.deinit();
    // No connection is held while a service answers or a slow client reads.
    lease.release(io);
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

fn respondEnvelope(reply: Reply, a: std.mem.Allocator, status: std.http.Status, answered: std.json.Value) !void {
    var envelope = answered;
    if (reply.joined) |joined| if (envelope.object.getPtr("data")) |data| {
        var failed: std.ArrayListUnmanaged(std.json.Value) = .empty;
        try remote_forward.join(a, joined.io, joined.ctx.environment, &joined.ctx.remotes, joined.uses, joined.session, joined.deadline, joined.committed, data, &failed);
        try addErrors(a, &envelope, failed.items);
    };
    // Failures answered with HTTP 200 must still be visible.
    if (envelope.object.get("errors")) |errors| {
        routes.observed.errors +|= @intCast(errors.array.items.len);
        std.log.warn("graphql request failed trace={s} status={d} errors={d}", .{
            pg_gql.pg_wire.trace.id(), @backingInt(status), errors.array.items.len,
        });
    }
    // Only a whole answer is kept, and only the database's.
    const keep = if (status == .ok and reply.joined == null and envelope.object.get("errors") == null) reply.keep else null;
    if (reply.slot) |slot| {
        slot.* = envelope;
        routes.observed.status = @intCast(@backingInt(status));
        if (keep) |kept| kept.put(a, try std.json.Stringify.valueAlloc(a, envelope, .{}));
        return;
    }
    const text = try envelopeText(a, envelope);
    if (keep) |kept| kept.put(a, text);
    return write(reply, a, status, reply.media.contentType(), text);
}

/// `envelope` as JSON, in a buffer that starts with room for the fields already
/// written: growing to a large one copies it several times.
fn envelopeText(a: std.mem.Allocator, envelope: std.json.Value) ![]const u8 {
    var room: usize = 256;
    if (envelope.object.get("data")) |data| if (data == .object) for (data.object.keys(), data.object.values()) |key, value| {
        room += key.len + 8;
        if (value == .number_string) room += value.number_string.len;
    };
    var out: std.Io.Writer.Allocating = try .initCapacity(a, room);
    try std.json.Stringify.value(envelope, .{}, &out.writer);
    return out.written();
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
    return routes.respond(reply.request.?, if (compressed) try gzip(a, text) else text, .{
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
        switch (rate.take(io, ctx, scoped)) {
            .admitted => {},
            .limited => return rest_route.problem(request, .too_many_requests, "rate_limit_exceeded"),
            .unavailable => return rest_route.problem(request, .service_unavailable, "rate_limit_unavailable"),
        }
        if (!try scoped.role.controls.allows(a, &endpoint.document))
            return rest_route.problem(request, .bad_request, "query_not_allowed");
    }

    // Copied: header memory is invalid once the body has been read.
    const target = try a.dupe(u8, request.head.target);
    var body: ?std.json.ObjectMap = null;
    // A page on another site can send a POST with no preflight, unless it has
    // to be called JSON; `/v1/graphql` asks the same.
    if (endpoint.method == .POST and endpoint.mutation and !hasJsonContentType(request))
        return rest_route.problem(request, .unsupported_media_type, "unsupported_media_type");
    if ((request.head.content_length orelse 0) != 0 or request.head.transfer_encoding != .none) {
        // Never dropped in silence.
        if (!request.head.method.requestHasBody()) return rest_route.problem(request, .bad_request, "invalid_body");
        if (!hasJsonContentType(request)) return rest_route.problem(request, .unsupported_media_type, "unsupported_media_type");
        const parsed = try routes.readJsonBody(a, request, ctx.max_request_bytes) orelse return;
        if (parsed.value != .object) return rest_route.problem(request, .bad_request, "invalid_body");
        body = parsed.value.object;
    }
    const variables = engine.endpoints.variables(a, endpoint, target, body) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return rest_route.problem(request, .bad_request, "invalid_parameters"),
    };

    if (pg_gql.graphql_parser.selectOperation(&endpoint.document, null)) |operation| {
        routes.operation_name = operation.name orelse "";
    } else |_| {}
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
    // No receipt is kept for these, so no client may think one is.
    if (endpoint.mutation and (routes.idempotency_key != null or routes.invalid_key))
        return rest_route.problem(request, .bad_request, "idempotency_key_not_supported");
    const root = resolved.root_fields[0];
    // The value of the one field, not the GraphQL answer around it.
    const data = switch (try runActions(a, io, ctx, resolved, endpoint.query, session, deadline)) {
        .mixed => unreachable, // A saved operation has one root.
        .data => |answered| answered.get(root.responseKey()).?,
        .refused => |refused| return rest_route.refusedByHandler(a, request, refused.message, refused.extensions),
        .failed => return rest_route.problem(request, .internal_server_error, "action_failed"),
        .none => blk: {
            var envelope: std.json.Value = .null;
            const reply: Reply = .{ .request = request, .media = .graphql, .slot = &envelope, .resource = true };
            if (endpoint.mutation) {
                try handleMutationOperation(a, io, reply, ctx, resolved.root_fields, session, deadline, false);
            } else try handleQueryOperation(a, io, reply, ctx, .query, resolved.root_fields, resolved.unset_variables, session, deadline);
            if (envelope.object.get("errors")) |errors| return refusedProblem(a, request, errors);
            break :blk envelope.object.get("data").?.object.get(root.responseKey()).?;
        },
    };
    if (data != .null) return routes.respondJson(request, try std.json.Stringify.valueAlloc(a, data, .{}), .ok);
    // An insert its conflict clause skipped did nothing, and is not lost.
    if (endpoint.mutation and std.mem.startsWith(u8, root.name, "insert_"))
        return routes.respond(request, "", .{ .status = .no_content, .extra_headers = &.{.{ .name = "cache-control", .value = "no-store" }} });
    return rest_route.problem(request, .not_found, "not_found");
}

fn respondCodedError(reply: Reply, a: std.mem.Allocator, status: std.http.Status, code: []const u8, message: []const u8) !void {
    const envelope = try pg_gql.graphql_schema.buildRequestErrorEnvelope(a, message);
    try setCode(a, &envelope.object.get("errors").?.array.items[0], code);
    return respondEnvelope(reply, a, status, envelope);
}

/// As v2 words a hook's refusal: about the request, at path `$`.
fn respondHookError(reply: Reply, a: std.mem.Allocator, status: std.http.Status, code: []const u8, message: []const u8) !void {
    const envelope = try pg_gql.graphql_schema.buildRequestErrorEnvelope(a, message);
    const item = &envelope.object.get("errors").?.array.items[0];
    var extensions: std.json.ObjectMap = .empty;
    try extensions.put(a, "path", .{ .string = "$" });
    try extensions.put(a, "code", .{ .string = code });
    try item.object.put(a, "extensions", .{ .object = extensions });
    return respondEnvelope(reply, a, if (reply.media == .legacy) .ok else status, envelope);
}

fn respondPlanError(reply: Reply, a: std.mem.Allocator, err: anyerror) !void {
    const status = planStatus(reply.media, err);
    const message = try errMessage(a, "request rejected", err);
    const denied = planStatus(.graphql, err) == .forbidden;
    return respondCodedError(reply, a, status, if (denied) "access-denied" else "validation-failed", message);
}

fn respondRequestError(reply: Reply, a: std.mem.Allocator, status: std.http.Status, message: []const u8) !void {
    return respondEnvelope(reply, a, status, try pg_gql.graphql_schema.buildRequestErrorEnvelope(a, message));
}
