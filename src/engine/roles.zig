//! What each role may do, compiled from the metadata when a project is loaded:
//! its rules (`rules.zig`), the grants that requests are held to, and the schema
//! it is shown. A role that does not fit its tables is refused, and told why.
const std = @import("std");
const validation = @import("validation.zig");
const inherit = @import("inherit.zig");
const rules = @import("rules.zig");
const schema = @import("schema");
const ndc_ir = @import("ndc_ir");
const executor = @import("executor");
const graphql_parser = @import("graphql_parser");
const graphql_schema = @import("graphql_schema");
const named = executor.select_policy.named;
const Declared = schema.metadata.SelectGrant;
const Declaration = schema.metadata.Role;
const Place = graphql_parser.Place;
const Reasons = graphql_parser.Reasons;
pub const Registry = std.StringHashMapUnmanaged(Role);

pub const Role = struct {
    name: []const u8 = "",
    /// Its grants as the metadata has them, once composed roles are made of
    /// their parents'. A request goes by `grants`.
    declared: []const Declared = &.{},
    grants: executor.Grants = .empty,
    /// The session variables its rules read.
    claim_names: std.StringHashMapUnmanaged(void) = .{},
    /// A function it may call receives every session variable of the caller.
    takes_session: bool = false,
    /// Whether it can select a remote join, whose service is told every claim.
    joins_remotes: bool = false,
    schema_model: schema.SchemaModel,
    type_system: graphql_schema.TypeSystem,
    /// The role with its backend-only writes, where it has any.
    backend: ?*const Role = null,
    /// It is that one.
    is_backend: bool = false,
    controls: @import("controls.zig").Controls = .{},
};

pub fn compile(arena: std.mem.Allocator, base: *const schema.SchemaModel, declarations: []const Declaration, reasons: Reasons) !Registry {
    const root: Place = .{};
    const all = root.field("roles");
    var roles: Registry = .{};
    for (declarations) |declaration| {
        const at = all.field(declaration.name);
        if (declaration.name.len == 0 or std.mem.eql(u8, declaration.name, "admin"))
            return reasons.refuse(error.InvalidRole, &at, "a role has a name, other than 'admin'", .{});
        const role = try roles.getOrPut(arena, declaration.name);
        if (role.found_existing) return reasons.refuse(error.DuplicateRole, &at, "the role is declared twice", .{});
        const public = try frontend(arena, declaration);
        role.value_ptr.* = try compileOne(arena, base, public orelse declaration, reasons, &at);
        if (public != null) {
            const full = try arena.create(Role);
            full.* = try compileOne(arena, base, declaration, reasons, &at);
            full.is_backend = true;
            role.value_ptr.backend = full;
        }
    }
    return roles;
}

/// `declaration` without its backend-only writes, or null where it has none.
fn frontend(arena: std.mem.Allocator, declaration: Declaration) std.mem.Allocator.Error!?Declaration {
    for (declaration.select) |grant| {
        if (grant.insert_backend_only or grant.update_backend_only or grant.delete_backend_only) break;
    } else return null;
    var grants: std.ArrayListUnmanaged(Declared) = .empty;
    for (declaration.select) |declared| {
        var grant = declared;
        if (grant.insert_backend_only) {
            grant.insert_columns = null;
            grant.allow_explicit_owner = false;
            grant.insert_scope = null;
            grant.insert_check = .{};
            grant.insert_predicate = null;
            grant.insert_presets = .{};
            grant.insert_session_presets = .{};
            grant.insert_validation = null;
        }
        if (grant.update_backend_only) {
            grant.update_columns = null;
            grant.update_filter = null;
            grant.update_check = .{};
            grant.update_predicate = null;
            grant.update_presets = .{};
            grant.update_session_presets = .{};
            grant.update_validation = null;
        }
        if (grant.delete_backend_only) {
            grant.allow_delete = false;
            grant.delete_filter = null;
            grant.delete_validation = null;
        }
        // A grant left with nothing to read or write is no grant.
        if (grant.columns.len == 0 and grant.reads == null and grant.insert_columns == null and
            grant.update_columns == null and !grant.allow_delete) continue;
        try grants.append(arena, grant);
    }
    var out = declaration;
    out.select = grants.items;
    return out;
}

fn compileOne(arena: std.mem.Allocator, base: *const schema.SchemaModel, declaration: Declaration, reasons: Reasons, at: *const Place) !Role {
    var visible: schema.SchemaModel = .{ .scalar_types = base.scalar_types, .enum_types = base.enum_types, .root_names = base.root_names };
    var grants: executor.Grants = .empty;
    var claim_names: std.StringHashMapUnmanaged(void) = .empty;
    var writes: graphql_schema.ScopedWrites = .{};
    var aggregate_collections: std.ArrayListUnmanaged([]const u8) = .empty;
    const compiler: rules.Compiler = .{ .arena = arena, .model = base, .reasons = reasons, .claims = &claim_names };
    const tables = try arena.alloc(Table, declaration.select.len);
    for (declaration.select, tables) |declared, *table| {
        const here = at.field(declared.collection);
        const collection = base.collections.get(declared.collection) orelse return compiler.refuse(&here, "'{s}' is no tracked table", .{declared.collection});
        table.* = .{
            .rules = compiler,
            .collection = collection,
            .object = base.object_types.get(collection.object_type).?,
            .declared = declared,
            .shown = if (declared.reads) |parents| try inherit.addUp(arena, parents) else declared,
        };
        const entry = try grants.getOrPut(arena, declared.collection);
        if (entry.found_existing) return reasons.refuse(error.DuplicateGrant, &here, "the role has two grants on this table", .{});
        entry.value_ptr.* = try table.grant(&here);
    }

    for (tables) |table| {
        const declared = table.declared;
        const shown = table.shown;
        const collection = table.collection;
        const here = at.field(declared.collection);
        const masked = declared.reads != null;
        var projection: schema.ObjectType = .{};
        // A grant names computed fields among its columns. One that returns
        // rows needs only the grant on the table it returns.
        var computed: std.ArrayListUnmanaged(schema.ComputedField) = .empty;
        for (collection.computed) |field| {
            // A masked table offers no computed field that needs the whole row.
            if (masked and (field.rows != null or !field.isColumn())) continue;
            if (if (field.rows) |target| readable(grants, target) else named(shown.columns, field.name)) try computed.append(arena, field);
        }
        const listed = here.field("columns");
        for (shown.columns) |name| {
            const place = listed.field(name);
            if (collection.computedField(name)) |field| {
                if (field.rows != null) return compiler.refuse(&place, "it returns rows, which a grant on '{s}' gives", .{field.rows.?});
                if (!field.isColumn()) continue;
            }
            const field = table.object.fields.get(name) orelse return compiler.refuse(&place, "'{s}' has no column '{s}'", .{ declared.collection, name });
            const column = try projection.fields.getOrPut(arena, name);
            if (column.found_existing) return reasons.refuse(error.DuplicateGrantColumn, &place, "the column is named twice", .{});
            column.value_ptr.* = field;
            // A cell some parent does not show reads as null.
            for (declared.reads orelse &.{}) |parent| {
                if (!named(parent.columns, name)) column.value_ptr.nullable = true;
            }
        }
        if (declared.insert_columns != null or declared.update_columns != null or declared.allow_delete) try writes.put(arena, declared.collection, .{
            .insert = if (declared.insert_columns) |names| try table.inserted(names, &here.field("insert_columns")) else null,
            .update = if (declared.update_columns) |names| try table.writable(names, &here.field("update_columns")) else null,
            .delete = declared.allow_delete,
            // With no columns the role only writes: nothing of the rows is read.
            .readable = shown.columns.len != 0,
        });
        var scoped = collection;
        scoped.computed = computed.items;
        for (shown.query_root_fields orelse &.{}) |root| if (root == .select_stream)
            return compiler.refuse(&here.field("query_root_fields"), "only a subscription streams", .{});
        scoped.roots = offered(shown.query_root_fields);
        scoped.live_roots = offered(shown.subscription_root_fields);
        try visible.collections.put(arena, declared.collection, scoped);
        try visible.object_types.put(arena, collection.object_type, projection);
        if (shown.allow_aggregates) try aggregate_collections.append(arena, declared.collection);
    }

    var granted = grants.iterator();
    while (granted.next()) |entry| {
        const view = entry.value_ptr.read;
        const table = at.field(view.collection);
        const here = table.field("relationships");
        var allowed: ndc_ir.RelationshipMap = .{};
        for (view.relationships) |name| {
            const place = here.field(name);
            const found = if (base.relationships.get(view.collection)) |known| known.get(name) else null;
            const relationship = found orelse return compiler.refuse(&place, "'{s}' has no relationship '{s}'", .{ view.collection, name });
            if (relationship.column_mapping.count() == 0) return compiler.refuse(&place, "it joins no columns", .{});
            if (!readable(grants, relationship.target_collection)) return compiler.refuse(&place, "the role reads nothing of '{s}', where it leads", .{relationship.target_collection});
            const kept = try allowed.getOrPut(arena, name);
            if (kept.found_existing) return reasons.refuse(error.DuplicateGrantRelationship, &place, "the relationship is named twice", .{});
            kept.value_ptr.* = relationship;
        }
        if (allowed.count() != 0) try visible.relationships.put(arena, view.collection, allowed);
    }

    const functions = at.field("functions");
    for (declaration.functions) |name| {
        const place = functions.field(name);
        const function = base.functions.get(name) orelse return compiler.refuse(&place, "'{s}' is no tracked function", .{name});
        if (!function.mutation) return compiler.refuse(&place, "it is a query, which every role that reads '{s}' has", .{function.collection});
        if (!readable(grants, function.collection)) return compiler.refuse(&place, "the role reads nothing of '{s}', which it returns", .{function.collection});
    }
    for (base.functions.keys(), base.functions.values()) |name, function| {
        if (!readable(grants, function.collection) or (function.mutation and !named(declaration.functions, name))) continue;
        try visible.functions.put(arena, name, function);
    }

    return .{
        .name = declaration.name,
        .declared = declaration.select,
        .grants = grants,
        .claim_names = claim_names,
        .takes_session = for (visible.functions.values()) |function| {
            if (function.session_argument != null) break true;
        } else false,
        .schema_model = visible,
        .type_system = try graphql_schema.buildScopedTypeSystem(arena, &visible, aggregate_collections.items, writes),
    };
}

/// One declared grant and the table it is on.
const Table = struct {
    rules: rules.Compiler,
    collection: schema.Collection,
    object: schema.ObjectType,
    declared: Declared,
    /// What it reads: for a composed role, what its parents add up to.
    shown: Declared,

    fn grant(self: Table, at: *const Place) !executor.Grant {
        const declared = self.declared;
        const shown = self.shown;
        const arena = self.rules.arena;
        try self.check(at);
        const read = try self.reads(declared, at);
        var out: executor.Grant = .{
            .read = .{
                .collection = declared.collection,
                .columns = shown.columns,
                .relationships = shown.relationships,
                .allow_aggregates = shown.allow_aggregates,
                .limit = shown.limit,
                .rows = read,
            },
            .written = .{ .collection = declared.collection, .columns = declared.columns, .relationships = declared.relationships },
        };
        if (declared.reads) |parents| {
            const views = try arena.alloc(executor.View, parents.len);
            for (parents, views, 0..) |parent, *view, index| view.* = .{
                .collection = parent.collection,
                .columns = parent.columns,
                .rows = try self.reads(parent, &at.field("reads").item(index)),
            };
            out.read.rows = null;
            out.read.parents = views;
        }

        if (declared.update_columns) |columns| {
            const checks = try self.rules.conditions(declared.collection, &.{ .{ "update_check", try fixed(arena, declared.update_check) }, .{ "update_predicate", declared.update_predicate } }, at);
            const own = declared.update_filter != null;
            out.update = .{
                .columns = columns,
                .presets = try self.presets(declared.update_presets, declared.update_session_presets, columns, "update", at),
                .rows = if (own) try self.rules.rows(declared.collection, &.{.{ "update_filter", declared.update_filter }}, at) else read,
                // A row that is written where it is read stays there. A filter of the update's own
                // says which rows may change and not what they become, but they stay their tenant's.
                .check = try both(arena, if (own) try self.rules.tenant(declared.collection) else read, checks),
                .validation = declared.update_validation,
            };
        }
        if (declared.insert_columns) |columns| {
            const checks = try self.rules.conditions(declared.collection, &.{ .{ "insert_check", try fixed(arena, declared.insert_check) }, .{ "insert_predicate", declared.insert_predicate } }, at);
            const own = declared.insert_scope != null;
            const rule = try both(arena, if (own) try self.rules.rows(declared.collection, &.{.{ "insert_scope", declared.insert_scope }}, at) else read, checks);
            out.insert = .{
                .columns = columns,
                .presets = try std.mem.concat(arena, executor.Preset, &.{
                    try self.presets(declared.insert_presets, declared.insert_session_presets, columns, "insert", at),
                    try self.whose(at),
                }),
                .owner = if (declared.allow_explicit_owner) declared.owner.?.column else null,
                .check = rule,
                // A row that an upsert updated answers to the checks of the update alone. Where that
                // has none it answers to the insert's, and stays among the rows that are read.
                .conflict_check = if (declared.update_check.map.count() != 0 or declared.update_predicate != null)
                    out.update.?.check orelse .{ .and_ = &.{} }
                else if (own and declared.update_filter == null and read != null)
                    try both(arena, rule, read)
                else
                    null,
                .validation = declared.insert_validation,
            };
        }
        if (declared.allow_delete) out.delete = .{
            .rows = if (declared.delete_filter != null) try self.rules.rows(declared.collection, &.{.{ "delete_filter", declared.delete_filter }}, at) else read,
            .validation = declared.delete_validation,
        };
        return out;
    }

    /// The rows that a grant reads, and writes where a write has no rule of its own.
    fn reads(self: Table, declared: Declared, at: *const Place) !?ndc_ir.Expression {
        const arena = self.rules.arena;
        const owner = if (declared.owner) |owner| try rules.member(arena, owner.column, try rules.member(arena, "_eq", try rules.variable(arena, owner.claim))) else null;
        return self.rules.rows(declared.collection, &.{ .{ "owner", owner }, .{ "row_filter", try fixed(arena, declared.row_filter) }, .{ "predicate", declared.predicate } }, at);
    }

    /// What says whose a new row is: its owner and its tenant, where it has them.
    fn whose(self: Table, at: *const Place) ![]const executor.Preset {
        const arena = self.rules.arena;
        var out: std.ArrayListUnmanaged(executor.Preset) = .empty;
        if (self.declared.owner) |owner| try out.append(arena, .{
            .column = owner.column,
            .value = try self.rules.compared(.{ .value = self.object.fields.get(owner.column).? }, try rules.variable(arena, owner.claim), &at.field("owner")),
        });
        if (try self.rules.tenant(self.declared.collection)) |tenant| try out.append(arena, .{ .column = self.collection.tenant.?, .value = tenant.binary_op.value });
        return out.items;
    }

    /// Whether the parts of the grant go together.
    fn check(self: Table, at: *const Place) !void {
        const declared = self.declared;
        const shown = self.shown;
        const inserts = declared.insert_columns != null;
        const updates = declared.update_columns != null;
        const deletes = declared.allow_delete;
        if (shown.columns.len == 0) {
            if (shown.allow_aggregates or shown.relationships.len != 0) return self.rules.refuse(&at.field("columns"), "without one there are no aggregates or relationships", .{});
            if (!inserts and !updates and !deletes) return self.rules.refuse(&at.field("columns"), "the grant gives nothing: name a column, or a write", .{});
        }
        if (self.collection.read_only and (inserts or updates or deletes)) return self.rules.refuse(at, "none of its columns can be written", .{});

        for ([_]struct { []const u8, bool, []const u8, bool }{
            .{ "insert_check", declared.insert_check.map.count() != 0, "insert_columns", inserts },
            .{ "insert_predicate", declared.insert_predicate != null, "insert_columns", inserts },
            .{ "insert_scope", declared.insert_scope != null, "insert_columns", inserts },
            .{ "insert_presets", declared.insert_presets.map.count() != 0, "insert_columns", inserts },
            .{ "insert_session_presets", declared.insert_session_presets.map.count() != 0, "insert_columns", inserts },
            .{ "allow_explicit_owner", declared.allow_explicit_owner, "insert_columns", inserts },
            .{ "allow_explicit_owner", declared.allow_explicit_owner, "owner", declared.owner != null },
            .{ "update_check", declared.update_check.map.count() != 0, "update_columns", updates },
            .{ "update_predicate", declared.update_predicate != null, "update_columns", updates },
            .{ "update_filter", declared.update_filter != null, "update_columns", updates },
            .{ "update_presets", declared.update_presets.map.count() != 0, "update_columns", updates },
            .{ "update_session_presets", declared.update_session_presets.map.count() != 0, "update_columns", updates },
            .{ "delete_filter", declared.delete_filter != null, "allow_delete", deletes },
        }) |part| if (part[1] and !part[3]) return self.rules.refuse(&at.field(part[0]), "it is of no use without '{s}'", .{part[2]});
        validation.check(declared) catch return self.rules.refuse(at, "a validation hook needs its write, an https address, 1 to {d} seconds and well-formed headers", .{validation.max_timeout_seconds});

        const scoped = declared.owner != null or declared.predicate != null or declared.row_filter.map.count() != 0;
        for ([_]struct { bool, []const u8 }{
            .{ updates and declared.update_filter == null, "update_filter" },
            .{ deletes and declared.delete_filter == null, "delete_filter" },
            .{ inserts and declared.insert_scope == null and declared.insert_check.map.count() == 0, "insert_scope" },
        }) |write| if (!scoped and write[0]) return self.rules.refuse(at, "nothing says which rows the role writes: add '{s}', or a 'predicate' for all it does, which may be {{}}", .{write[1]});

        const owner = declared.owner orelse return;
        if (declared.insert_scope != null or declared.update_filter != null or declared.delete_filter != null)
            return self.rules.refuse(&at.field("owner"), "it says which rows each write reaches, so a write has no rule of its own for that", .{});
        const column = self.object.fields.get(owner.column) orelse return self.rules.refuse(&at.field("owner"), "'{s}' has no column '{s}'", .{ declared.collection, owner.column });
        if (inserts and column.is_generated) return self.rules.refuse(&at.field("owner"), "the database generates '{s}', so an insert cannot set it", .{owner.column});
    }

    /// The columns a write takes, as the role's schema shows them.
    fn writable(self: Table, names: []const []const u8, at: *const Place) !schema.ObjectType {
        if (names.len == 0) return self.rules.refuse(at, "expected at least one column", .{});
        var projection: schema.ObjectType = .{};
        for (names) |name| {
            const field = try self.settable(name, at);
            const column = try projection.fields.getOrPut(self.rules.arena, name);
            if (column.found_existing) return self.rules.reasons.refuse(error.DuplicateGrantColumn, at, "'{s}' is named twice", .{name});
            column.value_ptr.* = field;
        }
        return projection;
    }

    fn inserted(self: Table, names: []const []const u8, at: *const Place) !schema.ObjectType {
        var projection = try self.writable(names, at);
        if (self.declared.allow_explicit_owner) {
            const owner = self.declared.owner.?.column;
            var column = self.object.fields.get(owner).?;
            column.has_default = true; // The server supplies this value when omitted.
            try projection.fields.put(self.rules.arena, owner, column);
        }
        return projection;
    }

    /// A column that a write can set, whether the caller or the server does.
    fn settable(self: Table, name: []const u8, at: *const Place) !schema.ObjectField {
        const field = self.object.fields.get(name) orelse return self.rules.refuse(at, "'{s}' has no column '{s}'", .{ self.declared.collection, name });
        if (field.is_generated) return self.rules.refuse(at, "the database generates '{s}'", .{name});
        if (self.declared.owner) |owner| if (std.mem.eql(u8, owner.column, name)) return self.rules.refuse(at, "'{s}' is the owner, which the server sets", .{name});
        if (self.collection.tenant) |tenant| if (std.mem.eql(u8, tenant, name)) return self.rules.refuse(at, "'{s}' is the tenant, which the server sets", .{name});
        return field;
    }

    fn presets(
        self: Table,
        literals: std.json.ArrayHashMap(std.json.Value),
        session: std.json.ArrayHashMap([]const u8),
        columns: []const []const u8,
        comptime write: []const u8,
        at: *const Place,
    ) ![]const executor.Preset {
        const arena = self.rules.arena;
        var given = try literals.map.clone(arena);
        for (session.map.keys(), session.map.values()) |name, claim| {
            const entry = try given.getOrPut(arena, name);
            if (entry.found_existing) return self.rules.refuse(&at.field(write ++ "_session_presets"), "'{s}' has a preset already", .{name});
            entry.value_ptr.* = try rules.variable(arena, claim);
        }
        const out = try arena.alloc(executor.Preset, given.count());
        for (given.keys(), given.values(), out) |name, value, *preset| {
            const part = at.field(if (literals.map.contains(name)) write ++ "_presets" else write ++ "_session_presets");
            const here = part.field(name);
            const field = try self.settable(name, &here);
            if (named(columns, name)) return self.rules.refuse(&here, "the role may set it itself, by '" ++ write ++ "_columns'", .{});
            if (value == .null and !field.nullable) return self.rules.refuse(&here, "the column takes no null", .{});
            preset.* = .{ .column = name, .value = if (value == .null) .{ .scalar = .null } else try self.rules.compared(.{ .value = field }, value, &here) };
        }
        return out;
    }
};

/// `{column: value}` as the rule it is short for.
fn fixed(arena: std.mem.Allocator, filter: schema.metadata.FixedRowFilter) !?std.json.Value {
    if (filter.map.count() == 0) return null;
    var out: std.json.ObjectMap = .empty;
    for (filter.map.keys(), filter.map.values()) |column, value|
        try out.put(arena, column, if (value == .null) try rules.member(arena, "_is_null", .{ .bool = true }) else try rules.member(arena, "_eq", value));
    return .{ .object = out };
}

fn both(arena: std.mem.Allocator, one: ?ndc_ir.Expression, other: ?ndc_ir.Expression) !?ndc_ir.Expression {
    return .{ .and_ = try arena.dupe(ndc_ir.Expression, &.{ one orelse return other, other orelse return one }) };
}

fn offered(roots: ?[]const schema.metadata.QueryRoot) schema.Roots {
    var out: schema.Roots = .{ .select = false, .by_pk = false, .aggregate = false, .stream = false };
    for (roots orelse return .{}) |root| switch (root) {
        .select => out.select = true,
        .select_by_pk => out.by_pk = true,
        .select_aggregate => out.aggregate = true,
        .select_stream => out.stream = true,
    };
    return out;
}

fn readable(grants: executor.Grants, collection: []const u8) bool {
    return if (grants.getPtr(collection)) |grant| grant.read.columns.len != 0 else false;
}

test "role snapshot publishes only granted collections and columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try schema.buildSchemaModel(a, .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "todo" },
            .{ .schema_name = "public", .table_name = "account" },
        },
        .columns = &.{
            .{ .table_name = "todo", .column_name = "label", .pg_type = "text", .nullable = false },
            .{ .table_name = "todo", .column_name = "owner", .pg_type = "integer", .nullable = false },
        },
    });
    const declaration: schema.metadata.Role = .{
        .name = "user",
        .select = &.{.{
            .collection = "todo",
            .columns = &.{"label"},
            .owner = .{ .column = "owner", .claim = "x-hasura-user-id" },
        }},
    };
    const reasons: Reasons = .{ .arena = a };
    const registry = try compile(a, &base, &.{declaration}, reasons);
    const role = registry.get("user").?;
    try std.testing.expect(!role.schema_model.collections.contains("account"));
    try std.testing.expect(!role.schema_model.object_types.get("todo").?.fields.contains("owner"));
    try std.testing.expect(role.type_system.mutation_type_name == null);
    try std.testing.expect(role.type_system.get("todo_aggregate_fields") == null);
    try std.testing.expectError(error.DuplicateRole, compile(a, &base, &.{ declaration, declaration }, reasons));
}
