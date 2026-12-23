//! Native commands: application-owned Zig handlers published as mutation
//! fields. A command shares the role registry, transaction, deadline and trace
//! of generated CRUD. Its SQL is reviewed application code: row grants do not
//! apply to it.

const std = @import("std");
const log = std.log.scoped(.engine);
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const executor = @import("executor");
const graphql_parser = @import("graphql_parser");
const graphql_schema = @import("graphql_schema");
const tenancy = @import("tenancy");
const roles_mod = @import("roles.zig");

const Role = roles_mod.Role;
pub const Claims = executor.select_policy.SessionClaims;

pub const Scalar = enum { Int, String, Boolean };
pub const Field = struct { name: []const u8, type: Scalar };

pub const Kind = enum {
    /// May write. A GraphQL mutation field.
    command,
    /// Runs in a read-only transaction. A GraphQL query field.
    query,
};

/// The REST binding of an operation.
pub const Rest = struct {
    method: std.http.Method = .POST,
    /// Under `/api/v1/`. A `{name}` segment is the argument of that name; the
    /// others come from the JSON body, or for GET from the query string.
    path: []const u8,
    status: std.http.Status = .ok,
    /// The `Location` of what a `.created` answer made: a path whose `{name}`
    /// segments are filled from result fields.
    location: []const u8 = "",
    /// A `GET` whose answer carries an `ETag` a caller may revalidate with.
    validator: bool = false,
};

/// A strong validator: these bytes and no others.
pub fn etag(arena: std.mem.Allocator, representation: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(representation, &digest, .{});
    return std.fmt.allocPrint(arena, "\"{s}\"", .{std.fmt.bytesToHex(digest, .lower)[0..32]});
}

/// Whether an `If-Match` or `If-None-Match` list names `tag`. `weak` lets a
/// `W/` entry match, as revalidating a read may and replacing a row may not.
pub fn tagListed(list: []const u8, tag: []const u8, weak: bool) bool {
    var entries = std.mem.splitScalar(u8, list, ',');
    while (entries.next()) |entry| {
        var candidate = std.mem.trim(u8, entry, " \t");
        if (std.mem.eql(u8, candidate, "*")) return true;
        if (std.mem.startsWith(u8, candidate, "W/")) {
            if (!weak) continue;
            candidate = candidate[2..];
        }
        if (std.mem.eql(u8, candidate, tag)) return true;
    }
    return false;
}

/// The name inside a `{name}` path segment.
pub fn parameter(segment: []const u8) ?[]const u8 {
    if (segment.len < 3 or segment[0] != '{' or segment[segment.len - 1] != '}') return null;
    return segment[1 .. segment.len - 1];
}

/// Whether `path` is one `template` names.
pub fn pathMatches(template: []const u8, path: []const u8) bool {
    var expected = std.mem.splitScalar(u8, template, '/');
    var given = std.mem.splitScalar(u8, path, '/');
    while (expected.next()) |segment| {
        const actual = given.next() orelse return false;
        if (parameter(segment) != null) {
            if (actual.len == 0) return false;
        } else if (!std.mem.eql(u8, segment, actual)) return false;
    }
    return given.next() == null;
}

/// Two templates some one path would satisfy with neither more specific.
fn ambiguous(a: []const u8, b: []const u8) bool {
    var left = std.mem.splitScalar(u8, a, '/');
    var right = std.mem.splitScalar(u8, b, '/');
    while (left.next()) |segment| {
        const other = right.next() orelse return false;
        if ((parameter(segment) == null) != (parameter(other) == null)) return false;
        if (parameter(segment) == null and !std.mem.eql(u8, segment, other)) return false;
    }
    return right.next() == null;
}

pub const Command = struct {
    /// The GraphQL field. Its result type is `<name>_result`.
    name: []const u8,
    /// All are required.
    arguments: []const Field = &.{},
    result: []const Field,
    /// Roles that may call it. The trusted operator always may.
    roles: []const []const u8 = &.{},
    /// Session claims the handler reads, e.g. "x-hasura-user-id".
    claims: []const []const u8 = &.{},
    /// Passed to the handler as `Context.state`: a service or its substitute.
    state: ?*anyopaque = null,
    kind: Kind = .command,
    /// An operation needs at least one of these bindings.
    graphql: bool = true,
    rest: ?Rest = null,
    run: *const fn (*Context) anyerror!void,
};

/// Bumped when a module written for the previous shape would misbehave.
pub const module_api = 1;

pub const Module = struct {
    id: []const u8,
    /// The contract the module was written for.
    api: u32 = 1,
    /// Ids of modules that must also be registered.
    requires: []const []const u8 = &.{},
    commands: []const Command = &.{},
};

/// All a handler gets. It has no pool, so it cannot open a second transaction.
pub const Context = struct {
    arena: std.mem.Allocator,
    arguments: *const ndc_ir.ArgumentMap,
    /// Null for the trusted operator, who has no claims.
    role: ?[]const u8,
    claims: ?Claims,
    trace_id: []const u8,
    transaction: *executor.Transaction,
    project: Surface,
    session: ?Session,
    state: ?*anyopaque,
    /// The pinned tenant. Raw SQL must scope itself to it.
    tenant: ?[]const u8,
    output: std.json.ObjectMap = .empty,
    rejection: ?[]const u8 = null,
    /// The caller's `If-Match`, over REST `PUT` and `DELETE`.
    if_match: ?[]const u8 = null,
    checked: bool = false,

    /// Refuses the write unless the caller saw `current`, the resource as its
    /// `GET` answers it: the same fields in the same order. Lock the row first,
    /// so two writers cannot both pass.
    pub fn precondition(self: *Context, current: anytype) !void {
        self.checked = true;
        const wanted = self.if_match orelse return;
        const representation = try std.json.Stringify.valueAlloc(self.arena, current, .{});
        if (!tagListed(wanted, try etag(self.arena, representation), false)) return self.reject("precondition_failed");
    }

    /// A generated query document, planned under the caller's grants and run in
    /// this transaction. Returns the row set, `{"rows": [...]}`.
    pub fn read(self: *Context, document: []const u8) !std.json.Value {
        const query_plan = try self.project.planRead(self.arena, document, self.session);
        return executor.runInTransaction(self.arena, self.transaction, &query_plan, self.project.model);
    }

    /// A generated single-root mutation, planned under the caller's grants and
    /// run in this transaction.
    pub fn write(self: *Context, document: []const u8) !std.json.Value {
        const operation = try self.project.planWrite(self.arena, document, self.session);
        // A command reads the plain result document: one write, its columns.
        if (operation.batch != null or operation.nested != null or operation.call != null or operation.returning.len != 0) return error.UnsupportedReturningField;
        return executor.writeInTransaction(self.arena, self.transaction, &operation, self.project.model);
    }

    /// One statement inside the request's transaction. Row grants do not apply.
    pub fn query(self: *Context, sql: []const u8, params: []const executor.QueryParam) !executor.QueryResult {
        return self.transaction.query(sql, params);
    }

    pub fn int(self: *const Context, name: []const u8) i64 {
        return self.arguments.get(name).?.integer;
    }

    /// A verified session claim as an integer.
    pub fn claimInt(self: *const Context, name: []const u8) !i64 {
        const claims = self.claims orelse return error.MissingSessionClaim;
        const value = try claims.scalarValue("Int", name);
        return switch (value) {
            .integer => |integer| integer,
            else => error.InvalidSessionClaim,
        };
    }

    pub fn set(self: *Context, name: []const u8, value: std.json.Value) !void {
        try self.output.put(self.arena, name, value);
    }

    /// Refuses the request with a stable code the client can act on. The whole
    /// transaction rolls back.
    pub fn reject(self: *Context, code: []const u8) error{CommandRejected} {
        self.rejection = code;
        return error.CommandRejected;
    }
};

/// The generated CRUD a command can call, supplied by the engine.
pub const Surface = struct {
    model: *const schema.SchemaModel,
    types: *const graphql_schema.TypeSystem,
    planReadFn: *const fn (std.mem.Allocator, *const schema.SchemaModel, *const graphql_schema.TypeSystem, []const u8, ?Session) anyerror!ndc_ir.Query,
    planWriteFn: *const fn (std.mem.Allocator, *const schema.SchemaModel, *const graphql_schema.TypeSystem, []const u8, ?Session) anyerror!ndc_ir.MutationRequest,

    fn planRead(self: Surface, arena: std.mem.Allocator, document: []const u8, session: ?Session) !ndc_ir.Query {
        return self.planReadFn(arena, self.model, self.types, document, session);
    }

    fn planWrite(self: Surface, arena: std.mem.Allocator, document: []const u8, session: ?Session) !ndc_ir.MutationOperation {
        const request = try self.planWriteFn(arena, self.model, self.types, document, session);
        if (request.operations.len != 1) return error.ExpectedOneMutationRoot;
        return request.operations[0];
    }
};

pub const Published = struct {
    command: *const Command,
    module: []const u8 = "",
    allowed: []const *const Role,
};

pub const Commands = struct {
    items: []const Published = &.{},

    pub fn find(self: *const Commands, name: []const u8) ?*const Published {
        for (self.items) |*published| {
            if (std.mem.eql(u8, published.command.name, name)) return published;
        }
        return null;
    }

    /// The field GraphQL publishes under `name`.
    pub fn field(self: *const Commands, name: []const u8) ?*const Published {
        const published = self.find(name) orelse return null;
        return if (published.command.graphql) published else null;
    }

    /// The operation bound to `path`, preferring one bound to `method` and
    /// then the path spelled out over one with parameters. HEAD is a GET.
    pub fn bound(self: *const Commands, method: std.http.Method, path: []const u8) ?*const Published {
        const wanted: std.http.Method = if (method == .HEAD) .GET else method;
        var best: ?*const Published = null;
        var score: u8 = 0;
        for (self.items) |*published| {
            const rest = published.command.rest orelse continue;
            if (!pathMatches(rest.path, path)) continue;
            const rank = 1 + @as(u8, if (rest.method == wanted) 2 else 0) + @intFromBool(std.mem.eql(u8, rest.path, path));
            if (rank > score) {
                best = published;
                score = rank;
            }
        }
        return best;
    }

    /// The `Allow` of a path: what is bound to it, and what that implies.
    pub fn allow(self: *const Commands, path: []const u8, buffer: []u8) []const u8 {
        var writer = std.Io.Writer.fixed(buffer);
        for ([_]std.http.Method{ .GET, .POST, .PUT, .DELETE }) |method| {
            const found = self.bound(method, path) orelse continue;
            if (found.command.rest.?.method != method) continue;
            writer.writeAll(if (method == .GET) "GET, HEAD, " else switch (method) {
                .POST => "POST, ",
                .PUT => "PUT, ",
                else => "DELETE, ",
            }) catch break;
        }
        writer.writeAll("OPTIONS") catch {};
        return writer.buffered();
    }
};

pub const PublishError = std.mem.Allocator.Error || error{
    DuplicateModule,
    /// Written for another module contract.
    IncompatibleModule,
    MissingModule,
    DependencyCycle,
    InvalidCommand,
    SchemaCollision,
    UnknownRole,
    /// An operation no caller could reach.
    UnboundOperation,
    /// A GET that could write, or a path outside `/api/v1/`.
    UnsafeBinding,
};

fn findModule(modules: []const Module, id: []const u8) ?usize {
    for (modules, 0..) |module, index| {
        if (std.mem.eql(u8, module.id, id)) return index;
    }
    return null;
}

const Mark = enum { unvisited, visiting, done };

fn checkDependencies(modules: []const Module, marks: []Mark, index: usize) PublishError!void {
    switch (marks[index]) {
        .done => return,
        .visiting => return error.DependencyCycle,
        .unvisited => {},
    }
    marks[index] = .visiting;
    for (modules[index].requires) |id| {
        try checkDependencies(modules, marks, findModule(modules, id) orelse return error.MissingModule);
    }
    marks[index] = .done;
}

fn checkModules(arena: std.mem.Allocator, modules: []const Module) PublishError!void {
    for (modules, 0..) |module, index| {
        if (findModule(modules, module.id) != index) return error.DuplicateModule;
        if (module.api != module_api) return error.IncompatibleModule;
    }
    const marks = try arena.alloc(Mark, modules.len);
    @memset(marks, .unvisited);
    for (0..modules.len) |index| try checkDependencies(modules, marks, index);
}

fn isName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0]) or std.mem.startsWith(u8, name, "__")) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

fn hasField(types: *const graphql_schema.TypeSystem, type_name: []const u8, name: []const u8) bool {
    const definition = types.get(type_name) orelse return false;
    for (definition.object.fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return true;
    }
    return false;
}

fn typeRef(arena: std.mem.Allocator, scalar: Scalar) !graphql_schema.TypeRef {
    const inner = try arena.create(graphql_schema.TypeRef);
    inner.* = .{ .named = @tagName(scalar) };
    return .{ .non_null = inner };
}

/// Adds one operation's field and result type to a published schema.
fn addField(arena: std.mem.Allocator, types: *graphql_schema.TypeSystem, command: *const Command) PublishError!void {
    if (!command.graphql) return;
    const result_name = try std.fmt.allocPrint(arena, "{s}_result", .{command.name});
    if (types.types.contains(result_name)) return error.SchemaCollision;

    const arguments = try arena.alloc(graphql_schema.FieldArgument, command.arguments.len);
    for (command.arguments, arguments) |argument, *out|
        out.* = .{ .name = argument.name, .type = try typeRef(arena, argument.type) };
    const results = try arena.alloc(graphql_schema.ObjectField, command.result.len);
    for (command.result, results) |result, *out|
        out.* = .{ .name = result.name, .type = try typeRef(arena, result.type) };
    for (std.enums.values(Scalar)) |scalar|
        if (!types.types.contains(@tagName(scalar)))
            try types.types.put(arena, @tagName(scalar), .{ .scalar = @tagName(scalar) });
    try types.types.put(arena, result_name, .{ .object = .{ .name = result_name, .fields = results } });

    const root = switch (command.kind) {
        .query => types.query_type_name,
        .command => types.mutation_type_name orelse "mutation_root",
    };
    const existing: []const graphql_schema.ObjectField = if (types.get(root)) |definition| definition.object.fields else &.{};
    const fields = try arena.alloc(graphql_schema.ObjectField, existing.len + 1);
    @memcpy(fields[0..existing.len], existing);
    const result_type = try arena.create(graphql_schema.TypeRef);
    result_type.* = .{ .named = result_name };
    fields[existing.len] = .{ .name = command.name, .type = .{ .non_null = result_type }, .arguments = arguments };
    try types.types.put(arena, root, .{ .object = .{ .name = root, .fields = fields } });
    if (command.kind == .command) types.mutation_type_name = root;
}

fn checkBindings(command: *const Command, published: []const Published) PublishError!void {
    const rest = command.rest orelse return if (command.graphql) {} else error.UnboundOperation;
    if (!std.mem.startsWith(u8, rest.path, "/api/v1/") or std.mem.indexOfAny(u8, rest.path, "?# ") != null)
        return error.UnsafeBinding;
    switch (rest.method) {
        // A method that changes things runs a command; GET only reads.
        .POST => {},
        .PUT, .DELETE => if (command.kind != .command) return error.UnsafeBinding,
        .GET => if (command.kind != .query) return error.UnsafeBinding,
        else => return error.UnsafeBinding,
    }
    // The engine serves these itself.
    for ([_][]const u8{ "/api/v1/pages/", "/api/v1/objects/" }) |own| if (std.mem.startsWith(u8, rest.path, own)) return error.UnsafeBinding;
    try checkTemplate(rest.path, command.arguments);
    if (rest.validator and rest.method != .GET) return error.UnsafeBinding;
    if (rest.location.len != 0) {
        if (rest.status != .created or !std.mem.startsWith(u8, rest.location, "/api/v1/")) return error.UnsafeBinding;
        try checkTemplate(rest.location, command.result);
    }
    for (published) |other| {
        const taken = other.command.rest orelse continue;
        if (taken.method == rest.method and ambiguous(taken.path, rest.path)) return error.SchemaCollision;
    }
}

/// Every `{name}` segment names one of `fields`, once.
fn checkTemplate(template: []const u8, fields: []const Field) PublishError!void {
    var segments = std.mem.splitScalar(u8, template, '/');
    var seen: usize = 0;
    var used: [8][]const u8 = undefined;
    while (segments.next()) |segment| {
        const name = parameter(segment) orelse {
            if (std.mem.indexOfAny(u8, segment, "{}") != null) return error.UnsafeBinding;
            continue;
        };
        for (fields) |field| {
            if (std.mem.eql(u8, field.name, name)) break;
        } else return error.UnsafeBinding;
        for (used[0..seen]) |previous| if (std.mem.eql(u8, previous, name)) return error.UnsafeBinding;
        if (seen == used.len) return error.UnsafeBinding;
        used[seen] = name;
        seen += 1;
    }
}

/// Validates the modules against the compiled schema and publishes their
/// commands to the operator's schema and each granted role's. Nothing may use
/// the schema while this runs.
pub fn publish(
    arena: std.mem.Allocator,
    types: *graphql_schema.TypeSystem,
    registry: *roles_mod.Registry,
    modules: []const Module,
) PublishError!Commands {
    try checkModules(arena, modules);
    var published: std.ArrayListUnmanaged(Published) = .empty;
    for (modules) |module| for (module.commands) |*command| {
        if (!isName(command.name) or command.result.len == 0) return error.InvalidCommand;
        for (command.arguments) |argument| if (!isName(argument.name)) return error.InvalidCommand;
        for (command.result) |field| if (!isName(field.name)) return error.InvalidCommand;
        // Generated write names are read by prefix elsewhere.
        for ([_][]const u8{ "insert_", "update_", "delete_" }) |prefix|
            if (std.mem.startsWith(u8, command.name, prefix)) return error.SchemaCollision;
        if (hasField(types, types.query_type_name, command.name) or
            hasField(types, types.mutation_type_name orelse "mutation_root", command.name)) return error.SchemaCollision;
        for (published.items) |other|
            if (std.mem.eql(u8, other.command.name, command.name)) return error.SchemaCollision;
        try checkBindings(command, published.items);

        try addField(arena, types, command);
        const allowed = try arena.alloc(*const Role, command.roles.len);
        for (command.roles, allowed) |name, *out| {
            const role = registry.getPtr(name) orelse return error.UnknownRole;
            try addField(arena, &role.type_system, command);
            for (command.claims) |claim| {
                if (!schema.metadata.validSessionClaimName(claim)) return error.InvalidCommand;
                try role.claim_names.put(arena, claim, {});
            }
            out.* = role;
        }
        try published.append(arena, .{ .command = command, .module = module.id, .allowed = allowed });
    };
    return .{ .items = try published.toOwnedSlice(arena) };
}

pub const Session = struct {
    role: *const Role,
    claims: Claims,
    /// Set by `pin`. Required when the project has tenants.
    tenant: ?tenancy.Pinned = null,
};

/// Returns `session` pinned to the caller's tenant.
pub fn pin(arena: std.mem.Allocator, serving: *const tenancy.Tenancy, identity: tenancy.Identity, session: Session) tenancy.PinError!Session {
    const bound = try tenancy.pin(arena, serving, identity, session.role.name, switch (session.claims) {
        .signed => |signed| signed,
        .values => |values| values.*,
        // Headers are not a verified identity.
        .headers => return error.InvalidIdentity,
    });
    var pinned = session;
    pinned.claims = .{ .signed = bound.claims };
    pinned.tenant = bound.pinned;
    return pinned;
}

fn authorize(published: *const Published, session: ?Session) error{CommandDenied}!void {
    const bound = session orelse return;
    for (published.allowed) |role| {
        if (role == bound.role) return;
    }
    return error.CommandDenied;
}

fn checkArguments(command: *const Command, arguments: *const ndc_ir.ArgumentMap) error{InvalidArgumentType}!void {
    if (arguments.count() != command.arguments.len) return error.InvalidArgumentType;
    for (command.arguments) |argument| {
        const value = arguments.get(argument.name) orelse return error.InvalidArgumentType;
        if (!matches(argument.type, value)) return error.InvalidArgumentType;
    }
}

/// Authorizes one GraphQL call and lowers it to what `executor` runs.
pub fn plan(arena: std.mem.Allocator, published: *const Published, field: graphql_parser.Field, session: ?Session) !ndc_ir.MutationOperation {
    try authorize(published, session);
    const operation = try graphql_parser.lowerMutationFieldWithSchema(arena, field, null);
    if (operation.fields == null) return error.InvalidArgumentType;
    try checkArguments(published.command, &operation.arguments);
    return operation;
}

/// `plan` for a typed call: REST and Zig. Every result field is returned.
pub fn planCall(arena: std.mem.Allocator, published: *const Published, arguments: std.json.ObjectMap, session: ?Session) !ndc_ir.MutationOperation {
    try authorize(published, session);
    var operation = ndc_ir.MutationOperation{ .name = published.command.name };
    var entries = arguments.iterator();
    while (entries.next()) |entry| try operation.arguments.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    try checkArguments(published.command, &operation.arguments);
    var fields: ndc_ir.FieldSelection = .{};
    for (published.command.result) |result|
        try fields.put(arena, result.name, .{ .column = .{ .column = result.name } });
    operation.fields = fields;
    return operation;
}

fn matches(scalar: Scalar, value: std.json.Value) bool {
    return switch (scalar) {
        .Int => value == .integer,
        .String => value == .string,
        .Boolean => value == .bool,
    };
}

/// Runs one planned operation in its own transaction, read-only for a query.
/// The result is `{"operation_results": [...]}`.
pub fn run(
    allocator: std.mem.Allocator,
    connection: anytype,
    commands: *const Commands,
    invocation: *Invocation,
    published: *const Published,
    operation: ndc_ir.MutationOperation,
    session: ?Session,
    project: Surface,
) !std.json.Parsed(std.json.Value) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const operations = try arena.allocator().dupe(ndc_ir.MutationOperation, &.{operation});
    const request = ndc_ir.MutationRequest{
        .operations = operations,
        .session = if (published.command.kind == .command) try @import("root.zig").sessionDocument(arena.allocator(), session) else null,
    };
    const procedures = try invocation.bind(arena.allocator(), commands, operations, session, project);
    return switch (published.command.kind) {
        .command => executor.runMutationWith(allocator, connection, &request, project.model, procedures),
        .query => executor.runReadOnlyWith(allocator, connection, &request, project.model, procedures),
    };
}

/// A caller's promise that two requests with one `key` are one request.
pub const Idempotency = struct {
    key: []const u8,
    /// How long the receipt is kept.
    seconds: u32 = 24 * 60 * 60,

    /// A key is 1 to 255 visible ASCII characters.
    pub fn valid(key: []const u8) bool {
        if (key.len == 0 or key.len > 255) return false;
        for (key) |byte| if (byte < 0x21 or byte > 0x7e) return false;
        return true;
    }
};

/// Whose key it is: the tenant and the user. A session without a user id is
/// told apart by everything it claims, so no caller reads another's result.
fn receiptScope(arena: std.mem.Allocator, session: ?Session) ![]const u8 {
    const scoped = session orelse return std.json.Stringify.valueAlloc(arena, .{ null, null }, .{});
    const tenant: ?[]const u8 = if (scoped.tenant) |pinned| pinned.id else null;
    const principal = scoped.claims.scalarValue("String", "x-hasura-user-id") catch
        try scoped.claims.document(arena, scoped.role.name);
    return std.json.Stringify.valueAlloc(arena, .{ tenant, principal }, .{});
}

/// The typed input and the contract it was given under.
fn fingerprint(arena: std.mem.Allocator, command: *const Command, arguments: *const ndc_ir.ArgumentMap) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    for (command.arguments) |argument| {
        std.json.Stringify.value(.{ argument.name, argument.type, arguments.get(argument.name) }, .{}, &text.writer) catch return error.OutOfMemory;
    }
    for (command.result) |field| {
        std.json.Stringify.value(.{ field.name, field.type }, .{}, &text.writer) catch return error.OutOfMemory;
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text.written(), &digest, .{});
    return arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

const Claim = union(enum) {
    /// The command has to run, and its result be recorded.
    run: [4]executor.QueryParam,
    /// It already committed, with this result.
    done: []const u8,
    reused,
};

/// Takes the key inside the command's transaction. A concurrent holder is
/// waited for: PostgreSQL blocks the insert until it commits or rolls back.
fn takeReceipt(arena: std.mem.Allocator, transaction: *executor.Transaction, idempotency: Idempotency, command: *const Command, session: ?Session, arguments: *const ndc_ir.ArgumentMap) !Claim {
    const scope: executor.QueryParam = .{ .text = try receiptScope(arena, session) };
    const name: executor.QueryParam = .{ .text = command.name };
    const key: executor.QueryParam = .{ .text = idempotency.key };
    const print = try fingerprint(arena, command, arguments);
    const at = "scope = $1 AND command = $2 AND key = $3";

    var expired = try transaction.query("DELETE FROM pggql_control.receipt WHERE " ++ at ++ " AND expires_at <= now()", &.{ scope, name, key });
    expired.deinit();
    var taken = try transaction.query(
        \\INSERT INTO pggql_control.receipt (scope, command, key, fingerprint, expires_at)
        \\VALUES ($1, $2, $3, $4, now() + make_interval(secs => $5)) ON CONFLICT (scope, command, key) DO NOTHING RETURNING 1
    , &.{ scope, name, key, .{ .text = print }, .{ .text = try std.fmt.allocPrint(arena, "{d}", .{idempotency.seconds}) } });
    defer taken.deinit();
    if (taken.rows.len != 0) {
        // A few stale receipts go with each new one, so none needs a sweeper.
        var swept = try transaction.query(
            \\DELETE FROM pggql_control.receipt WHERE ctid IN (SELECT ctid FROM pggql_control.receipt
            \\  WHERE expires_at <= now() LIMIT 20 FOR UPDATE SKIP LOCKED)
        , &.{});
        swept.deinit();
        return .{ .run = .{ scope, name, key, .{ .null_ = {} } } };
    }
    var held = try transaction.query("SELECT fingerprint, result FROM pggql_control.receipt WHERE " ++ at, &.{ scope, name, key });
    defer held.deinit();
    if (held.rows.len == 0) return error.ReceiptLost;
    if (!std.mem.eql(u8, held.rows[0].columns[0].?, print)) return .reused;
    return .{ .done = try arena.dupe(u8, held.rows[0].columns[1] orelse return error.ReceiptLost) };
}

/// The declared result fields a call asked for.
fn select(arena: std.mem.Allocator, command: *const Command, operation: *const ndc_ir.MutationOperation, output: std.json.ObjectMap) !std.json.Value {
    var selected: std.json.ObjectMap = .empty;
    var fields = operation.fields.?.iterator();
    while (fields.next()) |entry| {
        const name = entry.value_ptr.column.column;
        const declared = for (command.result) |field| {
            if (std.mem.eql(u8, field.name, name)) break field;
        } else return error.CommandFailed;
        const value = output.get(name) orelse return error.CommandFailed;
        if (!matches(declared.type, value)) return error.CommandFailed;
        try selected.put(arena, entry.key_ptr.*, value);
    }
    return .{ .object = selected };
}

/// One request's commands. `rejection` holds the code of a refused call.
pub const Invocation = struct {
    rejection: ?[]const u8 = null,
    /// Set for a request that carries a key. It covers one command.
    idempotency: ?Idempotency = null,
    /// The request's `If-Match`. With it, the handler must call
    /// `Context.precondition` or the write is undone.
    if_match: ?[]const u8 = null,

    const Binding = struct {
        invocation: *Invocation,
        published: *const Published,
        session: ?Session,
        project: Surface,
    };

    /// The procedures `operations` needs, bound to the caller.
    pub fn bind(
        self: *Invocation,
        arena: std.mem.Allocator,
        commands: *const Commands,
        operations: []const ndc_ir.MutationOperation,
        session: ?Session,
        project: Surface,
    ) ![]const executor.Procedure {
        if (project.model.requires_tenant and (session == null or session.?.tenant == null)) return error.TenantRequired;
        var procedures: std.ArrayListUnmanaged(executor.Procedure) = .empty;
        for (operations) |operation| {
            const published = commands.find(operation.name) orelse continue;
            const binding = try arena.create(Binding);
            binding.* = .{ .invocation = self, .published = published, .session = session, .project = project };
            try procedures.append(arena, .{ .name = published.command.name, .context = binding, .invoke = invoke });
        }
        return procedures.toOwnedSlice(arena);
    }

    fn invoke(
        opaque_binding: *anyopaque,
        arena: std.mem.Allocator,
        transaction: *executor.Transaction,
        operation: *const ndc_ir.MutationOperation,
    ) executor.MutationError!std.json.Value {
        const binding: *Binding = @ptrCast(@alignCast(opaque_binding));
        const command = binding.published.command;
        var context = Context{
            .arena = arena,
            .arguments = &operation.arguments,
            .role = if (binding.session) |session| session.role.name else null,
            .claims = if (binding.session) |session| session.claims else null,
            .trace_id = executor.traceId(),
            .transaction = transaction,
            .project = binding.project,
            .session = binding.session,
            .tenant = if (binding.session) |session| if (session.tenant) |pinned| pinned.id else null else null,
            .state = command.state,
            .if_match = binding.invocation.if_match,
        };
        var receipt: ?[4]executor.QueryParam = null;
        if (binding.invocation.idempotency) |idempotency| {
            const claimed = takeReceipt(arena, transaction, idempotency, command, binding.session, &operation.arguments) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return transaction.failed orelse error.CommandFailed,
            };
            switch (claimed) {
                .run => |at| receipt = at,
                .reused => {
                    binding.invocation.rejection = "idempotency_key_reused";
                    return error.CommandRejected;
                },
                // Authorized again above; the handler does not run again.
                .done => |text| {
                    const output = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.CommandFailed;
                    if (output != .object) return error.CommandFailed;
                    return select(arena, command, operation, output.object) catch |err| switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => error.CommandFailed,
                    };
                },
            }
        }
        const outcome = command.run(&context);
        // A handler cannot swallow a database failure or its own rejection.
        if (transaction.failed) |err| return err;
        if (context.rejection) |code| {
            binding.invocation.rejection = code;
            return error.CommandRejected;
        }
        outcome catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("command {s} failed trace={s}: {t}", .{ command.name, context.trace_id, err });
                return error.CommandFailed;
            },
        };

        if (context.if_match != null and !context.checked) {
            log.warn("command {s} takes If-Match and never checked it trace={s}", .{ command.name, context.trace_id });
            return error.CommandFailed;
        }
        if (receipt) |*at| {
            // The whole result: a replay may select other fields.
            for (command.result) |field| {
                const value = context.output.get(field.name) orelse return error.CommandFailed;
                if (!matches(field.type, value)) return error.CommandFailed;
            }
            at[3] = .{ .text = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = context.output }, .{}) };
            var kept = try transaction.query("UPDATE pggql_control.receipt SET result = $4 WHERE scope = $1 AND command = $2 AND key = $3", at);
            kept.deinit();
        }
        return select(arena, command, operation, context.output) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CommandFailed,
        };
    }
};

fn testHandler(_: *Context) anyerror!void {}

test "commands: paths match by segment and templates that could collide are refused" {
    try std.testing.expect(pathMatches("/api/v1/a/{id}", "/api/v1/a/7"));
    for ([_][]const u8{ "/api/v1/a", "/api/v1/a/", "/api/v1/a/7/b", "/api/v1/b/7" }) |path|
        try std.testing.expect(!pathMatches("/api/v1/a/{id}", path));
    try std.testing.expect(ambiguous("/api/v1/a/{id}", "/api/v1/a/{other}"));
    try std.testing.expect(!ambiguous("/api/v1/a/{id}", "/api/v1/a/mine"));
    const fields = &[_]Field{.{ .name = "id", .type = .Int }};
    try checkTemplate("/api/v1/a/{id}", fields);
    for ([_][]const u8{ "/api/v1/a/{missing}", "/api/v1/{id}/{id}", "/api/v1/a/x{id}" }) |template|
        try std.testing.expectError(error.UnsafeBinding, checkTemplate(template, fields));
}

test "commands: missing modules, cycles, collisions and unknown roles are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const result = &[_]Field{.{ .name = "id", .type = .Int }};
    const good = Command{ .name = "reserve", .result = result, .run = testHandler };
    const Case = struct { modules: []const Module, expected: PublishError };
    const cases = [_]Case{
        .{ .modules = &.{ .{ .id = "a" }, .{ .id = "a" } }, .expected = error.DuplicateModule },
        .{ .modules = &.{.{ .id = "a", .api = module_api + 1 }}, .expected = error.IncompatibleModule },
        .{ .modules = &.{.{ .id = "a", .requires = &.{"b"} }}, .expected = error.MissingModule },
        .{ .modules = &.{ .{ .id = "a", .requires = &.{"b"} }, .{ .id = "b", .requires = &.{"a"} } }, .expected = error.DependencyCycle },
        .{ .modules = &.{ .{ .id = "a", .commands = &.{good} }, .{ .id = "b", .commands = &.{good} } }, .expected = error.SchemaCollision },
        .{ .modules = &.{.{ .id = "a", .commands = &.{.{ .name = "album", .result = result, .run = testHandler }} }}, .expected = error.SchemaCollision },
        .{ .modules = &.{.{ .id = "a", .commands = &.{.{ .name = "insert_thing", .result = result, .run = testHandler }} }}, .expected = error.SchemaCollision },
        .{ .modules = &.{.{ .id = "a", .commands = &.{.{ .name = "bad name", .result = result, .run = testHandler }} }}, .expected = error.InvalidCommand },
        .{ .modules = &.{.{ .id = "a", .commands = &.{.{ .name = "x", .result = result, .roles = &.{"nobody"}, .run = testHandler }} }}, .expected = error.UnknownRole },
        .{ .modules = &.{.{ .id = "a", .commands = &.{.{ .name = "x", .result = result, .graphql = false, .run = testHandler }} }}, .expected = error.UnboundOperation },
        .{ .modules = &.{.{ .id = "a", .commands = &.{.{ .name = "x", .result = result, .rest = .{ .method = .GET, .path = "/api/v1/x" }, .run = testHandler }} }}, .expected = error.UnsafeBinding },
        .{ .modules = &.{.{ .id = "a", .commands = &.{.{ .name = "x", .result = result, .rest = .{ .path = "/hooks/x" }, .run = testHandler }} }}, .expected = error.UnsafeBinding },
        .{ .modules = &.{.{ .id = "a", .commands = &.{
            .{ .name = "x", .result = result, .rest = .{ .path = "/api/v1/x" }, .run = testHandler },
            .{ .name = "y", .result = result, .rest = .{ .path = "/api/v1/x" }, .run = testHandler },
        } }}, .expected = error.SchemaCollision },
    };
    for (cases) |case| {
        var types: graphql_schema.TypeSystem = .{};
        try types.types.put(a, "query_root", .{ .object = .{ .name = "query_root", .fields = &.{.{ .name = "album", .type = .{ .named = "Int" } }} } });
        var registry: roles_mod.Registry = .{};
        try std.testing.expectError(case.expected, publish(a, &types, &registry, case.modules));
    }

    var types: graphql_schema.TypeSystem = .{};
    var registry: roles_mod.Registry = .{};
    const commands = try publish(a, &types, &registry, &.{
        .{ .id = "b", .requires = &.{"a"}, .commands = &.{good} }, .{ .id = "a" },
    });
    try std.testing.expect(commands.find("reserve") != null);
    try std.testing.expectEqualStrings("mutation_root", types.mutation_type_name.?);
}
