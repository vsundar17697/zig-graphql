//! The one authorized planner. HTTP, Zig and C callers bind a session here, so
//! a role sees the same schema, rows and denials through every entry point.

const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const sql_gen = @import("sql_gen");
const executor = @import("executor");
const graphql_parser = @import("graphql_parser");
const graphql_schema = @import("graphql_schema");

pub const roles = @import("roles.zig");
pub const persisted = @import("persisted.zig");
pub const commands = @import("commands.zig");
pub const Command = commands.Command;
pub const Module = commands.Module;
pub const Context = commands.Context;
pub const Commands = commands.Commands;
pub const Invocation = commands.Invocation;
pub const planCommand = commands.plan;
pub const planCall = commands.planCall;
pub const run = commands.run;
pub const Role = roles.Role;
pub const Registry = roles.Registry;
pub const compileRoles = roles.compile;
pub const Claims = executor.select_policy.SessionClaims;

/// Everything derived from a catalog and metadata. All of it lives in the
/// arena given to `compileProject`.
pub const Project = struct {
    model: schema.SchemaModel,
    types: graphql_schema.TypeSystem,
    roles: Registry,
    commands: Commands = .{},
    endpoints: []const endpoints.Endpoint = &.{},
    documents: persisted.Documents = .empty,

    /// Publishes application commands. Call once, before serving.
    pub fn publishCommands(self: *Project, arena: std.mem.Allocator, modules: []const Module) !void {
        self.commands = try commands.publish(arena, &self.types, &self.roles, modules);
    }
};

pub const endpoints = @import("endpoints.zig");
pub const tenancy = @import("tenancy.zig");
pub const isolation = @import("isolation.zig");
pub const bundle = @import("bundle.zig");
pub const revision = @import("revision.zig");
pub const Tenancy = tenancy.Tenancy;

fn admit(model: *const schema.SchemaModel, session: ?Session) error{TenantRequired}!void {
    if (model.requires_tenant and (session == null or session.?.tenant == null)) return error.TenantRequired;
}

/// The one way metadata becomes a schema: tracked tables, public names,
/// relationships and roles, identically for the server and embedded hosts.
pub fn compileProject(arena: std.mem.Allocator, rows: schema.IntrospectionRows, tables: ?[]const []const u8, metadata: ?schema.metadata.Metadata) !Project {
    const tracked = if (metadata) |config| config.tables else tables;
    for (tracked orelse &.{}) |table| {
        if (std.mem.startsWith(u8, table, isolation.control_schema ++ ".")) return error.ReservedSchema;
    }
    var model = try schema.buildTrackedSchemaModel(arena, rows, .{
        .tables = if (metadata) |config| config.tables else tables,
        .collection_names = if (metadata) |config| config.collection_names else .{},
        .column_names = if (metadata) |config| config.column_names else .{},
        .enum_tables = if (metadata) |config| config.enum_tables else &.{},
        .report_unsupported = executor.reportUnsupported,
    });
    if (metadata) |config| {
        try schema.metadata.compileRelationships(arena, &model, config);
        try schema.metadata.compileRootNames(arena, &model, config);
    }
    const types = try graphql_schema.buildTypeSystem(arena, &model);
    const compiled = try compileRoles(arena, &model, if (metadata) |config| config.roles else &.{});
    return .{
        .model = model,
        .types = types,
        .roles = compiled,
        .endpoints = try endpoints.compile(arena, &model, &types, &compiled, if (metadata) |config| config.endpoints else &.{}),
        .documents = try persisted.compile(arena, if (metadata) |config| config.persisted else &.{}),
    };
}

/// A verified caller. `null` in its place means a trusted operator.
pub const Session = commands.Session;

/// Lowers, authorizes and renders one query root. Touches no database, so a
/// rejected request never takes a connection.
pub fn planRead(arena: std.mem.Allocator, model: *const schema.SchemaModel, field: graphql_parser.Field, session: ?Session) !ndc_ir.Query {
    try admit(model, session);
    const visible = if (session) |bound| &bound.role.schema_model else model;
    var query = try graphql_parser.lowerRootField(arena, field, visible);
    if (session) |bound|
        query = try executor.select_policy.applyRole(arena, &query, model, bound.role.grants, bound.claims);
    _ = try sql_gen.generate(arena, &query, model);
    return query;
}

/// The write counterpart of `planRead`, for one mutation root.
pub fn planWrite(arena: std.mem.Allocator, model: *const schema.SchemaModel, field: graphql_parser.Field, session: ?Session) !ndc_ir.MutationOperation {
    try admit(model, session);
    var operation = try graphql_parser.lowerMutationFieldWithSchema(arena, field, model);
    if (session) |bound|
        operation = try executor.write_policy.applyForRole(arena, operation, model, bound.role.grants, bound.claims);
    _ = try sql_gen.generateMutation(arena, &operation, model);
    return operation;
}

fn resolveDocument(arena: std.mem.Allocator, admin_types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session) !graphql_parser.ResolvedOperation {
    const types = if (session) |bound| &bound.role.type_system else admin_types;
    const document = try graphql_parser.parse(arena, text);
    const coerced = try graphql_schema.resolveOperation(arena, &document, null, null, types);
    return graphql_schema.validateArguments(arena, coerced, types);
}

/// Parses a single-root query document against the caller's published schema
/// and plans it. For embedded hosts; HTTP resolves multi-root documents itself.
pub fn planDocument(arena: std.mem.Allocator, model: *const schema.SchemaModel, admin_types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session) !ndc_ir.Query {
    const resolved = try resolveDocument(arena, admin_types, text, session);
    if (resolved.operation_type != .query or resolved.root_fields.len != 1) return error.ExpectedOneQueryRoot;
    return planRead(arena, model, resolved.root_fields[0], session);
}

fn surfaceRead(arena: std.mem.Allocator, model: *const schema.SchemaModel, types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session) anyerror!ndc_ir.Query {
    return planDocument(arena, model, types, text, session);
}

fn surfaceWrite(arena: std.mem.Allocator, model: *const schema.SchemaModel, types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session) anyerror!ndc_ir.MutationRequest {
    return planMutationDocument(arena, model, types, text, session);
}

/// What a command needs to call generated CRUD, for `Invocation.bind`.
pub fn surface(model: *const schema.SchemaModel, types: *const graphql_schema.TypeSystem) commands.Surface {
    return .{ .model = model, .types = types, .planReadFn = surfaceRead, .planWriteFn = surfaceWrite };
}

/// Plans every root of a mutation document as one transaction. Any rejected
/// root rejects the request.
pub fn planMutationDocument(arena: std.mem.Allocator, model: *const schema.SchemaModel, admin_types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session) !ndc_ir.MutationRequest {
    return planMutation(arena, model, admin_types, &.{}, text, session);
}

/// `planMutationDocument` for a project with native commands. Run the result
/// with `executor.runMutationWith` and the procedures `Invocation.bind` gives.
pub fn planProjectMutation(arena: std.mem.Allocator, project: *const Project, text: []const u8, session: ?Session) !ndc_ir.MutationRequest {
    return planMutation(arena, &project.model, &project.types, &project.commands, text, session);
}

/// The Zig binding of a registered operation: the same authorization,
/// transaction and limits as its REST and GraphQL forms.
pub fn call(
    allocator: std.mem.Allocator,
    connection: anytype,
    project: *const Project,
    invocation: *Invocation,
    name: []const u8,
    arguments: std.json.ObjectMap,
    session: ?Session,
) !std.json.Parsed(std.json.Value) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const published = project.commands.find(name) orelse return error.UnknownOperation;
    try admit(&project.model, session);
    const operation = try planCall(arena.allocator(), published, arguments, session);
    // The work ends within the time the placement may be relied on.
    const deadline = connection.deadline_ms;
    defer connection.deadline_ms = deadline;
    if (session) |bound| if (bound.tenant) |pinned| {
        const until = executor.monotonicMs() + pinned.valid_ms;
        connection.deadline_ms = if (deadline) |value| @min(value, until) else until;
    };
    return run(allocator, connection, &project.commands, invocation, published, operation, session, surface(&project.model, &project.types));
}

fn planMutation(arena: std.mem.Allocator, model: *const schema.SchemaModel, admin_types: *const graphql_schema.TypeSystem, native: *const Commands, text: []const u8, session: ?Session) !ndc_ir.MutationRequest {
    const resolved = try resolveDocument(arena, admin_types, text, session);
    if (resolved.operation_type != .mutation) return error.ExpectedMutation;
    const operations = try arena.alloc(ndc_ir.MutationOperation, resolved.root_fields.len);
    for (resolved.root_fields, operations) |field, *operation|
        operation.* = if (native.field(field.name)) |published|
            try planCommand(arena, published, field, session)
        else
            try planWrite(arena, model, field, session);
    return .{ .operations = operations };
}

test {
    _ = roles;
    _ = commands;
    _ = endpoints;
    _ = tenancy;
}

test {
    _ = @import("drift_test.zig");
    _ = @import("bundle_test.zig");
    _ = @import("isolation.zig");
    _ = @import("endpoints_test.zig");
    _ = revision;
}
