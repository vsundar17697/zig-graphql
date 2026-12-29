//! Actions (v2's): typed query and mutation fields that an application's HTTP
//! handler answers. This module puts them into each caller's schema and judges
//! what a handler answered. The caller makes the call, outside any database
//! transaction. See docs/decisions/0018.

const std = @import("std");
const schema = @import("schema");
const executor = @import("executor");
const graphql_schema = @import("graphql_schema");
const graphql_parser = @import("graphql_parser");
const roles_mod = @import("roles.zig");
const transform = @import("request_template");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Place = graphql_parser.Place;
const Reasons = graphql_parser.Reasons;
const Types = graphql_schema.TypeSystem;
const TypeRef = graphql_schema.TypeRef;
const TypeDeclaration = schema.metadata.ActionType;
pub const Declaration = schema.metadata.Action;

pub const max_timeout_seconds = 300;

pub const Error = Allocator.Error || error{
    InvalidAction,
    InvalidActionType,
    /// A name a table, a command or a built-in type already has.
    SchemaCollision,
    UnknownRole,
};

pub const Action = struct {
    declared: Declaration,
    output: TypeRef,
    /// Of the object it answers.
    relationships: []const TypeDeclaration.Relationship = &.{},

    pub fn mutation(self: *const Action) bool {
        return self.declared.operation == .mutation;
    }

    pub fn asynchronous(self: *const Action) bool {
        return self.declared.kind == .asynchronous;
    }
};

pub const Actions = struct {
    items: []const Action = &.{},

    pub fn anyAsynchronous(self: Actions) bool {
        for (self.items) |*action| if (action.asynchronous()) return true;
        return false;
    }

    pub fn find(self: Actions, name: []const u8) ?*const Action {
        for (self.items) |*action| if (std.mem.eql(u8, action.declared.name, name)) return action;
        return null;
    }
};

const builtin = [_][]const u8{ "Int", "Float", "String", "Boolean", "ID" };

fn listed(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

/// A type as GraphQL writes it, such as `[Item!]!`.
pub fn typeRef(arena: Allocator, written: []const u8) (Allocator.Error || error{InvalidActionType})!TypeRef {
    return parseRef(arena, written, 0);
}

fn parseRef(arena: Allocator, written: []const u8, depth: usize) (Allocator.Error || error{InvalidActionType})!TypeRef {
    if (depth > 8) return error.InvalidActionType;
    if (std.mem.endsWith(u8, written, "!")) {
        const inner = try arena.create(TypeRef);
        inner.* = try parseRef(arena, written[0 .. written.len - 1], depth + 1);
        if (inner.* == .non_null) return error.InvalidActionType;
        return .{ .non_null = inner };
    }
    if (written.len >= 2 and written[0] == '[' and written[written.len - 1] == ']') {
        const inner = try arena.create(TypeRef);
        inner.* = try parseRef(arena, written[1 .. written.len - 1], depth + 1);
        return .{ .list = inner };
    }
    if (!schema.isName(written)) return error.InvalidActionType;
    return .{ .named = written };
}

fn namedOf(ref: TypeRef) []const u8 {
    return switch (ref) {
        .named => |name| name,
        .list, .non_null => |inner| namedOf(inner.*),
    };
}

const Position = enum { input, output };

const Publication = struct {
    arena: Allocator,
    admin: *const Types,
    declared: []const TypeDeclaration,
    /// What the schema being added to may read; null for the operator's.
    grants: ?*const executor.Grants = null,
    /// Where the types are declared.
    listed_at: Place,
    reasons: Reasons,

    fn declaration(self: Publication, name: []const u8) ?*const TypeDeclaration {
        return &self.declared[self.position(name) orelse return null];
    }

    fn position(self: Publication, name: []const u8) ?usize {
        for (self.declared, 0..) |found, index| if (std.mem.eql(u8, found.name, name)) return index;
        return null;
    }

    fn typed(self: Publication, written: []const u8, at: *const Place) Error!TypeRef {
        return typeRef(self.arena, written) catch |err| switch (err) {
            error.OutOfMemory => err,
            error.InvalidActionType => self.reasons.refuse(err, at, "'{s}' is no type as GraphQL writes one, such as [String!]!", .{written}),
        };
    }

    /// Puts the type `name`, which `at` refers to, and all it refers to into `types`.
    fn need(self: Publication, types: *Types, name: []const u8, used: Position, at: *const Place) Error!void {
        const arena = self.arena;
        if (self.position(name)) |index| {
            const found = &self.declared[index];
            if (found.kind == .input and used == .output)
                return self.reasons.refuse(error.InvalidActionType, at, "'{s}' is an input, and is not answered", .{name});
            if (found.kind == .object and used == .input)
                return self.reasons.refuse(error.InvalidActionType, at, "'{s}' is an object, and is not sent", .{name});
            if (types.types.contains(name)) return;
            const here = self.listed_at.item(index);
            const fields_at = here.field("fields");
            switch (found.kind) {
                .scalar => try types.types.put(arena, name, .{ .scalar = .any }),
                .@"enum" => try types.types.put(arena, name, .{ .enum_ = .{ .name = name, .values = found.values } }),
                .input => {
                    const fields = try arena.alloc(graphql_schema.InputField, found.fields.len);
                    for (found.fields, fields) |field, *out| out.* = .{ .name = field.name, .type = try typeRef(arena, field.type), .rule = .sent };
                    // Registered before what it refers to: a type may name itself.
                    try types.types.put(arena, name, .{ .input_object = .{ .name = name, .fields = fields } });
                    for (fields, 0..) |field, number| {
                        const field_at = fields_at.item(number);
                        try self.need(types, namedOf(field.type), .input, &field_at.field("type"));
                    }
                },
                .object => {
                    var fields: std.ArrayListUnmanaged(graphql_schema.ObjectField) = .empty;
                    for (found.fields) |field| try fields.append(arena, .{ .name = field.name, .type = try typeRef(arena, field.type) });
                    for (found.relationships) |relationship| try self.join(types, &fields, relationship);
                    try types.types.put(arena, name, .{ .object = .{ .name = name, .fields = fields.items } });
                    for (found.fields, 0..) |field, number| {
                        const field_at = fields_at.item(number);
                        try self.need(types, namedOf(try typeRef(arena, field.type)), .output, &field_at.field("type"));
                    }
                },
            }
            return;
        }
        // A scalar or enum the schema already has, never a table's object.
        const existing = types.get(name) orelse self.admin.get(name) orelse {
            if (!listed(&builtin, name)) return self.reasons.refuse(error.InvalidActionType, at, "'{s}' is no declared type, and no column is of it", .{name});
            return types.types.put(arena, name, graphql_schema.scalarOf(name));
        };
        if (existing != .scalar and existing != .enum_)
            return self.reasons.refuse(error.InvalidActionType, at, "'{s}' is a type of the tables, and an action has its own", .{name});
        try types.types.put(arena, name, existing);
    }

    /// The fields a relationship adds, where the schema can read its table.
    fn join(self: Publication, types: *const Types, fields: *std.ArrayListUnmanaged(graphql_schema.ObjectField), relationship: TypeDeclaration.Relationship) Error!void {
        const arena = self.arena;
        if (self.grants) |grants| {
            const grant = grants.getPtr(relationship.target) orelse return;
            if (grant.read.columns.len == 0) return;
        }
        const target = types.get(relationship.target) orelse return;
        if (target != .object) return;
        const row: TypeRef = .{ .named = relationship.target };
        if (relationship.kind == .object)
            return fields.append(arena, .{ .name = relationship.name, .type = row, .joined = true });
        const rows = try typeRef(arena, try std.fmt.allocPrint(arena, "[{s}!]!", .{relationship.target}));
        const arguments = graphql_schema.collectionArguments(arena, types, relationship.target) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.SchemaCollision;
        try fields.append(arena, .{ .name = relationship.name, .type = rows, .arguments = arguments, .joined = true });
        const summary = try std.fmt.allocPrint(arena, "{s}_aggregate", .{relationship.target});
        if (types.get(summary) == null) return;
        try fields.append(arena, .{
            .name = try std.fmt.allocPrint(arena, "{s}_aggregate", .{relationship.name}),
            .type = try typeRef(arena, try std.fmt.allocPrint(arena, "{s}!", .{summary})),
            .arguments = arguments,
            .joined = true,
        });
    }

    /// Every relationship joins declared scalar fields to columns of a table,
    /// on a type nothing else holds.
    fn checkRelationships(self: Publication, model: *const schema.SchemaModel) Error!void {
        const reasons = self.reasons;
        const wrong = error.InvalidActionType;
        for (self.declared, 0..) |found, position_| {
            const here = self.listed_at.item(position_);
            const fields_at = here.field("fields");
            for (found.fields, 0..) |field, number| {
                const held = self.declaration(namedOf(try typeRef(self.arena, field.type))) orelse continue;
                if (held.relationships.len != 0)
                    return reasons.refuse(wrong, &fields_at.item(number), "'{s}' has relationships, and only what an action answers itself may", .{held.name});
            }
            if (found.relationships.len == 0) continue;
            const joins_at = here.field("relationships");
            if (found.kind != .object) return reasons.refuse(wrong, &joins_at, "only an object has relationships", .{});
            var names: std.StringHashMapUnmanaged(void) = .empty;
            for (found.fields) |field| try names.put(self.arena, field.name, {});
            for (found.relationships, 0..) |relationship, number| {
                const at = joins_at.item(number);
                if (!schema.isName(relationship.name)) return reasons.refuse(wrong, &at.field("name"), "'{s}' is no GraphQL name", .{relationship.name});
                for ([_]?[]const u8{
                    relationship.name,
                    if (relationship.kind == .array) try std.fmt.allocPrint(self.arena, "{s}_aggregate", .{relationship.name}) else null,
                }) |name| if ((try names.getOrPut(self.arena, name orelse continue)).found_existing)
                    return reasons.refuse(wrong, &at.field("name"), "'{s}' has a field '{s}' already", .{ found.name, name.? });
                const target = model.collections.get(relationship.target) orelse
                    return reasons.refuse(wrong, &at.field("target"), "'{s}' is no tracked table", .{relationship.target});
                // The rows are read as the table's own type.
                if (target.logical) return reasons.refuse(wrong, &at.field("target"), "'{s}' is what a query answers, and no table", .{relationship.target});
                const columns = model.object_types.get(target.object_type).?;
                const pairs_at = at.field("columns");
                if (relationship.columns.len == 0) return reasons.refuse(wrong, &pairs_at, "expected at least one column", .{});
                for (relationship.columns, 0..) |pair, index| {
                    const pair_at = pairs_at.item(index);
                    const to_at = pair_at.field("target");
                    for (relationship.columns[0..index]) |earlier|
                        if (std.mem.eql(u8, earlier.target, pair.target)) return reasons.refuse(wrong, &to_at, "'{s}' is joined twice", .{pair.target});
                    const to = columns.fields.get(pair.target) orelse return reasons.refuse(wrong, &to_at, "'{s}' has no column '{s}'", .{ relationship.target, pair.target });
                    if (to.array or to.computed) return reasons.refuse(wrong, &to_at, "'{s}' is a list, or computed, and is not joined", .{pair.target});
                    const from_at = pair_at.field("source");
                    const from = for (found.fields) |field| {
                        if (std.mem.eql(u8, field.name, pair.source)) break try typeRef(self.arena, field.type);
                    } else return reasons.refuse(wrong, &from_at, "'{s}' has no field '{s}'", .{ found.name, pair.source });
                    const value = if (from == .non_null) from.non_null.* else from;
                    const held = if (value == .named) self.declaration(value.named) else null;
                    if (value != .named or (held != null and held.?.kind == .object))
                        return reasons.refuse(wrong, &from_at, "'{s}' is a list, or an object, and is not joined", .{pair.source});
                }
            }
        }
    }

    fn checkTypes(self: Publication) Error!void {
        const reasons = self.reasons;
        const wrong = error.InvalidActionType;
        for (self.declared, 0..) |found, index| {
            const here = self.listed_at.item(index);
            const name_at = here.field("name");
            if (!schema.isName(found.name)) return reasons.refuse(wrong, &name_at, "'{s}' is no GraphQL name", .{found.name});
            if (listed(&builtin, found.name) or self.admin.types.contains(found.name))
                return reasons.refuse(error.SchemaCollision, &name_at, "the schema has a type '{s}' already", .{found.name});
            if (self.position(found.name) != index) return reasons.refuse(error.SchemaCollision, &name_at, "'{s}' is declared twice", .{found.name});
            const fields_at = here.field("fields");
            const values_at = here.field("values");
            const composite = found.kind == .input or found.kind == .object;
            if (composite and found.fields.len == 0) return reasons.refuse(wrong, &fields_at, "expected at least one field", .{});
            if (!composite and found.fields.len != 0) return reasons.refuse(wrong, &fields_at, "only an input or an object has fields", .{});
            if (found.kind == .@"enum" and found.values.len == 0) return reasons.refuse(wrong, &values_at, "expected at least one value", .{});
            if (found.kind != .@"enum" and found.values.len != 0) return reasons.refuse(wrong, &values_at, "only an enum has values", .{});
            for (found.values, 0..) |value, number| if (!schema.isName(value))
                return reasons.refuse(wrong, &values_at.item(number), "'{s}' is no GraphQL name", .{value});
            try self.checkFields(found.fields, &fields_at, wrong);
        }
    }

    fn checkFields(self: Publication, fields: []const TypeDeclaration.Field, listed_at: *const Place, wrong: Error) Error!void {
        for (fields, 0..) |field, number| {
            const at = listed_at.item(number);
            if (!schema.isName(field.name)) return self.reasons.refuse(wrong, &at.field("name"), "'{s}' is no GraphQL name", .{field.name});
            for (fields[0..number]) |earlier| if (std.mem.eql(u8, earlier.name, field.name))
                return self.reasons.refuse(wrong, &at.field("name"), "'{s}' is declared twice", .{field.name});
            _ = try self.typed(field.type, &at.field("type"));
        }
    }

    /// Adds the action's root field, and its types, to one schema.
    fn add(self: Publication, types: *Types, action: *const Action, at: *const Place) Error!void {
        const arena = self.arena;
        const declared = action.declared;
        const arguments_at = at.field("arguments");
        const arguments = try arena.alloc(graphql_schema.FieldArgument, declared.arguments.len);
        for (declared.arguments, arguments, 0..) |argument, *out, number| {
            const argument_at = arguments_at.item(number);
            out.* = .{ .name = argument.name, .type = try typeRef(arena, argument.type), .rule = .sent };
            try self.need(types, namedOf(out.type), .input, &argument_at.field("type"));
        }
        try self.need(types, namedOf(action.output), .output, &at.field("output"));

        if (!action.asynchronous())
            return self.root(types, action.mutation(), .{ .name = declared.name, .type = action.output, .arguments = arguments });

        for ([_][]const u8{ "uuid", "timestamptz", "json" }) |name| {
            if (!types.types.contains(name)) try types.types.put(arena, name, self.admin.get(name) orelse graphql_schema.scalarOf(name));
        }
        const uuid = try typeRef(arena, "uuid!");
        const answered = try arena.alloc(graphql_schema.ObjectField, 4);
        answered[0] = .{ .name = "created_at", .type = try typeRef(arena, "timestamptz!") };
        answered[1] = .{ .name = "errors", .type = try typeRef(arena, "json") };
        answered[2] = .{ .name = "id", .type = uuid };
        // As v2 declares it, although it is null until the handler answers.
        answered[3] = .{ .name = "output", .type = action.output };
        try types.types.put(arena, declared.name, .{ .object = .{ .name = declared.name, .fields = answered } });
        const by_id = try arena.alloc(graphql_schema.FieldArgument, 1);
        by_id[0] = .{ .name = "id", .type = uuid };
        try self.root(types, true, .{ .name = declared.name, .type = uuid, .arguments = arguments });
        try self.root(types, false, .{ .name = declared.name, .type = .{ .named = declared.name }, .arguments = by_id });
    }

    fn root(self: Publication, types: *Types, writes: bool, field: graphql_schema.ObjectField) Error!void {
        const arena = self.arena;
        const name = if (writes) types.mutation_type_name orelse "mutation_root" else types.query_type_name;
        var existing: []const graphql_schema.ObjectField = if (types.get(name)) |definition| definition.object.fields else &.{};
        // The placeholder stands only while there is nothing else to query.
        if (!writes and existing.len == 1 and std.mem.eql(u8, existing[0].name, "no_queries_available")) existing = &.{};
        const fields = try arena.alloc(graphql_schema.ObjectField, existing.len + 1);
        @memcpy(fields[0..existing.len], existing);
        fields[existing.len] = field;
        try types.types.put(arena, name, .{ .object = .{ .name = name, .fields = fields } });
        if (writes) types.mutation_type_name = name;
    }
};

fn hasField(types: *const Types, root: []const u8, name: []const u8) bool {
    const definition = types.get(root) orelse return false;
    for (definition.object.fields) |field| if (std.mem.eql(u8, field.name, name)) return true;
    return false;
}

fn check(arena: Allocator, declared: Declaration, at: *const Place, reasons: Reasons) Error!void {
    const wrong = error.InvalidAction;
    if (!schema.isName(declared.name)) return reasons.refuse(wrong, &at.field("name"), "'{s}' is no GraphQL name", .{declared.name});
    try transform.checkCall(declared, max_timeout_seconds, wrong, at, reasons);
    if (declared.kind == .asynchronous and declared.operation != .mutation)
        return reasons.refuse(wrong, &at.field("kind"), "only a mutation is asynchronous", .{});
    if (declared.idempotent and declared.kind != .asynchronous)
        return reasons.refuse(wrong, &at.field("idempotent"), "only an asynchronous action is sent again", .{});
    if (declared.request_transform) |request| transform.check(arena, request, declared.url, &at.field("request_transform"), reasons) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else wrong;
    if (declared.response_transform) |template| _ = transform.readJson(arena, template, &at.field("response_transform"), reasons) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else wrong;
}

/// Puts every action into the operator's schema and into the schema of each
/// role it names. An inherited role may call what any of its parents may.
pub fn publish(
    arena: Allocator,
    model: *const schema.SchemaModel,
    types: *Types,
    registry: *roles_mod.Registry,
    inherited: []const schema.metadata.InheritedRole,
    declared_types: []const TypeDeclaration,
    declarations: []const Declaration,
    reasons: Reasons,
) Error!Actions {
    const top: Place = .{};
    const listed_at = top.field("actions");
    var publication: Publication = .{ .arena = arena, .admin = types, .declared = declared_types, .listed_at = top.field("action_types"), .reasons = reasons };
    try publication.checkTypes();
    try publication.checkRelationships(model);
    const items = try arena.alloc(Action, declarations.len);
    for (declarations, items, 0..) |declared, *action, index| {
        const at = listed_at.item(index);
        const name_at = at.field("name");
        try check(arena, declared, &at, reasons);
        try publication.checkFields(declared.arguments, &at.field("arguments"), error.InvalidAction);
        // Generated write names are read by prefix elsewhere.
        for ([_][]const u8{ "insert_", "update_", "delete_" }) |prefix| if (std.mem.startsWith(u8, declared.name, prefix))
            return reasons.refuse(error.SchemaCollision, &name_at, "a name that starts with '{s}' is that of a table's write", .{prefix});
        if (hasField(types, types.query_type_name, declared.name) or hasField(types, types.mutation_type_name orelse "mutation_root", declared.name))
            return reasons.refuse(error.SchemaCollision, &name_at, "the schema has a field '{s}' already", .{declared.name});
        // The result of an asynchronous call is a type of the action's name.
        if (declared.kind == .asynchronous and (types.types.contains(declared.name) or publication.declaration(declared.name) != null))
            return reasons.refuse(error.SchemaCollision, &name_at, "the schema has a type '{s}' already", .{declared.name});
        action.* = .{ .declared = declared, .output = try publication.typed(declared.output, &at.field("output")) };
        if (publication.declaration(namedOf(action.output))) |answered| action.relationships = answered.relationships;
        publication.grants = null;
        try publication.add(types, action, &at);
        for (declared.roles) |name| if (!registry.contains(name))
            return reasons.refuse(error.UnknownRole, &at.field("roles"), "'{s}' is no role", .{name});

        var iterator = registry.iterator();
        while (iterator.next()) |entry| {
            const name = entry.key_ptr.*;
            const through_parent = for (inherited) |composed| {
                if (!std.mem.eql(u8, composed.name, name)) continue;
                for (composed.roles) |parent| {
                    if (listed(declared.roles, parent)) break;
                } else continue;
                break true;
            } else false;
            if (!listed(declared.roles, name) and !through_parent) continue;
            const role = entry.value_ptr;
            for ([_]?*roles_mod.Role{ role, if (role.backend) |backend| @constCast(backend) else null }) |target| {
                const granted = target orelse continue;
                publication.grants = &granted.grants;
                try publication.add(&granted.type_system, action, &at);
                // The handler is told who calls, as v2 tells it.
                granted.takes_session = true;
            }
        }
    }
    return .{ .items = items };
}

/// The arguments the handler receives: those the caller gave.
pub fn input(arena: Allocator, field: graphql_parser.Field) !Value {
    var out: std.json.ObjectMap = .empty;
    for (field.arguments) |argument| try out.put(arena, argument.name, try graphql_parser.toJson(arena, argument.value));
    return .{ .object = out };
}

pub const Judged = union(enum) {
    value: Value,
    /// Why the answer does not have the declared type.
    invalid: []const u8,
};

/// The handler's `answer` as `selection` asks for it, checked against the
/// declared type. A null selection checks and keeps every declared field.
/// `types` is the schema that validated the selection.
pub fn shape(
    arena: Allocator,
    types: *const Types,
    ref: TypeRef,
    selection: ?[]const graphql_parser.Field,
    answer: Value,
) Allocator.Error!Judged {
    if (ref == .non_null) {
        if (answer == .null) return .{ .invalid = "a value that may not be null is null or missing" };
        return shape(arena, types, ref.non_null.*, selection, answer);
    }
    if (answer == .null) return .{ .value = .null };
    switch (ref) {
        .non_null => unreachable,
        .list => |inner| {
            if (answer != .array) return .{ .invalid = "expected a list" };
            var out = std.json.Array.init(arena);
            for (answer.array.items) |item| switch (try shape(arena, types, inner.*, selection, item)) {
                .value => |value| try out.append(value),
                .invalid => |why| return .{ .invalid = why },
            };
            return .{ .value = .{ .array = out } };
        },
        .named => |name| {
            const definition = types.get(name) orelse return .{ .invalid = "unknown type" };
            switch (definition) {
                .input_object, .interface, .union_ => return .{ .invalid = "unknown type" },
                .enum_ => |enumeration| {
                    if (answer != .string or !listed(enumeration.values, answer.string)) return .{ .invalid = "not a value of its enum" };
                    return .{ .value = answer };
                },
                .scalar => {
                    const eql = std.mem.eql;
                    const fits = if (eql(u8, name, "Int"))
                        answer == .integer and std.math.cast(i32, answer.integer) != null
                    else if (eql(u8, name, "Float"))
                        answer == .integer or answer == .float or answer == .number_string
                    else if (eql(u8, name, "String"))
                        answer == .string
                    else if (eql(u8, name, "Boolean"))
                        answer == .bool
                    else if (eql(u8, name, "ID"))
                        answer == .string or answer == .integer
                    else
                        true;
                    return if (fits) .{ .value = answer } else .{ .invalid = "a value of the wrong type" };
                },
                .object => |object| {
                    if (answer != .object) return .{ .invalid = "expected an object" };
                    // Every declared field must hold, asked for or not.
                    for (object.fields) |field| {
                        if (field.joined) continue;
                        const given = answer.object.get(field.name) orelse .null;
                        if (given == .null and field.type == .non_null)
                            return .{ .invalid = "a value that may not be null is null or missing" };
                    }
                    var out: std.json.ObjectMap = .empty;
                    if (selection == null) for (object.fields) |field| {
                        if (field.joined) continue;
                        const given = answer.object.get(field.name) orelse .null;
                        switch (try shape(arena, types, field.type, null, given)) {
                            .value => |value| try out.put(arena, field.name, value),
                            .invalid => |why| return .{ .invalid = why },
                        }
                    };
                    for (selection orelse &.{}) |child| {
                        if (std.mem.eql(u8, child.name, "__typename")) {
                            try out.put(arena, child.responseKey(), .{ .string = name });
                            continue;
                        }
                        const field = for (object.fields) |candidate| {
                            if (std.mem.eql(u8, candidate.name, child.name)) break candidate;
                        } else return .{ .invalid = "unknown field" };
                        // Its place in the answer; the join fills it.
                        if (field.joined) {
                            try out.put(arena, child.responseKey(), .null);
                            continue;
                        }
                        const given = answer.object.get(field.name) orelse .null;
                        switch (try shape(arena, types, field.type, child.selection_set, given)) {
                            .value => |value| try out.put(arena, child.responseKey(), value),
                            .invalid => |why| return .{ .invalid = why },
                        }
                    }
                    return .{ .value = .{ .object = out } };
                },
            }
        },
    }
}

pub const Result = struct { id: []const u8, created_at: []const u8, output: ?Value, errors: ?Value };

/// An asynchronous call as `selection` asks for it.
pub fn result(
    arena: Allocator,
    types: *const Types,
    action: *const Action,
    selection: []const graphql_parser.Field,
    stored: Result,
) Allocator.Error!Judged {
    var out: std.json.ObjectMap = .empty;
    for (selection) |child| {
        const value: Value = if (std.mem.eql(u8, child.name, "id"))
            .{ .string = stored.id }
        else if (std.mem.eql(u8, child.name, "created_at"))
            .{ .string = stored.created_at }
        else if (std.mem.eql(u8, child.name, "errors"))
            stored.errors orelse .null
        else if (std.mem.eql(u8, child.name, "__typename"))
            .{ .string = action.declared.name }
        else if (stored.output) |answered| switch (try shape(arena, types, action.output, child.selection_set, answered)) {
            .value => |shaped| shaped,
            .invalid => |why| return .{ .invalid = why },
        } else .null;
        try out.put(arena, child.responseKey(), value);
    }
    return .{ .value = .{ .object = out } };
}

pub const Refusal = struct {
    message: []const u8,
    extensions: Value,
    /// The body's own `code`, which is all a stored error keeps.
    code: []const u8,
};

/// A 4xx answer as v2 passes it on, or null where it is not one a handler means
/// for the caller.
pub fn refusal(arena: Allocator, status: u16, body: []const u8) Allocator.Error!?Refusal {
    if (status < 400 or status >= 500) return null;
    const parsed = std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    if (parsed != .object) return null;
    const message = parsed.object.get("message") orelse return null;
    if (message != .string) return null;
    const given_code = parsed.object.get("code");
    const code = if (given_code != null and given_code.? == .string) given_code.?.string else "unexpected";
    // The handler's own extensions are the whole of them.
    if (parsed.object.get("extensions")) |given| if (given == .object)
        return .{ .message = message.string, .extensions = given, .code = code };
    var extensions: std.json.ObjectMap = .empty;
    try extensions.put(arena, "path", .{ .string = "$" });
    try extensions.put(arena, "code", .{ .string = code });
    return .{ .message = message.string, .extensions = .{ .object = extensions }, .code = code };
}
