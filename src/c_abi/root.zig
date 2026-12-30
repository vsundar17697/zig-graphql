//! extern "C" surface for embedding pg-gql from other languages (see
//! docs/architecture.md: c_abi is a consumer, not a participant -- it adds no
//! behavior beyond adapting the core to a C-compatible interface).
//!
//! Memory model: every `pg_gql_*_free_*` function must be called exactly once
//! per successful handle-returning call. Each handle owns an arena sized to
//! its own lifetime (a connection, a schema, one query result), so freeing it
//! is O(1) regardless of how much was allocated inside. C callers never touch
//! Zig allocators directly.
//!
//! Error reporting: C has no error unions, so every handle-returning function
//! returns `null` on failure; `pg_gql_last_error()` returns a thread-local
//! message describing the most recent failure on the calling thread.

const std = @import("std");
const json = @import("json");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const pg_wire = @import("pg_wire");
const graphql_parser = @import("graphql_parser");
const executor = @import("executor");
const graphql_schema = @import("graphql_schema");
const engine = @import("engine");

/// Zig gives each thread 256 KB for the trace of a stack overflow. On Linux that comes out of
/// the stack of every thread of the program, of those too that never call the library.
pub const std_options: std.Options = .{ .signal_stack_size = null };

/// Replaced only by allocation-failure tests.
pub var handle_allocator: std.mem.Allocator = std.heap.c_allocator;

threadlocal var last_error_buf: [512]u8 = undefined;
threadlocal var last_error_len: usize = 0;

fn setLastError(comptime fmt: []const u8, args: anytype) void {
    var writer: std.Io.Writer = .fixed(last_error_buf[0 .. last_error_buf.len - 1]);
    writer.print(fmt, args) catch {}; // As much of it as fits.
    last_error_len = writer.end;
}

pub export fn pg_gql_last_error() [*:0]const u8 {
    last_error_buf[last_error_len] = 0;
    return @ptrCast(&last_error_buf);
}

pub const PgGqlConnection = struct {
    conn: *pg_wire.Connection,
};

pub export fn pg_gql_connect(
    host: [*:0]const u8,
    port: u16,
    user: [*:0]const u8,
    password: [*:0]const u8,
    database: [*:0]const u8,
) ?*PgGqlConnection {
    return connect(host, port, user, password, database, .prefer, null);
}

/// `pg_gql_connect` over TLS that verifies the server's certificate chain and
/// hostname against the CA file at `ssl_root_cert`, or fails.
pub export fn pg_gql_connect_verified(
    host: [*:0]const u8,
    port: u16,
    user: [*:0]const u8,
    password: [*:0]const u8,
    database: [*:0]const u8,
    ssl_root_cert: [*:0]const u8,
) ?*PgGqlConnection {
    return connect(host, port, user, password, database, .verify_full, std.mem.span(ssl_root_cert));
}

fn connect(
    host: [*:0]const u8,
    port: u16,
    user: [*:0]const u8,
    password: [*:0]const u8,
    database: [*:0]const u8,
    ssl_mode: pg_wire.Connection.Options.SslMode,
    ssl_root_cert: ?[]const u8,
) ?*PgGqlConnection {
    const allocator = handle_allocator;
    const conn = pg_wire.Connection.connect(allocator, .{
        .host = std.mem.span(host),
        .port = port,
        .user = std.mem.span(user),
        .password = std.mem.span(password),
        .database = std.mem.span(database),
        .ssl_mode = ssl_mode,
        .ssl_root_cert = ssl_root_cert,
        // A server-side bound leaves the host's one connection usable.
        .statement_timeout_ms = 30_000,
    }) catch |err| {
        setLastError("connect failed: {t}", .{err});
        return null;
    };

    const handle = allocator.create(PgGqlConnection) catch {
        conn.close();
        setLastError("out of memory allocating connection handle", .{});
        return null;
    };
    handle.* = .{ .conn = conn };
    return handle;
}

/// Asks the server to abort the statement `handle` is running. The one call
/// that may be made while another thread is using the connection.
pub export fn pg_gql_cancel(handle: *PgGqlConnection) void {
    handle.conn.cancel();
}

pub export fn pg_gql_close(handle: *PgGqlConnection) void {
    handle.conn.close();
    handle_allocator.destroy(handle);
}

pub const PgGqlSchema = struct {
    tenancy: ?engine.tenancy.Tenancy = null,
    arena: std.heap.ArenaAllocator,
    model: schema.SchemaModel,
    roles: engine.Registry = .{},
    types: graphql_schema.TypeSystem = .{},
    /// What the database is bound to; null for a schema never loaded from one.
    record: ?engine.isolation.Record = null,
};

pub export fn pg_gql_introspect_schema(handle: *PgGqlConnection) ?*PgGqlSchema {
    const allocator = handle_allocator;
    const schema_handle = allocator.create(PgGqlSchema) catch {
        setLastError("out of memory allocating schema handle", .{});
        return null;
    };
    schema_handle.* = .{ .arena = std.heap.ArenaAllocator.init(allocator), .model = .{} };
    var why: engine.Refusal = .{};
    introspect(schema_handle, handle, &why) catch |err| {
        if (why.message.len != 0) setLastError("schema introspection failed: {f}", .{why}) else setLastError("schema introspection failed: {t}", .{err});
        schema_handle.arena.deinit();
        allocator.destroy(schema_handle);
        return null;
    };
    return schema_handle;
}

fn introspect(schema_handle: *PgGqlSchema, handle: *PgGqlConnection, why: *engine.Refusal) !void {
    const a = schema_handle.arena.allocator();
    const record = try engine.isolation.read(a, handle.conn) orelse return error.ProjectNotSetUp;
    schema_handle.model = try executor.introspectLive(a, handle.conn);
    schema_handle.model.requires_tenant = record.model != .database;
    schema_handle.types = try graphql_schema.buildTypeSystem(a, &schema_handle.model, .{ .arena = a, .into = why });
    schema_handle.record = record;
}

pub export fn pg_gql_free_schema(handle: *PgGqlSchema) void {
    handle.arena.deinit();
    handle_allocator.destroy(handle);
}

/// Loads a schema from the same metadata JSON the server takes, including
/// its roles. Free with `pg_gql_free_schema`.
pub export fn pg_gql_load_project(handle: *PgGqlConnection, metadata_json: [*:0]const u8) ?*PgGqlSchema {
    const schema_handle = handle_allocator.create(PgGqlSchema) catch {
        setLastError("out of memory allocating schema handle", .{});
        return null;
    };
    schema_handle.* = .{ .arena = .init(handle_allocator), .model = .{} };
    var why: engine.Refusal = .{};
    loadProject(schema_handle, handle, std.mem.span(metadata_json), &why) catch |err| {
        setLastError("loading project failed: {f}", .{engine.Rejected{ .err = err, .why = why }});
        pg_gql_free_schema(schema_handle);
        return null;
    };
    return schema_handle;
}

fn loadProject(schema_handle: *PgGqlSchema, handle: *PgGqlConnection, metadata: []const u8, why: *engine.Refusal) !void {
    const a = schema_handle.arena.allocator();
    const record = try engine.isolation.read(a, handle.conn) orelse return error.ProjectNotSetUp;
    const config = try schema.metadata.parseReasoned(a, metadata, .{ .arena = a, .into = why });
    const rows = try executor.introspectRowsWithScope(a, handle.conn, true);
    const project = try engine.compileProject(a, .{ .rows = rows, .metadata = config }, why);
    schema_handle.model = project.model;
    // Where one database holds several tenants, nothing runs unpinned.
    schema_handle.model.requires_tenant = record.model != .database;
    schema_handle.record = record;
    schema_handle.roles = project.roles;
    schema_handle.types = project.types;
}

/// From here on every call for this schema must be `_as`, with claims that
/// carry the verified `iss` and `sub`, and is pinned to the manifest's served
/// tenant before it is planned. Returns 0, or -1 with the schema unchanged.
pub export fn pg_gql_require_tenancy(schema_handle: *PgGqlSchema, manifest_json: [*:0]const u8) c_int {
    const tenancy = loadTenancy(schema_handle, std.mem.span(manifest_json)) catch |err| {
        setLastError("loading tenancy failed: {t}", .{err});
        return -1;
    };
    schema_handle.tenancy = tenancy;
    schema_handle.model.requires_tenant = true;
    return 0;
}

fn loadTenancy(handle: *PgGqlSchema, manifest: []const u8) !engine.Tenancy {
    const tenancy = try engine.tenancy.Manifest.parse(handle.arena.allocator(), manifest);
    // This library does not bind metadata to a tenant's schema.
    if (tenancy.schema.len != 0 or tenancy.rows != null) return error.UnsupportedIsolation;
    try engine.isolation.admit(handle.record, &tenancy);
    return tenancy;
}

pub const PgGqlQueryResult = struct {
    parsed: std.json.Parsed(std.json.Value),
    /// Lazily rendered on first `pg_gql_result_json` call and cached here,
    /// since C callers want a JSON string, not a parsed std.json.Value tree.
    json_text: ?[:0]u8 = null,
};

/// Runs a single-root query with no role, so with no rules.
pub export fn pg_gql_query_graphql(
    conn_handle: *PgGqlConnection,
    schema_handle: *PgGqlSchema,
    query_text: [*:0]const u8,
) ?*PgGqlQueryResult {
    return answer(conn_handle, schema_handle, .query, null, query_text);
}

/// Runs a single-root query as `role` with the verified session claims in
/// `claims_json`, under the same planner as the server. The caller is trusted
/// to have authenticated the user those claims describe.
pub export fn pg_gql_query_graphql_as(
    conn_handle: *PgGqlConnection,
    schema_handle: *PgGqlSchema,
    role_name: [*:0]const u8,
    claims_json: [*:0]const u8,
    query_text: [*:0]const u8,
) ?*PgGqlQueryResult {
    return answer(conn_handle, schema_handle, .query, .{ .role = std.mem.span(role_name), .claims = std.mem.span(claims_json) }, query_text);
}

/// Runs a mutation document as `role`, in one transaction. The result is
/// `{"operation_results": [...]}`, one per root field in document order.
pub export fn pg_gql_mutate_graphql_as(
    conn_handle: *PgGqlConnection,
    schema_handle: *PgGqlSchema,
    role_name: [*:0]const u8,
    claims_json: [*:0]const u8,
    mutation_text: [*:0]const u8,
) ?*PgGqlQueryResult {
    return answer(conn_handle, schema_handle, .mutation, .{ .role = std.mem.span(role_name), .claims = std.mem.span(claims_json) }, mutation_text);
}

const Caller = struct { role: []const u8, claims: []const u8 };
const Operation = enum { query, mutation };

fn answer(conn_handle: *PgGqlConnection, schema_handle: *PgGqlSchema, operation: Operation, caller: ?Caller, text: [*:0]const u8) ?*PgGqlQueryResult {
    var arena = std.heap.ArenaAllocator.init(handle_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var session: ?engine.Session = null;
    var why: engine.Refusal = .{};
    return run(a, conn_handle, schema_handle, operation, caller, &session, std.mem.span(text), &why) catch |err| {
        if (why.message.len == 0) why = engine.refusalOf(a, err, session) catch .{ .code = "unexpected", .message = "out of memory" };
        setLastError("{s}: {f}", .{ why.code, why });
        return null;
    };
}

fn bindSession(a: std.mem.Allocator, schema_handle: *PgGqlSchema, role_name: []const u8, claims_json: []const u8) !engine.Session {
    const role = schema_handle.roles.getPtr(role_name) orelse return error.UnknownRole;
    const claims = try json.parse(a, claims_json);
    if (claims != .object) return error.InvalidClaims;
    const session: engine.Session = .{ .role = role, .claims = .{ .signed = claims.object } };
    const tenancy = if (schema_handle.tenancy) |*value| value else return session;
    return engine.pin(a, tenancy, .{
        .issuer = stringClaim(claims.object, "iss"),
        .subject = stringClaim(claims.object, "sub"),
    }, session);
}

fn stringClaim(claims: std.json.ObjectMap, name: []const u8) []const u8 {
    const value = claims.get(name) orelse return "";
    return if (value == .string) value.string else "";
}

fn run(a: std.mem.Allocator, conn_handle: *PgGqlConnection, schema_handle: *PgGqlSchema, operation: Operation, caller: ?Caller, bound_session: *?engine.Session, text: []const u8, why: *engine.Refusal) !*PgGqlQueryResult {
    const model = &schema_handle.model;
    if (caller) |named| bound_session.* = try bindSession(a, schema_handle, named.role, named.claims);
    const session = bound_session.*;
    if (session == null and model.requires_tenant) return error.TenantRequired;

    // Allocated before any statement runs, so nothing can fail after a commit.
    const result = try handle_allocator.create(PgGqlQueryResult);
    errdefer handle_allocator.destroy(result);
    const conn = conn_handle.conn;
    // The statements of one call end within the placement's validity.
    if (session) |bound| if (bound.tenant) |pinned| {
        conn.deadline_ms = pg_wire.monotonicMs() + pinned.valid_ms;
    };
    defer conn.deadline_ms = null;
    result.* = .{ .parsed = switch (operation) {
        .query => try executor.run(handle_allocator, conn, &try engine.planDocument(a, model, &schema_handle.types, text, session, why), model),
        .mutation => try executor.runMutation(handle_allocator, conn, &try engine.planMutationDocument(a, model, &schema_handle.types, text, session, why), model),
    } };
    return result;
}

pub export fn pg_gql_result_json(handle: *PgGqlQueryResult) ?[*:0]const u8 {
    if (handle.json_text == null) {
        const allocator = handle_allocator;
        const text = json.text(allocator, handle.parsed.value) catch |err| {
            setLastError("failed to serialize result: {t}", .{err});
            return null;
        };
        const z_text = allocator.allocSentinel(u8, text.len, 0) catch {
            allocator.free(text);
            setLastError("out of memory serializing result", .{});
            return null;
        };
        @memcpy(z_text, text);
        allocator.free(text);
        handle.json_text = z_text;
    }
    return handle.json_text.?.ptr;
}

pub export fn pg_gql_free_result(handle: *PgGqlQueryResult) void {
    const allocator = handle_allocator;
    if (handle.json_text) |text| allocator.free(text);
    handle.parsed.deinit();
    allocator.destroy(handle);
}

test "module compiles" {
    try std.testing.expect(true);
}
