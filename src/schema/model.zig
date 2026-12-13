const std = @import("std");
const ndc_ir = @import("ndc_ir");

/// Milestone 1 hardcodes the same operator set for every scalar type rather
/// than discovering per-type operators from pg_operator (see docs/roadmap.md).
pub const ScalarType = struct {
    name: []const u8,
    comparison_operators: []const ndc_ir.BinaryOperator,
    supports_is_null: bool = true,
};

pub fn isIntegerScalar(name: []const u8) bool {
    return std.mem.eql(u8, name, "Int") or std.mem.eql(u8, name, "bigint");
}

/// Every other scalar is a PostgreSQL enum, named for its type.
pub const builtin_scalars = [_][]const u8{ "Int", "Float", "String", "Boolean", "numeric", "bigint", "Timestamp", "uuid", "jsonb" };

pub fn isEnumScalar(name: []const u8) bool {
    for (builtin_scalars) |builtin| if (std.mem.eql(u8, name, builtin)) return false;
    return true;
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
    nullable: bool,
    /// True if Postgres supplies a value when one isn't given (a literal
    /// DEFAULT expression, or a serial/identity column) -- the column may
    /// still be explicitly supplied to `insert_<t>`, it's just optional (see
    /// docs/decisions/0010-mutation-procedure-naming.md).
    has_default: bool = false,
    /// True for `GENERATED ALWAYS AS (...) STORED` columns -- Postgres
    /// rejects writes to these outright, so `insert_<t>`/`update_<t>_by_pk`
    /// must exclude them entirely, not just mark them optional.
    is_generated: bool = false,

    pub const NumericKind = enum { integer, float, decimal };

    pub fn isExactDecimal(self: ObjectField) bool {
        return std.mem.eql(u8, self.scalar_type, "numeric");
    }

    pub fn incrementKind(self: ObjectField) ?NumericKind {
        return if (self.is_generated) null else self.numericKind();
    }

    fn numericKind(self: ObjectField) ?NumericKind {
        if (self.isExactDecimal()) return .decimal;
        if (isIntegerScalar(self.scalar_type)) return .integer;
        if (std.mem.eql(u8, self.scalar_type, "Float")) return .float;
        return null;
    }

    /// PostgreSQL widens integral sums and computes integral averages as numeric.
    pub fn aggregateResultScalar(self: ObjectField, function: ndc_ir.AggregateFunction) ?[]const u8 {
        const kind = self.numericKind();
        switch (function) {
            .min, .max => {
                if (kind != null or std.mem.eql(u8, self.scalar_type, "String") or
                    std.mem.eql(u8, self.scalar_type, "Timestamp")) return self.scalar_type;
                return null;
            },
            .sum, .avg, .stddev, .stddev_pop, .stddev_samp, .variance, .var_pop, .var_samp => return switch (kind orelse return null) {
                .decimal => "numeric",
                .float => "Float",
                .integer => if (function == .sum and std.mem.eql(u8, self.scalar_type, "Int"))
                    "bigint"
                else
                    "numeric",
            },
        }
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

pub const Collection = struct {
    db_schema: []const u8,
    db_table: []const u8,
    /// Key into SchemaModel.object_types. Always equal to the collection's own
    /// name in milestone 1 (no renaming) — kept as a separate field so a later
    /// milestone can introduce renaming without changing this type's shape.
    object_type: []const u8,
    primary_key: []const []const u8 = &.{},
    conflict_constraints: std.StringHashMapUnmanaged(void) = .{},
    /// Every column, and only for a table with a renamed one. Everything above
    /// SQL generation uses the API names.
    columns: []const ColumnName = &.{},
    /// No column can be written: nothing may insert, update or delete.
    read_only: bool = false,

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

/// A schema, once built, is treated as immutable and is expected to be owned
/// by an arena (built once per connection/session, torn down all at once via
/// `arena.deinit()`) rather than field-by-field — see `build` in introspect.zig.
/// This sidesteps fine-grained ownership tracking for a data structure whose
/// entire lifecycle is "build once, read many times, discard as a whole."
pub const SchemaModel = struct {
    /// Plans and commands are refused without a session pinned to a tenant.
    requires_tenant: bool = false,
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
};

pub const by_pk_suffix = "_by_pk";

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
