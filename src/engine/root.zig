//! The one authorized planner. HTTP, Zig and C callers bind a session here, so
//! a role sees the same schema, rows and denials through every entry point.

const std = @import("std");
const json = @import("json");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const sql_gen = @import("sql_gen");
const executor = @import("executor");
const graphql_parser = @import("graphql_parser");
pub const validation = @import("validation.zig");
const graphql_schema = @import("graphql_schema");

pub const roles = @import("roles.zig");
pub const persisted = @import("persisted.zig");
pub const commands = @import("commands.zig");
pub const Command = commands.Command;
pub const Module = commands.Module;
pub const Context = commands.Context;
pub const Commands = commands.Commands;
pub const Invocation = commands.Invocation;
pub const Idempotency = commands.Idempotency;
pub const planCommand = commands.plan;
pub const planCall = commands.planCall;
pub const run = commands.run;
pub const controls = @import("controls.zig");
pub const rate_store = @import("rate_store.zig");
pub const cache = @import("cache.zig");
pub const Role = roles.Role;
pub const Registry = roles.Registry;
pub const compileRoles = roles.compile;
/// Judges one permission rule, for the importer.
pub const rules = @import("rules.zig");
pub const Claims = executor.Claims;

/// Everything derived from a catalog and metadata. All of it lives in the
/// arena given to `compileProject`.
pub const Project = struct {
    model: schema.SchemaModel,
    types: graphql_schema.TypeSystem,
    roles: Registry,
    commands: Commands = .{},
    endpoints: []const endpoints.Endpoint = &.{},
    documents: persisted.Documents = .empty,
    /// Tables that answer `<table>_page`.
    pages: []const []const u8 = &.{},
    routing: []const schema.metadata.Metadata.Route = &.{},
    actions: actions.Actions = .{},
    remotes: remotes.Remotes = .{},
    joins: joins.Joins = .empty,
    /// What a serving database must have installed.
    events: []const events.Trigger = &.{},
    subscriptions: []const events.Published = &.{},
    entities: federation.Entities = .empty,

    /// Publishes application commands. Call once, before serving.
    pub fn publishCommands(self: *Project, arena: std.mem.Allocator, modules: []const Module) !void {
        self.commands = try commands.publish(arena, &self.types, &self.roles, modules);
        try distinct(arena, self.commands.items, self.endpoints);
    }
};

pub const actions = @import("actions.zig");
pub const action_relations = @import("action_relations.zig");
pub const transform = @import("request_template");
pub const action_store = @import("action_store.zig");
pub const endpoints = @import("endpoints.zig");
pub const openapi = @import("openapi.zig");

/// Why a request cannot be answered, and where in it.
pub const Refusal = graphql_parser.Refusal;
pub const Reasons = graphql_parser.Reasons;
pub const Rejected = @import("refusal.zig").Rejected;
/// What a caller is told of an error that comes after a document fits its schema.
pub const refusalOf = @import("refusal.zig").of;

/// Under `/api/v1/` every route has one owner, one OpenAPI path and one id.
fn distinct(arena: std.mem.Allocator, published: []const commands.Published, bound: []const endpoints.Endpoint) !void {
    for (published, 0..) |entry, index| {
        const own = entry.command.name;
        if (std.mem.eql(u8, own, "get_object") or (std.mem.startsWith(u8, own, "list_") and std.mem.endsWith(u8, own, "_page")))
            return error.DuplicateOperationId;
        const rest = entry.command.rest orelse continue;
        const path = try endpoints.colons(arena, rest.path);
        for (published[0..index]) |earlier| {
            const other = earlier.command.rest orelse continue;
            const taken = try endpoints.colons(arena, other.path);
            // One shape, two spellings of its parameters.
            if (endpoints.overlaps(path, taken) and sameShape(path, taken) and !std.mem.eql(u8, path, taken)) return error.AmbiguousRoute;
        }
        for (bound) |endpoint| {
            if (std.mem.eql(u8, endpoint.name, own)) return error.DuplicateOperationId;
            if (rest.method == endpoint.method and endpoints.overlaps(path, endpoint.path)) return error.AmbiguousRoute;
            if (sameShape(path, endpoint.path) and !std.mem.eql(u8, path, endpoint.path)) return error.AmbiguousRoute;
        }
    }
    for (bound) |endpoint| {
        if (std.mem.eql(u8, endpoint.name, "get_object") or (std.mem.startsWith(u8, endpoint.name, "list_") and std.mem.endsWith(u8, endpoint.name, "_page")))
            return error.DuplicateOperationId;
    }
}

/// Parameters where the other has parameters, and the same text elsewhere.
fn sameShape(a: []const u8, b: []const u8) bool {
    var left = std.mem.splitScalar(u8, a, '/');
    var right = std.mem.splitScalar(u8, b, '/');
    while (left.next()) |x| {
        const y = right.next() orelse return false;
        const parameters = std.mem.startsWith(u8, x, ":");
        if (parameters != std.mem.startsWith(u8, y, ":")) return false;
        if (!parameters and !std.mem.eql(u8, x, y)) return false;
    }
    return right.next() == null;
}
pub const pages = @import("pages.zig");
pub const identity = @import("identity.zig");

fn planPageRead(arena: std.mem.Allocator, model: *const schema.SchemaModel, field: graphql_parser.Field, session: ?Session) anyerror!ndc_ir.Query {
    return planRead(arena, model, .query, field, session);
}

/// `planRead` for a `<table>_by_global_id` root.
pub fn planObject(arena: std.mem.Allocator, model: *const schema.SchemaModel, table: []const u8, field: graphql_parser.Field, session: ?Session) !ndc_ir.Query {
    return identity.plan(arena, model, table, field, session, planPageRead);
}

/// `planRead` for a `<table>_page` root.
pub fn planPage(arena: std.mem.Allocator, model: *const schema.SchemaModel, types: *const graphql_schema.TypeSystem, table: []const u8, field: graphql_parser.Field, session: ?Session, codec: pages.Codec) !pages.Planned {
    return pages.plan(arena, model, types, table, field, session, codec, planPageRead);
}
pub const tenancy = @import("tenancy");
pub const pin = commands.pin;
pub const remotes = @import("remotes.zig");
pub const joins = @import("joins.zig");
pub const events = @import("events");
pub const event_store = events.store;
pub const federation = @import("federation.zig");
pub const isolation = tenancy.isolation;
pub const shared_rows = @import("shared_rows.zig");

// The executor takes the lock that `tenancy` changes placements under.
comptime {
    std.debug.assert(std.mem.eql(u8, executor.placement_lock, isolation.placement_lock));
}

pub const bundle = @import("bundle.zig");
pub const revision = @import("revision.zig");
pub const Tenancy = tenancy.Tenancy;

fn admit(model: *const schema.SchemaModel, session: ?Session) error{TenantRequired}!void {
    if (model.requires_tenant and (session == null or session.?.tenant == null)) return error.TenantRequired;
}

/// What a project is compiled from.
pub const Source = struct {
    rows: schema.IntrospectionRows,
    metadata: ?schema.metadata.Metadata = null,
    /// The tables to track where no metadata says. Null is all of them.
    tables: ?[]const []const u8 = null,
    /// Where tenants share tables: which column of each says whose a row is.
    shared: ?tenancy.Rows = null,
};

/// The one way metadata becomes a schema: tracked tables, public names,
/// relationships and roles, identically for the server and embedded hosts.
/// `why` is told what is wrong with a project that is refused, where that is known.
pub fn compileProject(arena: std.mem.Allocator, source: Source, why: ?*Refusal) !Project {
    const reasons: Reasons = .{ .arena = arena, .into = why };
    var from = source;
    if (source.shared) |shared| from.metadata = try tenancy.share(arena, source.metadata orelse return error.SharedRowsRequireMetadata, shared);
    const config = declaredBy(from);
    const model = try compileModel(arena, from, why);
    var types = try graphql_schema.buildTypeSystem(arena, &model);
    const declared = try @import("inherit.zig").expand(arena, try identity.grant(arena, &model, config.roles), config.inherited_roles);
    const top: graphql_parser.Place = .{};
    // A role with no table is there to call an action, itself or as a parent,
    // or to use a remote service.
    for (declared) |role| {
        if (role.select.len != 0) continue;
        if (!callsAction(config, role.name) and !usesRemote(config, role.name))
            return reasons.refuse(error.EmptyRole, &top.field("roles"), "'{s}' is granted no table, action or remote service", .{role.name});
    }
    var compiled = try compileRoles(arena, &model, declared, reasons);
    try orPart(reasons, "limits", controls.apply(arena, &compiled, config));
    const captured = try orPart(reasons, "event_triggers", events.plan(arena, &model, config.event_triggers));
    try orPart(reasons, "pages", pages.publish(arena, &model, &types, &compiled, config.pages));
    try orPart(reasons, "global_ids", identity.publish(arena, &types, &compiled, config.global_ids));
    const entities = try orPart(reasons, "entities", federation.publish(arena, &model, &types, &compiled, config.entities));
    var composed = try orPart(reasons, "remote_schemas", remotes.publish(arena, &types, config.remote_schemas));
    try orPart(reasons, "remote_schemas", remotes.permit(arena, &composed, &compiled));
    const joined = try orPart(reasons, "remote_relationships", joins.publish(arena, &model, &composed, &types, &compiled, config.remote_relationships));
    const published = try orPart(reasons, "actions", actions.publish(arena, &model, &types, &compiled, config.inherited_roles, config.action_types, config.actions));
    for (config.routing) |route| {
        // A route that matches nobody would quietly read the wrong database.
        if (route.role) |name| if (!std.mem.eql(u8, name, "admin") and compiled.getPtr(name) == null) return error.UnknownRole;
        for (route.session.map.keys()) |name| if (!std.mem.startsWith(u8, name, "x-hasura-")) return error.InvalidRoute;
        for (route.headers.map.keys()) |name| if (name.len == 0) return error.InvalidRoute;
        if (route.operation) |name| if (name.len == 0) return error.InvalidRoute;
    }
    return .{
        .routing = config.routing,
        .actions = published,
        .remotes = composed,
        .joins = joined,
        .events = captured,
        .subscriptions = try orPart(reasons, "event_triggers", events.published(arena, &model, config.event_triggers)),
        .entities = entities,
        .pages = config.pages,
        .model = model,
        .types = types,
        .roles = compiled,
        .endpoints = try orPart(reasons, "endpoints", endpoints.compile(arena, &model, &types, &compiled, config.endpoints)),
        .documents = try orPart(reasons, "persisted", persisted.compile(arena, config.persisted)),
    };
}

/// What `result` is refused for, with at least its part of the metadata.
fn orPart(reasons: Reasons, comptime name: []const u8, result: anytype) @TypeOf(result) {
    return result catch |err| {
        if (reasons.into) |into| if (into.message.len != 0) return err;
        const top: graphql_parser.Place = .{};
        return reasons.refuse(err, &top.field(name), "what is declared here cannot be used: {t}", .{err});
    };
}

/// Without metadata a project declares its tables and nothing else.
fn declaredBy(source: Source) schema.metadata.Metadata {
    return source.metadata orelse .{ .version = 1, .tables = source.tables orelse &.{} };
}

/// The part of a project that no role changes: its tables under their public
/// names, what joins them, and what is computed from them.
pub fn compileModel(arena: std.mem.Allocator, source: Source, why: ?*Refusal) !schema.SchemaModel {
    const reasons: Reasons = .{ .arena = arena, .into = why };
    const top: graphql_parser.Place = .{};
    const config = declaredBy(source);
    for (config.tables) |table| {
        if (std.mem.startsWith(u8, table, isolation.control_schema ++ "."))
            return reasons.refuse(error.ReservedSchema, &top.field("tables"), "'{s}' is this engine's own", .{table});
    }
    const reserved = try arena.alloc(schema.DeclaredRelationship, config.relationships.len);
    for (config.relationships, reserved) |declaration, *out| out.* = .{ .collection = declaration.source, .name = declaration.name };
    var model = try schema.buildTrackedSchemaModel(arena, source.rows, .{
        .declared_relationships = reserved,
        .tables = if (source.metadata != null or source.tables != null) config.tables else null,
        .collection_names = config.collection_names,
        .column_names = config.column_names,
        .enum_tables = config.enum_tables,
        .functions = config.functions,
        .computed_fields = config.computed_fields,
        .logical_models = config.logical_models,
        .native_queries = config.native_queries,
        .report_unsupported = executor.reportUnsupported,
        .reasons = reasons,
    });
    try schema.metadata.compileRelationships(arena, &model, config, reasons);
    try schema.metadata.compileRootNames(arena, &model, config, reasons);
    try identity.apply(arena, &model, config.global_ids, reasons);
    var problem: schema.extension.Problem = .{};
    schema.extension.apply(arena, &model, source.rows.callables, config.extensions, &problem) catch |err|
        return reasons.refuse(err, &top.field("extensions"), "extension {s} does not fit this database: {s}", .{ problem.extension, problem.about });
    if (source.shared) |shared| try shared_rows.apply(arena, &model, shared, reasons);
    return model;
}

fn usesRemote(config: schema.metadata.Metadata, role: []const u8) bool {
    for (config.remote_schemas) |remote| for (remote.roles) |permission| {
        if (std.mem.eql(u8, permission.role, role)) return true;
    };
    return false;
}

fn callsAction(config: schema.metadata.Metadata, role: []const u8) bool {
    for (config.actions) |action| for (action.roles) |named| {
        if (std.mem.eql(u8, named, role)) return true;
        for (config.inherited_roles) |composed| {
            if (!std.mem.eql(u8, composed.name, named) and !std.mem.eql(u8, composed.name, role)) continue;
            for (composed.roles) |parent| {
                if (std.mem.eql(u8, parent, role) or std.mem.eql(u8, parent, named)) return true;
            }
        }
    };
    return false;
}

/// A verified caller. `null` in its place means a trusted operator.
pub const Session = commands.Session;

/// Lowers, authorizes and renders one query root. Touches no database, so a
/// rejected request never takes a connection. What is nested in a row is
/// answered bare, for `graphql_schema` to shape.
pub fn planRead(arena: std.mem.Allocator, model: *const schema.SchemaModel, operation: graphql_parser.OperationType, field: graphql_parser.Field, session: ?Session) !ndc_ir.Query {
    var query = try planRowSet(arena, model, operation, field, session);
    query.bareNested();
    return query;
}

/// `planRead` with a row set at every level, which embedded hosts are given.
fn planRowSet(arena: std.mem.Allocator, model: *const schema.SchemaModel, operation: graphql_parser.OperationType, field: graphql_parser.Field, session: ?Session) !ndc_ir.Query {
    try admit(model, session);
    const visible = if (session) |bound| &bound.role.schema_model else model;
    const lowered = try graphql_parser.lowerRootField(arena, operation, field, visible);
    var query = lowered;
    if (session) |bound|
        query = try executor.select_policy.apply(arena, &query, model, bound.role.grants, bound.claims);
    if (lowered.function) |called| query.function = try withSession(arena, called, session);
    _ = try sql_gen.generate(arena, &query, model);
    return query;
}

/// The caller's `x-hasura-*` variables; an administrator's name only the role.
pub fn sessionVariables(arena: std.mem.Allocator, session: ?Session) !std.json.Value {
    if (session) |bound| return bound.claims.document(arena, bound.role.name);
    var admin: std.json.ObjectMap = .empty;
    try admin.put(arena, "x-hasura-role", .{ .string = "admin" });
    return .{ .object = admin };
}

/// What a write's transaction publishes as `hasura.user`.
pub fn sessionDocument(arena: std.mem.Allocator, session: ?Session) ![]const u8 {
    return json.text(arena, try sessionVariables(arena, session));
}

/// Fills a function's session argument, which no client can supply.
fn withSession(arena: std.mem.Allocator, called: ndc_ir.FunctionCall, session: ?Session) !ndc_ir.FunctionCall {
    const name = called.session_argument orelse return called;
    const variables = try sessionVariables(arena, session);
    const arguments = try arena.alloc(ndc_ir.FunctionCall.Argument, called.arguments.len + 1);
    @memcpy(arguments[0..called.arguments.len], called.arguments);
    arguments[called.arguments.len] = .{ .name = name, .value = variables, .scalar_type = "json" };
    var filled = called;
    filled.arguments = arguments;
    return filled;
}

/// The write counterpart of `planRead`, for one mutation root.
pub fn planWrite(arena: std.mem.Allocator, model: *const schema.SchemaModel, field: graphql_parser.Field, session: ?Session) !ndc_ir.MutationOperation {
    const operation = try planWriteRowSet(arena, model, field, session);
    bareReturned(&operation);
    return operation;
}

fn bareReturned(operation: *const ndc_ir.MutationOperation) void {
    if (operation.call) |query| query.bareNested();
    for (operation.returning) |read| read.query.bareNested();
    if (operation.batch) |batch| for (batch) |*entry| bareReturned(entry);
}

fn planWriteRowSet(arena: std.mem.Allocator, model: *const schema.SchemaModel, field: graphql_parser.Field, session: ?Session) !ndc_ir.MutationOperation {
    try admit(model, session);
    const visible = if (session) |bound| &bound.role.schema_model else model;
    if (visible.functionRoot(field.name)) |found| if (found.function.mutation) {
        const query = try arena.create(ndc_ir.Query);
        query.* = try planRowSet(arena, model, .query, field, session);
        return .{ .name = field.name, .call = query };
    };
    // `insert_<t>_one` is `insert_<t>` with one row.
    const name = if (std.mem.startsWith(u8, field.name, "insert_") and std.mem.endsWith(u8, field.name, "_one") and argumentNamed(field, "object") != null)
        field.name[0 .. field.name.len - "_one".len]
    else
        field.name;
    const procedure = schema.resolveProcedure(model, name) catch null;
    if (procedure) |found| if (found.kind == .update_many) return planUpdateMany(arena, model, field, found.collection, session);

    if (procedure) |found| if (found.kind == .insert and insertsThrough(visible, found.collection, field))
        return planNested(arena, model, field, found.collection, session);

    const read_back = try readBack(arena, model, field);
    const written = read_back.written;
    var operation = try graphql_parser.lowerMutationField(arena, written, model);
    if (session) |bound|
        operation = try executor.write_policy.apply(arena, operation, model, bound.role.grants, bound.claims);
    if (read_back.selections.len != 0) {
        const collection = (try schema.resolveProcedure(model, operation.name)).collection;
        operation.returning = try planReturning(arena, model, collection, read_back.selections, session);
    }
    _ = try sql_gen.generateMutation(arena, &operation, model);
    return operation;
}

fn singleRow(field: graphql_parser.Field) bool {
    return !graphql_parser.usesMutationResponse(field) or
        (std.mem.startsWith(u8, field.name, "insert_") and std.mem.endsWith(u8, field.name, "_one"));
}

/// Whether some table computes or measures a field of this name, so the
/// written columns alone cannot answer it.
fn isComputed(model: *const schema.SchemaModel, name: []const u8) bool {
    var collections = model.collections.valueIterator();
    while (collections.next()) |collection| {
        if (collection.computedField(name) != null) return true;
        const object = model.object_types.getPtr(collection.object_type) orelse continue;
        if (schema.extension.measureNamed(object, name) != null) return true;
    }
    return false;
}

/// A returning selection that follows a relationship is read back after the
/// write, so the write is planned without it.
fn readBack(arena: std.mem.Allocator, model: *const schema.SchemaModel, field: graphql_parser.Field) !struct {
    written: graphql_parser.Field,
    selections: []const graphql_parser.Field,
} {
    const single = singleRow(field);
    var follows = false;
    for (field.selection_set) |selection| {
        if (single) {
            if (selection.hasSelection() or selection.arguments.len != 0 or isComputed(model, selection.name)) follows = true;
        } else for (selection.selection_set) |column| {
            if (column.hasSelection() or column.arguments.len != 0 or isComputed(model, column.name)) follows = true;
        }
    }
    if (!follows) return .{ .written = field, .selections = &.{} };

    var written = field;
    var selections: std.ArrayListUnmanaged(graphql_parser.Field) = .empty;
    var kept: std.ArrayListUnmanaged(graphql_parser.Field) = .empty;
    if (single) {
        try selections.append(arena, field);
    } else for (field.selection_set) |selection| {
        if (std.mem.eql(u8, selection.name, "returning")) try selections.append(arena, selection) else try kept.append(arena, selection);
    }
    written.selection_set = kept.items;
    return .{ .written = written, .selections = selections.items };
}

fn planReturning(arena: std.mem.Allocator, model: *const schema.SchemaModel, collection: []const u8, selections: []const graphql_parser.Field, session: ?Session) ![]const ndc_ir.MutationOperation.Returning {
    const visible = if (session) |bound| &bound.role.schema_model else model;
    const returning = try arena.alloc(ndc_ir.MutationOperation.Returning, selections.len);
    for (selections, returning) |selection, *out| {
        const query = try arena.create(ndc_ir.Query);
        query.* = try graphql_parser.lowerReturning(arena, selection.selection_set, collection, visible);
        if (session) |bound|
            query.* = try executor.select_policy.applyReturning(arena, query, model, bound.role.grants, bound.claims);
        _ = try sql_gen.generate(arena, query, model);
        out.* = .{ .key = selection.responseKey(), .query = query };
    }
    return returning;
}

fn argumentNamed(field: graphql_parser.Field, name: []const u8) ?graphql_parser.Value {
    for (field.arguments) |argument| {
        if (std.mem.eql(u8, argument.name, name)) return argument.value;
    }
    return null;
}

fn manyValues(value: *const graphql_parser.Value) []const graphql_parser.Value {
    return if (value.* == .list) value.list else @as(*const [1]graphql_parser.Value, value);
}

fn relationshipFor(model: *const schema.SchemaModel, collection: []const u8, name: []const u8) ?ndc_ir.Relationship {
    const object = model.object_types.get((model.collections.get(collection) orelse return null).object_type) orelse return null;
    if (object.fields.contains(name)) return null;
    return (model.relationships.get(collection) orelse return null).get(name);
}

fn insertsThrough(model: *const schema.SchemaModel, collection: []const u8, field: graphql_parser.Field) bool {
    const value = argumentNamed(field, "objects") orelse argumentNamed(field, "object") orelse return false;
    for (manyValues(&value)) |row| {
        if (row != .object) continue;
        for (row.object) |entry| {
            if (relationshipFor(model, collection, entry.name) != null) return true;
        }
    }
    return false;
}

const NestedPlan = struct {
    arena: std.mem.Allocator,
    model: *const schema.SchemaModel,
    session: ?Session,
    /// Each row is its own statement, so a request has only so many.
    remaining: usize = 10_000,

    const together_rows = 100;
    const together_values = 30_000;

    /// Whether every row sets its own columns and nothing else. Mistakes are
    /// left for `rows` to name.
    fn allPlain(_: *NestedPlan, visible: *const schema.SchemaModel, collection: []const u8, values: []const graphql_parser.Value, linked: []const ndc_ir.InsertLink.Key) bool {
        for (values) |value| {
            if (value != .object) return false;
            for (value.object) |entry| {
                if (relationshipFor(visible, collection, entry.name) != null) return false;
                for (linked) |key| if (std.mem.eql(u8, key.to, entry.name)) return false;
            }
        }
        return values.len != 0;
    }

    /// `values` in as few statements as PostgreSQL's parameter limit allows.
    fn together(self: *NestedPlan, collection: []const u8, values: []const graphql_parser.Value) anyerror![]const ndc_ir.InsertRow {
        var out: std.ArrayListUnmanaged(ndc_ir.InsertRow) = .empty;
        var start: usize = 0;
        while (start < values.len) {
            var end = start;
            var count: usize = 0;
            while (end < values.len and end - start < together_rows) : (end += 1) {
                count += values[end].object.len;
                if (count > together_values and end > start) break;
            }
            const arguments = try self.arena.alloc(graphql_parser.Argument, 1);
            arguments[0] = .{ .name = "objects", .value = .{ .list = try self.arena.dupe(graphql_parser.Value, values[start..end]) } };
            try out.append(self.arena, .{ .insert = try planWriteRowSet(self.arena, self.model, .{
                .name = try std.fmt.allocPrint(self.arena, "insert_{s}", .{collection}),
                .arguments = arguments,
            }, self.session) });
            start = end;
        }
        return out.items;
    }

    /// `linked` are columns a relationship will set, so the caller may not.
    fn rows(self: *NestedPlan, collection: []const u8, values: []const graphql_parser.Value, on_conflict: ?graphql_parser.Value, returning: []const graphql_parser.Field, linked: []const ndc_ir.InsertLink.Key, depth: usize) anyerror![]const ndc_ir.InsertRow {
        if (depth >= 64 or values.len > self.remaining) return error.TooManyNestedRows;
        self.remaining -= values.len;
        const visible = if (self.session) |bound| &bound.role.schema_model else self.model;
        // Rows below the first that end their branch go in together, as under v2.
        // One statement may not touch a row twice, so upserts stay apart.
        if (depth > 0 and linked.len != 0 and on_conflict == null and self.allPlain(visible, collection, values, linked))
            return self.together(collection, values);
        const out = try self.arena.alloc(ndc_ir.InsertRow, values.len);
        for (values, out) |value, *row| {
            if (value != .object) return error.InvalidArgumentType;
            var columns: std.ArrayListUnmanaged(graphql_parser.ObjectField) = .empty;
            var before: std.ArrayListUnmanaged(ndc_ir.InsertLink) = .empty;
            var after: std.ArrayListUnmanaged(ndc_ir.InsertLink) = .empty;
            var assigned: std.ArrayListUnmanaged([]const u8) = .empty;
            for (value.object) |entry| {
                const relationship = relationshipFor(visible, collection, entry.name) orelse {
                    for (linked) |key| if (std.mem.eql(u8, key.to, entry.name)) return error.LinkedColumnAssigned;
                    try columns.append(self.arena, entry);
                    continue;
                };
                if (entry.value == .null_) continue;
                var data: ?graphql_parser.Value = null;
                var conflict: ?graphql_parser.Value = null;
                if (entry.value != .object) return error.InvalidArgumentType;
                for (entry.value.object) |part| {
                    if (std.mem.eql(u8, part.name, "data")) data = part.value else if (std.mem.eql(u8, part.name, "on_conflict")) conflict = part.value else return error.InvalidArgumentType;
                }
                const given = data orelse return error.InvalidArgumentType;

                const source = self.model.collections.get(collection) orelse return error.UnknownCollection;
                const target = self.model.collections.get(relationship.target_collection) orelse return error.UnknownCollection;
                // Array children point at this row. An object is pointed at,
                // unless it hangs from this row's own primary key.
                const follows = relationship.relationship_type == .array or
                    (isKey(source, relationship.column_mapping, .ours) and !isKey(target, relationship.column_mapping, .theirs));
                const keys = try self.arena.alloc(ndc_ir.InsertLink.Key, relationship.column_mapping.count());
                var mapping = relationship.column_mapping.iterator();
                for (keys) |*key| {
                    const pair = mapping.next().?;
                    const ours = pair.key_ptr.*;
                    const theirs = pair.value_ptr.*;
                    key.* = if (follows)
                        .{ .from = source.dbColumn(ours), .to = theirs }
                    else
                        .{ .from = target.dbColumn(theirs), .to = ours };
                }
                const list = try self.arena.create(graphql_parser.Value);
                list.* = given;
                if (relationship.relationship_type == .object and given != .object) return error.InvalidArgumentType;
                const nested = try self.rows(relationship.target_collection, manyValues(list), conflict, &.{}, if (follows) keys else &.{}, depth + 1);
                if (follows) {
                    try after.append(self.arena, .{ .keys = keys, .rows = nested });
                } else {
                    for (keys) |key| try assigned.append(self.arena, key.to);
                    try before.append(self.arena, .{ .keys = keys, .rows = nested });
                }
            }
            for (columns.items) |column| for (assigned.items) |name| {
                if (std.mem.eql(u8, column.name, name)) return error.LinkedColumnAssigned;
            };

            const object = try self.arena.alloc(graphql_parser.Value, 1);
            object[0] = .{ .object = columns.items };
            var arguments: std.ArrayListUnmanaged(graphql_parser.Argument) = .empty;
            try arguments.append(self.arena, .{ .name = "objects", .value = .{ .list = object } });
            if (on_conflict) |options| try arguments.append(self.arena, .{ .name = "on_conflict", .value = options });
            var insert = try planWriteRowSet(self.arena, self.model, .{
                .name = try std.fmt.allocPrint(self.arena, "insert_{s}", .{collection}),
                .arguments = arguments.items,
                .selection_set = returning,
            }, self.session);
            insert.wants_rows = true;
            row.* = .{ .insert = insert, .before = before.items, .after = after.items };
        }
        return out;
    }
};

/// Whether one side of `mapping` is exactly `collection`'s primary key.
fn isKey(collection: schema.Collection, mapping: anytype, side: enum { ours, theirs }) bool {
    if (collection.primary_key.len != mapping.count()) return false;
    var pairs = mapping.iterator();
    while (pairs.next()) |pair| {
        const column = if (side == .ours) pair.key_ptr.* else pair.value_ptr.*;
        for (collection.primary_key) |key| {
            if (std.mem.eql(u8, key, column)) break;
        } else return false;
    }
    return true;
}

fn planNested(arena: std.mem.Allocator, model: *const schema.SchemaModel, field: graphql_parser.Field, collection: []const u8, session: ?Session) anyerror!ndc_ir.MutationOperation {
    const single = singleRow(field);
    const value = try arena.create(graphql_parser.Value);
    value.* = argumentNamed(field, if (single) "object" else "objects") orelse return error.InvalidArgumentType;
    if (field.arguments.len != @as(usize, if (argumentNamed(field, "on_conflict") == null) 1 else 2)) return error.InvalidArgumentType;

    // Each row returns the top columns asked for, in mutation-response form.
    const read_back = try readBack(arena, model, field);
    var returning: []const graphql_parser.Field = read_back.written.selection_set;
    if (single) {
        if (returning.len != 0) {
            const wrapped = try arena.alloc(graphql_parser.Field, 1);
            wrapped[0] = .{ .name = "returning", .selection_set = returning };
            returning = wrapped;
        }
    }
    var plan: NestedPlan = .{ .arena = arena, .model = model, .session = session };
    const rows = try plan.rows(collection, manyValues(value), argumentNamed(field, "on_conflict"), returning, &.{}, 0);
    return .{
        .name = try std.fmt.allocPrint(arena, "insert_{s}", .{collection}),
        .nested = rows,
        .fields = if (rows.len != 0) rows[0].insert.fields else null,
        .returning = try planReturning(arena, model, collection, read_back.selections, session),
    };
}

/// Each entry of `updates` is planned as its own `update_<t>`, so the same
/// rules apply to it.
fn planUpdateMany(arena: std.mem.Allocator, model: *const schema.SchemaModel, field: graphql_parser.Field, collection: []const u8, session: ?Session) anyerror!ndc_ir.MutationOperation {
    if (field.arguments.len != 1 or !std.mem.eql(u8, field.arguments[0].name, "updates")) return error.InvalidArgumentType;
    const value = field.arguments[0].value;
    const entries = if (value == .list) value.list else @as([]const graphql_parser.Value, &.{value});
    const batch = try arena.alloc(ndc_ir.MutationOperation, entries.len);
    for (entries, batch) |entry, *out| {
        if (entry != .object) return error.InvalidArgumentType;
        var update = field;
        update.name = try std.fmt.allocPrint(arena, "update_{s}", .{collection});
        var arguments: std.ArrayListUnmanaged(graphql_parser.Argument) = .empty;
        for (entry.object) |argument| {
            if (argument.value != .null_) try arguments.append(arena, .{ .name = argument.name, .value = argument.value });
        }
        update.arguments = arguments.items;
        out.* = try planWriteRowSet(arena, model, update, session);
    }
    return .{ .name = field.name, .batch = batch };
}

fn resolveDocument(arena: std.mem.Allocator, admin_types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session, refusal: ?*Refusal) !graphql_parser.ResolvedOperation {
    const types = if (session) |bound| &bound.role.type_system else admin_types;
    const document = try graphql_parser.read(.{ .arena = arena, .into = refusal }, text);
    return graphql_schema.prepare(arena, &document, null, null, types, refusal);
}

/// Parses a single-root query document against the caller's published schema
/// and plans it. For embedded hosts; HTTP resolves multi-root documents itself.
/// What the schema does not allow is in `refusal`, if one is given.
pub fn planDocument(arena: std.mem.Allocator, model: *const schema.SchemaModel, admin_types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session, refusal: ?*Refusal) !ndc_ir.Query {
    const resolved = try resolveDocument(arena, admin_types, text, session, refusal);
    if (resolved.operation_type != .query or resolved.root_fields.len != 1) return error.ExpectedOneQueryRoot;
    return planRowSet(arena, model, .query, resolved.root_fields[0], session);
}

fn surfaceRead(arena: std.mem.Allocator, model: *const schema.SchemaModel, types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session) anyerror!ndc_ir.Query {
    return planDocument(arena, model, types, text, session, null);
}

fn surfaceWrite(arena: std.mem.Allocator, model: *const schema.SchemaModel, types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session) anyerror!ndc_ir.MutationRequest {
    const request = try planMutationDocument(arena, model, types, text, session, null);
    // A command runs inside its transaction, where no hook is asked.
    if (session) |bound| for (request.operations) |operation| {
        if (validation.guards(model, &bound.role.grants, operation.name)) return error.ValidatedWriteInCommand;
    };
    return request;
}

/// What a command needs to call generated CRUD, for `Invocation.bind`.
pub fn surface(model: *const schema.SchemaModel, types: *const graphql_schema.TypeSystem) commands.Surface {
    return .{ .model = model, .types = types, .planReadFn = surfaceRead, .planWriteFn = surfaceWrite };
}

/// Plans every root of a mutation document as one transaction. Any rejected
/// root rejects the request.
pub fn planMutationDocument(arena: std.mem.Allocator, model: *const schema.SchemaModel, admin_types: *const graphql_schema.TypeSystem, text: []const u8, session: ?Session, refusal: ?*Refusal) !ndc_ir.MutationRequest {
    return planMutation(arena, model, admin_types, &.{}, text, session, refusal);
}

/// `planMutationDocument` for a project with native commands. Run the result
/// with `executor.runMutationWith` and the procedures `Invocation.bind` gives.
pub fn planProjectMutation(arena: std.mem.Allocator, project: *const Project, text: []const u8, session: ?Session, refusal: ?*Refusal) !ndc_ir.MutationRequest {
    return planMutation(arena, &project.model, &project.types, &project.commands, text, session, refusal);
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

fn planMutation(arena: std.mem.Allocator, model: *const schema.SchemaModel, admin_types: *const graphql_schema.TypeSystem, native: *const Commands, text: []const u8, session: ?Session, refusal: ?*Refusal) !ndc_ir.MutationRequest {
    const resolved = try resolveDocument(arena, admin_types, text, session, refusal);
    if (resolved.operation_type != .mutation) return error.ExpectedMutation;
    const operations = try arena.alloc(ndc_ir.MutationOperation, resolved.root_fields.len);
    for (resolved.root_fields, operations) |field, *operation|
        operation.* = if (native.field(field.name)) |published|
            try planCommand(arena, published, field, session)
        else
            try planWriteRowSet(arena, model, field, session);
    return .{ .operations = operations };
}

test {
    _ = roles;
    _ = @import("inherit.zig");
    _ = @import("controls.zig");
    _ = commands;
    _ = endpoints;
    _ = tenancy;
    _ = pages;
    _ = identity;
    _ = openapi;
}

test {
    _ = @import("drift_test.zig");
    _ = cache;
    _ = action_store;
    _ = rate_store;
    _ = @import("bundle_test.zig");
    _ = @import("rules_test.zig");
    _ = @import("tenancy_test.zig");
    _ = @import("endpoints_test.zig");
    _ = @import("actions_test.zig");
    _ = @import("remotes_test.zig");
    _ = @import("federation_test.zig");
    _ = @import("refusal.zig");
    _ = revision;
}
