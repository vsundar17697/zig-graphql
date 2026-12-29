const std = @import("std");
const extension = @import("extension.zig");
const ndc_ir = @import("ndc_ir");

/// What compares a value of it is in `operators.zig`.
pub const ScalarType = struct {
    name: []const u8,
    /// A database enum: its values travel as text.
    text_enum: bool = false,
    /// A client may write it as a list. See `extension`.
    lists: bool = false,
};

fn among(name: []const u8, names: []const []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    return false;
}

pub fn isIntegerScalar(name: []const u8) bool {
    return among(name, &.{ "smallint", "Int", "bigint" });
}

pub fn isFloatScalar(name: []const u8) bool {
    return among(name, &.{ "Float", "float8" });
}

pub fn isNumberScalar(name: []const u8) bool {
    return isIntegerScalar(name) or isFloatScalar(name) or among(name, &.{ "numeric", "money" });
}

pub fn isTextScalar(name: []const u8) bool {
    return among(name, &.{ "String", "bpchar", "citext" });
}

/// `geometry` and `geography`, which travel as GeoJSON.
pub fn isGeoScalar(name: []const u8) bool {
    return among(name, &.{ "geometry", "geography" });
}

pub fn isJsonScalar(name: []const u8) bool {
    return among(name, &.{ "json", "jsonb" });
}

/// The PostgreSQL types pg-gql knows, by the names v2 gives their scalars.
/// Every other scalar is a PostgreSQL enum, named for its type.
pub const builtin_scalars = [_][]const u8{
    "smallint",       "Int",            "bigint",        "Float",          "float8",       "numeric",
    "money",          "String",         "bpchar",        "citext",         "name",         "Boolean",
    "date",           "timestamp",      "timestamptz",   "time",           "timetz",       "interval",
    "uuid",           "json",           "jsonb",         "bytea",          "inet",         "cidr",
    "macaddr",        "macaddr8",       "bit",           "varbit",         "xml",          "oid",
    "int4range",      "int8range",      "numrange",      "daterange",      "tsrange",      "tstzrange",
    "int4multirange", "int8multirange", "nummultirange", "datemultirange", "tsmultirange", "tstzmultirange",
    "tsvector",       "tsquery",        "point",         "ltree",          "lquery",       "ltxtquery",
    "hstore",         "geometry",       "geography",
};

pub fn isEnumScalar(name: []const u8) bool {
    return !among(name, &builtin_scalars);
}

pub fn isUuid(value: []const u8) bool {
    if (value.len != 36) return false;
    for (value, 0..) |byte, i| switch (i) {
        8, 13, 18, 23 => if (byte != '-') return false,
        else => if (!std.ascii.isHex(byte)) return false,
    };
    return true;
}

pub const ObjectField = struct {
    /// Key into SchemaModel.scalar_types.
    scalar_type: []const u8,
    /// The SQL type a compared value must be told it is, where PostgreSQL does
    /// not infer it: a composite's.
    cast: []const u8 = "",
    nullable: bool,
    /// An array of `scalar_type`.
    array: bool = false,
    /// True if Postgres supplies a value when one isn't given (a literal
    /// DEFAULT expression, or a serial/identity column) -- the column may
    /// still be explicitly supplied to `insert_<t>`, it's just optional (see
    /// docs/decisions/0010-mutation-procedure-naming.md).
    has_default: bool = false,
    /// True for `GENERATED ALWAYS AS (...) STORED` columns -- Postgres
    /// rejects writes to these outright, so `insert_<t>`/`update_<t>_by_pk`
    /// must exclude them entirely, not just mark them optional.
    is_generated: bool = false,
    /// A computed field: readable only, and no column of the table.
    computed: bool = false,
    /// What extensions add to it. Whoever may read the column may read these.
    measures: []const extension.Measure = &.{},
    filters: []const extension.Call = &.{},

    pub const NumericKind = enum { integer, float, decimal };

    pub fn isExactDecimal(self: ObjectField) bool {
        return std.mem.eql(u8, self.scalar_type, "numeric");
    }

    pub fn incrementKind(self: ObjectField) ?NumericKind {
        return if (self.is_generated) null else self.numericKind();
    }

    fn numericKind(self: ObjectField) ?NumericKind {
        if (self.array) return null;
        if (self.isExactDecimal() or std.mem.eql(u8, self.scalar_type, "money")) return .decimal;
        if (isIntegerScalar(self.scalar_type)) return .integer;
        if (isFloatScalar(self.scalar_type)) return .float;
        return null;
    }

    /// The scalar v2 gives an aggregate of this column: `sum` keeps the
    /// column's, the other statistics are `Float`. Unlike v2, the sum of a
    /// `bigint` and every statistic of a `numeric` stay exact `numeric`,
    /// which this engine answers as strings.
    pub fn aggregateResultScalar(self: ObjectField, function: ndc_ir.AggregateFunction) ?[]const u8 {
        const kind = self.numericKind();
        switch (function) {
            .min, .max => {
                if (self.array or kind != null or isTextScalar(self.scalar_type) or isEnumScalar(self.scalar_type) or
                    among(self.scalar_type, &.{ "date", "timestamp", "timestamptz", "timetz", "uuid", "ltree" }))
                    return self.scalar_type;
                return null;
            },
            .sum => {
                if (kind == null) return null;
                return if (std.mem.eql(u8, self.scalar_type, "bigint")) "numeric" else self.scalar_type;
            },
            .avg, .stddev, .stddev_pop, .stddev_samp, .variance, .var_pop, .var_samp => {
                if (kind == null) return null;
                return if (self.isExactDecimal()) "numeric" else "Float";
            },
            .extent => return if (isGeoScalar(self.scalar_type) and !self.array) "Float" else null,
        }
    }

    /// Whether the result of `function` is itself an array.
    pub fn aggregateResultIsArray(self: ObjectField, function: ndc_ir.AggregateFunction) bool {
        return function == .extent or (self.array and (function == .min or function == .max));
    }

    pub fn supportsAggregateOrder(self: ObjectField, function: ndc_ir.OrderAggregate) bool {
        return switch (function) {
            .count, .column_count => true,
            else => self.aggregateResultScalar(std.meta.stringToEnum(ndc_ir.AggregateFunction, @tagName(function)).?) != null,
        };
    }
};

/// Preserves insertion order so field order is deterministic (matches the
/// column order Postgres reports), the same determinism concern as
/// ndc_ir.FieldSelection.
pub const ObjectType = struct {
    fields: std.StringArrayHashMapUnmanaged(ObjectField) = .{},
};

pub const ColumnName = struct { db: []const u8, api: []const u8 };

/// The shape of the rows a native query returns.
pub const LogicalModel = struct {
    name: []const u8,
    fields: []const Field,

    pub const Field = struct { name: []const u8, type: []const u8, nullable: bool = true };
};

/// SQL the operator wrote, published as a root field. `{{name}}` in it stands
/// for an argument, which is always bound as a parameter.
pub const NativeQuery = struct {
    name: []const u8,
    sql: []const u8,
    arguments: []const Argument = &.{},
    /// A logical model's name.
    returns: []const u8,

    pub const Argument = struct { name: []const u8, type: []const u8, nullable: bool = false };
};

/// What the global IDs of one table are made of.
pub const Identity = struct {
    /// The declared type name, which outlives a renamed table.
    type: []const u8,
    /// Former names, still accepted.
    aliases: []const []const u8 = &.{},
    /// The served tenant, set once before any request.
    tenant: []const u8 = "",
    /// The key's database column names, in key order.
    key: []const []const u8,
};

/// A field a SQL function computes from a row of its table.
pub const ComputedField = struct {
    name: []const u8,
    db_schema: []const u8,
    db_name: []const u8,
    /// Arguments after the row.
    arguments: []const Function.Argument = &.{},
    /// The collection whose rows it returns, if it returns rows.
    /// As v2, these are a list even when the function returns one row.
    rows: ?[]const u8 = null,
    /// Of the value, when it returns one.
    scalar_type: []const u8 = "",
    /// Set for `globalId`, which SQL composes itself: there is no function.
    identity: ?*Identity = null,

    /// One that takes only the row and returns a value reads like a column.
    pub fn isColumn(self: ComputedField) bool {
        return self.rows == null and self.arguments.len == 0;
    }
};

pub const TrackedComputedField = struct { source: []const u8, name: []const u8, function: []const u8 };

pub const Roots = struct { select: bool = true, by_pk: bool = true, aggregate: bool = true, stream: bool = true };

/// The signed claim that selects a tenant, and that its rows are matched to.
pub const tenant_claim = "x-hasura-tenant-id";

pub const Collection = struct {
    /// Where tenants share this table, the column (by its API name) that says
    /// whose a row is. Every read and write of it is held to the caller's.
    tenant: ?[]const u8 = null,
    db_schema: []const u8,
    db_table: []const u8,
    /// Key into SchemaModel.object_types: a collection's own, or the one of the
    /// logical model that a native query returns.
    object_type: []const u8,
    primary_key: []const []const u8 = &.{},
    conflict_constraints: std.StringHashMapUnmanaged(void) = .{},
    /// Every column, and only for a table with a renamed one. Everything above
    /// SQL generation uses the API names.
    columns: []const ColumnName = &.{},
    /// No column can be written: nothing may insert, update or delete.
    read_only: bool = false,
    computed: []const ComputedField = &.{},
    /// The query root fields a role's view of this collection publishes.
    roots: Roots = .{},
    /// Those it publishes for subscriptions.
    live_roots: Roots = .{},
    /// A logical model: rows only a native query produces, with no table.
    logical: bool = false,
    /// Set while generating one statement: which of its masks narrows reads of
    /// this table, and the columns that mask can null.
    mask: ?u32 = null,
    masked: []const []const u8 = &.{},

    /// The column as a join reads it, past any mask.
    pub fn joinColumn(self: Collection, arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]const u8 {
        for (self.masked) |column| if (std.mem.eql(u8, column, name))
            return std.fmt.allocPrint(arena, "__pg_gql_raw_{s}", .{name});
        return name;
    }

    pub fn computedField(self: Collection, name: []const u8) ?ComputedField {
        for (self.computed) |field| if (std.mem.eql(u8, field.name, name)) return field;
        return null;
    }

    pub fn dbColumn(self: Collection, api: []const u8) []const u8 {
        for (self.columns) |column| if (std.mem.eql(u8, column.api, api)) return column.db;
        return api;
    }

    pub fn apiColumn(self: Collection, db: []const u8) []const u8 {
        for (self.columns) |column| if (std.mem.eql(u8, column.db, db)) return column.api;
        return db;
    }

    pub fn hasVisiblePrimaryKey(self: Collection, object: ObjectType) bool {
        if (self.primary_key.len == 0) return false;
        for (self.primary_key) |column| {
            if (!object.fields.contains(column)) return false;
        }
        return true;
    }
};

/// A function the metadata exposes as a root field, as `tables` names tables.
pub const TrackedFunction = struct {
    name: []const u8,
    exposed_as: enum { query, mutation } = .query,
    /// The argument that receives the caller's session variables as JSON.
    session_argument: ?[]const u8 = null,
    /// Null when it keeps its own, so that metadata without them reads as before.
    root_fields: ?RootNames = null,

    /// Other names for its root fields, as v2's `custom_root_fields`.
    pub const RootNames = struct { function: ?[]const u8 = null, function_aggregate: ?[]const u8 = null };
};

/// A tracked function returning rows of a tracked table.
pub const Function = struct {
    db_schema: []const u8,
    db_name: []const u8,
    /// The collection of the returned rows: its columns, relationships and
    /// permissions apply to them.
    collection: []const u8,
    returns_set: bool,
    mutation: bool,
    arguments: []const Argument = &.{},
    session_argument: ?[]const u8 = null,
    /// A native query's SQL; its arguments are these, in order.
    template: ?[]const @import("ndc_ir").TemplatePart = null,
    root_fields: TrackedFunction.RootNames = .{},

    pub const Argument = struct {
        name: []const u8,
        /// An array argument keeps PostgreSQL's type name, such as `_int4`,
        /// as v2 does: clients send its text form or a list.
        scalar_type: []const u8,
        has_default: bool = false,
    };
};

/// A schema, once built, is treated as immutable and is expected to be owned
/// by an arena (built once per connection/session, torn down all at once via
/// `arena.deinit()`) rather than field-by-field — see `build` in introspect.zig.
/// This sidesteps fine-grained ownership tracking for a data structure whose
/// entire lifecycle is "build once, read many times, discard as a whole."
pub const SchemaModel = struct {
    /// Plans and commands are refused without a session pinned to a tenant.
    requires_tenant: bool = false,
    /// Set on a server placed for one tenant: it writes only while the database
    /// places that tenant there, at that epoch.
    fence: ?struct { scope: []const u8, tenant: []const u8, epoch: u64 } = null,
    /// Keyed by root field name.
    functions: std.StringArrayHashMapUnmanaged(Function) = .empty,
    scalar_types: std.StringHashMapUnmanaged(ScalarType) = .{},
    /// Scalars taken from enum tables, with their values. PostgreSQL stores them as text.
    enum_types: std.StringHashMapUnmanaged([]const []const u8) = .{},
    object_types: std.StringHashMapUnmanaged(ObjectType) = .{},
    collections: std.StringHashMapUnmanaged(Collection) = .{},
    /// Catalog identity to API collection name, populated by the schema compiler.
    catalog_collections: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8)) = .{},
    /// Root fields published under another name: generated name to published.
    root_names: std.StringHashMapUnmanaged([]const u8) = .{},
    /// Per-collection relationship maps: collection name -> (relationship name -> Relationship).
    /// Reuses ndc_ir.Relationship/RelationshipMap rather than inventing a parallel type,
    /// since a schema-derived relationship and a query's relationship reference are the
    /// same shape (target collection + join columns).
    relationships: std.StringHashMapUnmanaged(ndc_ir.RelationshipMap) = .{},

    /// Whether a root field or a computed field calls this function.
    pub fn usesFunction(self: *const SchemaModel, db_schema: []const u8, db_name: []const u8) bool {
        for (self.functions.values()) |function| {
            if (std.mem.eql(u8, function.db_schema, db_schema) and std.mem.eql(u8, function.db_name, db_name)) return true;
        }
        var collections = self.collections.valueIterator();
        while (collections.next()) |collection| for (collection.computed) |field| {
            if (std.mem.eql(u8, field.db_schema, db_schema) and std.mem.eql(u8, field.db_name, db_name)) return true;
        };
        return false;
    }

    /// This without the columns and relationships that GraphQL cannot call by their names.
    /// Rules may use those all the same.
    pub fn named(self: *const SchemaModel, arena: std.mem.Allocator) std.mem.Allocator.Error!SchemaModel {
        var out = self.*;
        out.object_types = .empty;
        var objects = self.object_types.iterator();
        while (objects.next()) |entry| {
            var object = entry.value_ptr.*;
            for (object.fields.keys()) |name| if (!isName(name)) {
                object.fields = .empty;
                for (entry.value_ptr.fields.keys(), entry.value_ptr.fields.values()) |kept, field|
                    if (isName(kept)) try object.fields.put(arena, kept, field);
                break;
            };
            try out.object_types.put(arena, entry.key_ptr.*, object);
        }
        out.relationships = .empty;
        var sources = self.relationships.iterator();
        while (sources.next()) |entry| {
            var map: ndc_ir.RelationshipMap = .empty;
            var relationships = entry.value_ptr.iterator();
            while (relationships.next()) |relationship|
                if (isName(relationship.key_ptr.*)) try map.put(arena, relationship.key_ptr.*, relationship.value_ptr.*);
            try out.relationships.put(arena, entry.key_ptr.*, map);
        }
        return out;
    }

    pub const FunctionRoot = struct { function: Function, aggregate: bool };

    /// The function a root field calls, if it calls one.
    pub fn functionRoot(self: *const SchemaModel, name: []const u8) ?FunctionRoot {
        for (self.functions.keys(), self.functions.values()) |own, function| {
            if (std.mem.eql(u8, name, function.root_fields.function orelse own)) return .{ .function = function, .aggregate = false };
            if (function.mutation or function.template != null) continue;
            const aggregate = if (function.root_fields.function_aggregate) |given|
                std.mem.eql(u8, name, given)
            else
                std.mem.startsWith(u8, name, own) and std.mem.eql(u8, name[own.len..], "_aggregate");
            if (aggregate) return .{ .function = function, .aggregate = true };
        }
        return null;
    }
};

/// Whether GraphQL can call something `name`: it keeps two leading underscores for itself.
pub fn isName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0]) or std.mem.startsWith(u8, name, "__")) return false;
    for (name) |byte| if (byte != '_' and !std.ascii.isAlphanumeric(byte)) return false;
    return true;
}

pub const by_pk_suffix = "_by_pk";
pub const aggregate_suffix = "_aggregate";
pub const stream_suffix = "_stream";

/// The collection an aggregate root reads. A table may itself be named `x_aggregate`.
pub fn aggregateCollection(schema: *const SchemaModel, root: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, root, aggregate_suffix) or schema.collections.contains(root)) return null;
    return root[0 .. root.len - aggregate_suffix.len];
}

/// Resolve a generated root only when an actual collection does not own the name.
pub fn primaryKeyCollection(schema: *const SchemaModel, root: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, root, by_pk_suffix) or schema.collections.contains(root))
        return null;
    const name = root[0 .. root.len - by_pk_suffix.len];
    const collection = schema.collections.get(name) orelse return null;
    const object = schema.object_types.get(collection.object_type) orelse return null;
    if (!collection.hasVisiblePrimaryKey(object)) return null;
    return name;
}

test "SchemaModel default-initializes to empty maps" {
    const s = SchemaModel{};
    try std.testing.expectEqual(@as(usize, 0), s.collections.count());
}
