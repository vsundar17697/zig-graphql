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
};

/// The one way metadata becomes a schema: tracked tables, public names,
/// relationships and roles, identically for the server and embedded hosts.
pub fn compileProject(arena: std.mem.Allocator, rows: schema.IntrospectionRows, tables: ?[]const []const u8, metadata: ?schema.metadata.Metadata) !Project {
    var model = try schema.buildTrackedSchemaModel(arena, rows, .{
        .tables = if (metadata) |config| config.tables else tables,
        .collection_names = if (metadata) |config| config.collection_names else .{},
        .report_unsupported = executor.reportUnsupported,
    });
    if (metadata) |config| try schema.metadata.compileRelationships(arena, &model, config);
    const types = try graphql_schema.buildTypeSystem(arena, &model);
    return .{
        .model = model,
        .types = types,
        .roles = try compileRoles(arena, &model, if (metadata) |config| config.roles else &.{}),
    };
}

/// A verified caller. `null` in its place means a trusted operator.
pub const Session = struct {
    role: *const Role,
    claims: Claims,
};

/// Lowers, authorizes and renders one query root. Touches no database, so a
/// rejected request never takes a connection.
pub fn planRead(arena: std.mem.Allocator, model: *const schema.SchemaModel, field: graphql_parser.Field, session: ?Session) !ndc_ir.Query {
    const visible = if (session) |bound| &bound.role.schema_model else model;
    var query = try graphql_parser.lowerRootField(arena, field, visible);
    if (session) |bound|
        query = try executor.select_policy.applyRole(arena, &query, model, bound.role.grants, bound.claims);
    _ = try sql_gen.generate(arena, &query, model);
    return query;
}

/// The write counterpart of `planRead`, for one mutation root.
pub fn planWrite(arena: std.mem.Allocator, model: *const schema.SchemaModel, field: graphql_parser.Field, session: ?Session) !ndc_ir.MutationOperation {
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

/// Plans every root of a mutation document as one transaction. Any rejected
/// root rejects the request.
pub fn planMutationDocument(arena: std.mem.Allocator, model: *const schema.SchemaModel, admin_types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session) !ndc_ir.MutationRequest {
    const resolved = try resolveDocument(arena, admin_types, text, session);
    if (resolved.operation_type != .mutation) return error.ExpectedMutation;
    const operations = try arena.alloc(ndc_ir.MutationOperation, resolved.root_fields.len);
    for (resolved.root_fields, operations) |field, *operation|
        operation.* = try planWrite(arena, model, field, session);
    return .{ .operations = operations };
}

test {
    _ = roles;
}
