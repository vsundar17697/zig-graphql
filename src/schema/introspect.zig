const std = @import("std");
const log = std.log.scoped(.schema);
const ndc_ir = @import("ndc_ir");
const model = @import("model.zig");
const refusal = @import("refusal");
const because = @import("because.zig").because;
const Place = refusal.Place;
const Reasons = refusal.Reasons;
const isName = model.isName;

/// Raw catalog rows are shared by live introspection and saved snapshots.
pub const TableRow = struct {
    schema_name: []const u8,
    table_name: []const u8,
};

/// A spatial column of a table with many rows and no index to find what is near.
pub const UnindexedRow = struct { schema_name: []const u8, table_name: []const u8, column_name: []const u8 };

pub const ColumnRow = struct {
    schema_name: []const u8 = "public",
    table_name: []const u8,
    column_name: []const u8,
    /// Postgres type name as reported by information_schema.columns.data_type.
    pg_type: []const u8,
    /// Catalog spelling for diagnostics, including enum and array names.
    type_display: ?[]const u8 = null,
    nullable: bool,
    /// From information_schema.columns.column_default IS NOT NULL, OR'd with
    /// is_identity = 'YES' -- see model.ObjectField.has_default.
    has_default: bool = false,
    /// From information_schema.columns.is_generated = 'ALWAYS' -- see
    /// model.ObjectField.is_generated.
    is_generated: bool = false,
};

/// One column of one foreign key constraint -- a composite (multi-column) FK
/// is represented as several rows sharing `constraint_name`, distinguished by
/// `ordinal` (1-based position within the constraint). `constraint_name` is
/// grouped together with the source table identity.
pub const ForeignKeyRow = struct {
    schema_name: []const u8 = "public",
    constraint_name: []const u8,
    table_name: []const u8,
    column_name: []const u8,
    foreign_schema_name: []const u8 = "public",
    foreign_table_name: []const u8,
    foreign_column_name: []const u8,
    ordinal: u32 = 1,
};

pub const PrimaryKeyRow = struct {
    schema_name: []const u8 = "public",
    table_name: []const u8,
    column_name: []const u8,
};

pub const ConflictConstraintRow = struct {
    schema_name: []const u8 = "public",
    table_name: []const u8,
    name: []const u8,
};

/// A row of an enum table: one value its referring columns may take.
pub const EnumValueRow = struct {
    schema_name: []const u8 = "public",
    table_name: []const u8,
    value: []const u8,
};

/// What one enum table may hold.
pub const max_enum_values = 1000;

/// One argument of a function returning rows of a relation, or the function
/// itself when it takes none (`position` 0).
pub const FunctionRow = struct {
    schema_name: []const u8 = "public",
    function_name: []const u8,
    /// How many functions share this schema and name.
    overloads: u32 = 1,
    returns_set: bool = true,
    return_schema: []const u8 = "public",
    return_table: []const u8,
    is_volatile: bool = false,
    arguments: u32 = 0,
    defaults: u32 = 0,
    position: u32 = 0,
    argument_name: []const u8 = "",
    argument_type: []const u8 = "",
    /// The result's type, encoded as `argument_type` is, when it is not a row.
    return_type: []const u8 = "",
    /// Set for an argument that is a table's row.
    argument_table_schema: []const u8 = "",
    argument_table: []const u8 = "",
};

/// What a native query's column turned out to be; empty when it has none.
pub const NativeColumnRow = struct {
    query: []const u8,
    column: []const u8,
    pg_type: []const u8,
};

/// Asks the database for the types of the columns a native query returns,
/// without running it.
pub const NativeProbe = struct {
    query: []const u8,
    columns: []const []const u8,
    sql: []const u8,
};

pub const IntrospectionRows = struct {
    native_columns: []const NativeColumnRow = &.{},
    tables: []const TableRow,
    columns: []const ColumnRow,
    foreign_keys: []const ForeignKeyRow = &.{},
    primary_keys: []const PrimaryKeyRow = &.{},
    conflict_constraints: []const ConflictConstraintRow = &.{},
    enum_values: []const EnumValueRow = &.{},
    functions: []const FunctionRow = &.{},
    /// What the metadata's extensions name.
    callables: []const @import("extension.zig").CallableRow = &.{},
    /// Not kept in a snapshot: an index changes no answer, so it is no drift.
    unindexed: []const UnindexedRow = &.{},
};

pub const Error = error{ UnknownPgType, DuplicateRelationshipName, UnknownTrackedTable, DuplicateTrackedTable, DuplicateCollectionName, InvalidCollectionName, InvalidEnumTable, UnknownRenamedColumn, InvalidColumnName, DuplicateColumnName, UnknownTrackedFunction, InvalidFunctionName, OverloadedFunction, UnsupportedFunction, VolatileFunction, InvalidSessionArgument, UnknownComputedSource, InvalidLogicalModel, InvalidNativeQuery, NativeQueryColumnMismatch } || std.mem.Allocator.Error;

/// The scalar an enum column takes: its type's name, when that can be one.
fn enumScalarName(pg_type: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, pg_type, "enum:")) return null;
    const name = pg_type["enum:".len..];
    return if (isName(name) and model.isEnumScalar(name)) name else null;
}

/// PostgreSQL's spelling of the types whose scalar is named differently.
const PG_TYPE_NAMES = std.StaticStringMap([]const u8).initComptime(.{
    .{ "integer", "Int" },
    .{ "real", "Float" },
    .{ "double precision", "float8" },
    .{ "text", "String" },
    .{ "character varying", "String" },
    .{ "character", "bpchar" },
    .{ "boolean", "Boolean" },
    .{ "timestamp without time zone", "timestamp" },
    .{ "timestamp with time zone", "timestamptz" },
    .{ "time without time zone", "time" },
    .{ "time with time zone", "timetz" },
    .{ "bit varying", "varbit" },
});

fn pgTypeToScalarName(pg_type: []const u8) ?[]const u8 {
    if (PG_TYPE_NAMES.get(pg_type)) |name| return name;
    for (model.builtin_scalars) |name| if (std.mem.eql(u8, pg_type, name)) return name;
    return null;
}

/// The scalar a column of this type has, an extension's included.
pub fn scalarName(pg_type: []const u8) []const u8 {
    return pgTypeToScalarName(pg_type) orelse pg_type;
}

/// A type v2 reads and writes as GeoJSON, which text would not match, and this does not yet.
const geographic = std.StaticStringMap(void).initComptime(.{.{ "raster", {} }});

/// Any other type, as v2 publishes it: a scalar of its name, read as JSON and
/// written as its text.
fn opaqueScalar(allocator: std.mem.Allocator, schema: *model.SchemaModel, name: []const u8) Error!?[]const u8 {
    if (!isName(name) or geographic.has(name)) return null;
    try schema.scalar_types.put(allocator, name, .{ .name = name, .text_enum = true });
    return name;
}

/// A composite column, or one of a domain over a composite, as
/// `columns_query` reports it: its scalar's name, as v2 names it, and the type
/// a compared value is cast to.
fn rowType(allocator: std.mem.Allocator, pg_type: []const u8) Error!?struct { name: []const u8, cast: []const u8 } {
    const composite = std.mem.startsWith(u8, pg_type, "composite:");
    if (!composite and !std.mem.startsWith(u8, pg_type, "domain:")) return null;
    const qualified = pg_type[std.mem.indexOfScalar(u8, pg_type, ':').? + 1 ..];
    const dot = std.mem.lastIndexOfScalar(u8, qualified, '.') orelse return null;
    const bare = qualified[dot + 1 ..];
    var cast: std.ArrayListUnmanaged(u8) = .empty;
    for ([_][]const u8{ qualified[0..dot], bare }, 0..) |part, index| {
        try cast.appendSlice(allocator, if (index == 0) "\"" else ".\"");
        for (part) |byte| {
            if (byte == '"') try cast.append(allocator, '"');
            try cast.append(allocator, byte);
        }
        try cast.append(allocator, '"');
    }
    return .{ .name = if (composite) try std.mem.concat(allocator, u8, &.{ bare, "_scalar" }) else bare, .cast = cast.items };
}

/// Builds a SchemaModel from already-fetched introspection rows. `allocator` is
/// expected to be an arena allocator (or another allocator the caller is happy
/// to free wholesale) since SchemaModel does not provide fine-grained `deinit`
/// (see the doc comment on `model.SchemaModel`).
pub fn build(allocator: std.mem.Allocator, rows: IntrospectionRows) Error!model.SchemaModel {
    return buildTracked(allocator, rows, .{});
}

/// A relationship the metadata declares, which no derived one may take the name of.
pub const DeclaredRelationship = struct { collection: []const u8, name: []const u8 };

pub const Tracking = struct {
    /// Bare names address public tables. Use schema.table for other schemas.
    /// Null exposes the supplied catalog scope. Live discovery defaults to public.
    tables: ?[]const []const u8 = null,
    collection_names: std.json.ArrayHashMap([]const u8) = .{},
    /// Table (as `tables` names it) to database column to API name.
    column_names: std.json.ArrayHashMap(std.json.ArrayHashMap([]const u8)) = .{},
    /// Tracked tables whose rows name an enum's values, as `tables` names them.
    enum_tables: []const []const u8 = &.{},
    functions: []const model.TrackedFunction = &.{},
    computed_fields: []const model.TrackedComputedField = &.{},
    logical_models: []const model.LogicalModel = &.{},
    native_queries: []const model.NativeQuery = &.{},
    /// A foreign key whose short name a declaration holds takes its qualified name.
    declared_relationships: []const DeclaredRelationship = &.{},
    report_unsupported: ?*const fn (TableRow, ColumnRow) void = null,
    /// Told what is wrong with what is refused.
    reasons: Reasons = .none,

    fn refuse(self: *const Tracking, err: Error, list: []const u8, index: usize, name: []const u8) Error {
        const top: Place = .{};
        const listed = top.field(list);
        return self.reasons.refuse(err, &listed.item(index), "'{s}': {s}", .{ name, because(err) });
    }
};

pub fn collectionName(allocator: std.mem.Allocator, namespace: []const u8, table: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.eql(u8, namespace, "public") or std.mem.eql(u8, namespace, "pg_temp")) return table;
    return std.fmt.allocPrint(allocator, "{s}_{s}", .{ namespace, table });
}

pub fn matchesTracking(name: []const u8, table: TableRow) bool {
    const separator = std.mem.indexOfScalar(u8, name, '.') orelse
        return std.mem.eql(u8, table.schema_name, "public") and std.mem.eql(u8, name, table.table_name);
    return std.mem.eql(u8, name[0..separator], table.schema_name) and
        std.mem.eql(u8, name[separator + 1 ..], table.table_name);
}

pub fn findCollection(schema: *const model.SchemaModel, namespace: []const u8, table: []const u8) ?[]const u8 {
    const tables = schema.catalog_collections.getPtr(namespace) orelse return null;
    return tables.get(table);
}

fn renamedColumn(schema: *const model.SchemaModel, namespace: []const u8, table: []const u8, column: []const u8) []const u8 {
    const name = findCollection(schema, namespace, table) orelse return column;
    return schema.collections.get(name).?.apiColumn(column);
}

/// Records each renamed table's columns, so that the rest of the compiler and
/// SQL generation agree on what a column is called.
fn applyColumnNames(allocator: std.mem.Allocator, schema: *model.SchemaModel, rows: IntrospectionRows, tracking: Tracking) Error!void {
    for (tracking.column_names.map.keys(), tracking.column_names.map.values()) |entry, names| {
        const top: Place = .{};
        const all = top.field("column_names");
        const at = all.field(entry);
        const table = for (rows.tables) |table| {
            if (matchesTracking(entry, table)) break table;
        } else return tracking.reasons.refuse(Error.UnknownRenamedColumn, &at, "the database has no table '{s}'", .{entry});
        const name = findCollection(schema, table.schema_name, table.table_name) orelse
            return tracking.reasons.refuse(Error.UnknownRenamedColumn, &at, "table '{s}' is not tracked", .{entry});

        var columns: std.ArrayListUnmanaged(model.ColumnName) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var renamed: usize = 0;
        for (rows.columns) |column| {
            if (!std.mem.eql(u8, column.schema_name, table.schema_name) or !std.mem.eql(u8, column.table_name, table.table_name)) continue;
            const api = names.map.get(column.column_name) orelse column.column_name;
            if (names.map.contains(column.column_name)) {
                if (!isName(api)) return tracking.reasons.refuse(Error.InvalidColumnName, &at.field(column.column_name), "'{s}' is no GraphQL name", .{api});
                renamed += 1;
            }
            if ((try seen.getOrPut(allocator, api)).found_existing)
                return tracking.reasons.refuse(Error.DuplicateColumnName, &at, "'{s}' is the name of two columns", .{api});
            try columns.append(allocator, .{ .db = column.column_name, .api = api });
        }
        if (renamed != names.map.count()) for (names.map.keys()) |given| {
            for (columns.items) |column| {
                if (std.mem.eql(u8, column.db, given)) break;
            } else return tracking.reasons.refuse(Error.UnknownRenamedColumn, &at.field(given), "table '{s}' has no column '{s}'", .{ entry, given });
        };
        schema.collections.getPtr(name).?.columns = columns.items;
    }
}

fn isEnumValueName(value: []const u8) bool {
    for ([_][]const u8{ "true", "false", "null" }) |reserved| if (std.mem.eql(u8, value, reserved)) return false;
    return isName(value);
}

/// As v2: every column referencing the table's text key takes the enum
/// `<collection>_enum`, whose values are the keys. The table itself stays
/// queryable, with its key a String.
fn applyEnumTable(allocator: std.mem.Allocator, schema: *model.SchemaModel, rows: IntrospectionRows, entry: []const u8) Error!void {
    const table = for (rows.tables) |table| {
        if (matchesTracking(entry, table)) break table;
    } else return Error.InvalidEnumTable;
    const name = findCollection(schema, table.schema_name, table.table_name) orelse return Error.InvalidEnumTable;
    const collection = schema.collections.get(name).?;
    if (collection.primary_key.len != 1) return Error.InvalidEnumTable;
    const key = collection.primary_key[0];
    const key_field = schema.object_types.get(collection.object_type).?.fields.get(key) orelse return Error.InvalidEnumTable;
    if (!std.mem.eql(u8, key_field.scalar_type, "String")) return Error.InvalidEnumTable;

    var values: std.ArrayListUnmanaged([]const u8) = .empty;
    for (rows.enum_values) |row| {
        if (!std.mem.eql(u8, row.schema_name, table.schema_name) or !std.mem.eql(u8, row.table_name, table.table_name)) continue;
        if (!isEnumValueName(row.value) or values.items.len == max_enum_values) return Error.InvalidEnumTable;
        try values.append(allocator, row.value);
    }
    if (values.items.len == 0) return Error.InvalidEnumTable;

    const scalar = try std.fmt.allocPrint(allocator, "{s}_enum", .{name});
    if (schema.scalar_types.contains(scalar)) return Error.DuplicateCollectionName;
    try schema.scalar_types.put(allocator, scalar, .{ .name = scalar });
    try schema.enum_types.put(allocator, scalar, values.items);

    for (rows.foreign_keys) |reference| {
        if (!std.mem.eql(u8, reference.foreign_schema_name, table.schema_name) or
            !std.mem.eql(u8, reference.foreign_table_name, table.table_name) or
            !std.mem.eql(u8, renamedColumn(schema, table.schema_name, table.table_name, reference.foreign_column_name), key)) continue;
        // A column of a composite key is not an enum on its own.
        var width: usize = 0;
        for (rows.foreign_keys) |other| {
            if (std.mem.eql(u8, other.schema_name, reference.schema_name) and std.mem.eql(u8, other.table_name, reference.table_name) and
                std.mem.eql(u8, other.constraint_name, reference.constraint_name)) width += 1;
        }
        if (width != 1) continue;
        const source = findCollection(schema, reference.schema_name, reference.table_name) orelse continue;
        const object = schema.object_types.getPtr(schema.collections.get(source).?.object_type).?;
        const field = object.fields.getPtr(renamedColumn(schema, reference.schema_name, reference.table_name, reference.column_name)) orelse continue;
        field.scalar_type = scalar;
    }
}

/// The API type of a function's value or argument, as `functions_query`
/// encodes it. An array argument keeps PostgreSQL's name, as v2 types it.
fn functionScalar(allocator: std.mem.Allocator, schema: *model.SchemaModel, pg_type: []const u8) Error!?[]const u8 {
    const enumeration = enumScalarName(pg_type);
    if (enumeration) |scalar| try schema.scalar_types.put(allocator, scalar, .{ .name = scalar, .text_enum = true });
    return enumeration orelse pgTypeToScalarName(pg_type);
}

fn argumentScalar(allocator: std.mem.Allocator, schema: *model.SchemaModel, pg_type: []const u8) Error![]const u8 {
    if (std.mem.startsWith(u8, pg_type, "_") and isName(pg_type)) return pg_type;
    // An extension's type, such as `vector`, as a column of it is published.
    return try functionScalar(allocator, schema, pg_type) orelse try opaqueScalar(allocator, schema, pg_type) orelse Error.UnsupportedFunction;
}

fn applyComputedField(allocator: std.mem.Allocator, schema: *model.SchemaModel, rows: IntrospectionRows, tracked: model.TrackedComputedField) Error!void {
    const table = for (rows.tables) |table| {
        if (matchesTracking(tracked.source, table)) break table;
    } else return Error.UnknownComputedSource;
    const source = findCollection(schema, table.schema_name, table.table_name) orelse return Error.UnknownComputedSource;

    var matching: std.ArrayListUnmanaged(FunctionRow) = .empty;
    for (rows.functions) |row| {
        if (matchesTracking(tracked.function, .{ .schema_name = row.schema_name, .table_name = row.function_name })) try matching.append(allocator, row);
    }
    if (matching.items.len == 0) return Error.UnknownTrackedFunction;
    const first = matching.items[0];
    if (first.overloads != 1) return Error.OverloadedFunction;
    // A computed field is read by queries, which must not write.
    if (first.is_volatile) return Error.VolatileFunction;

    var computed: model.ComputedField = .{ .name = tracked.name, .db_schema = first.schema_name, .db_name = first.function_name };
    var arguments: std.ArrayListUnmanaged(model.Function.Argument) = .empty;
    var takes_row = false;
    for (matching.items) |row| {
        if (row.position == 1) {
            takes_row = std.mem.eql(u8, row.argument_table_schema, table.schema_name) and
                std.mem.eql(u8, row.argument_table, table.table_name);
            continue;
        }
        if (row.position == 0) continue;
        if (!isName(row.argument_name)) return Error.UnsupportedFunction;
        try arguments.append(allocator, .{
            .name = row.argument_name,
            .scalar_type = try argumentScalar(allocator, schema, row.argument_type),
            .has_default = row.position > row.arguments - row.defaults,
        });
    }
    if (!takes_row) return Error.UnsupportedFunction;
    computed.arguments = arguments.items;

    if (first.return_table.len != 0) {
        computed.rows = findCollection(schema, first.return_schema, first.return_table) orelse return Error.UnsupportedFunction;
    } else {
        if (first.returns_set) return Error.UnsupportedFunction;
        // As v2, only a single value of a base type, or rows.
        computed.scalar_type = try functionScalar(allocator, schema, first.return_type) orelse return Error.UnsupportedFunction;
    }

    const collection = schema.collections.getPtr(source).?;
    const object = schema.object_types.getPtr(collection.object_type).?;
    if (!isName(tracked.name) or object.fields.contains(tracked.name) or collection.computedField(tracked.name) != null)
        return Error.DuplicateColumnName;
    const all = try allocator.alloc(model.ComputedField, collection.computed.len + 1);
    @memcpy(all[0..collection.computed.len], collection.computed);
    all[collection.computed.len] = computed;
    collection.computed = all;
    if (computed.isColumn()) try object.fields.put(allocator, tracked.name, .{
        .scalar_type = computed.scalar_type,
        .nullable = true,
        .is_generated = true,
        .computed = true,
    });
}

/// The PostgreSQL name an argument or logical model field may declare.
fn declaredType(name: []const u8) ?[]const u8 {
    const aliases = [_]struct { []const u8, []const u8 }{
        .{ "int", "integer" },  .{ "int2", "smallint" },   .{ "int4", "integer" },
        .{ "int8", "bigint" },  .{ "float4", "real" },     .{ "float8", "double precision" },
        .{ "bool", "boolean" }, .{ "decimal", "numeric" }, .{ "varchar", "character varying" },
    };
    const spelled = for (aliases) |pair| {
        if (std.mem.eql(u8, pair[0], name)) break pair[1];
    } else name;
    return if (pgTypeToScalarName(spelled) != null) spelled else null;
}

/// Splits SQL at its `{{name}}` placeholders.
pub fn parseTemplate(allocator: std.mem.Allocator, declared: model.NativeQuery) Error![]const ndc_ir.TemplatePart {
    var parts: std.ArrayListUnmanaged(ndc_ir.TemplatePart) = .empty;
    var rest = declared.sql;
    while (std.mem.indexOf(u8, rest, "{{")) |open| {
        const length = std.mem.indexOf(u8, rest[open + 2 ..], "}}") orelse return Error.InvalidNativeQuery;
        const name = std.mem.trim(u8, rest[open + 2 ..][0..length], " ");
        const index = for (declared.arguments, 0..) |argument, position| {
            if (std.mem.eql(u8, argument.name, name)) break position;
        } else return Error.InvalidNativeQuery;
        const cast = declaredType(declared.arguments[index].type) orelse return Error.InvalidNativeQuery;
        try parts.append(allocator, .{ .text = rest[0..open], .argument = @intCast(index), .cast = cast });
        rest = rest[open + 2 + length + 2 ..];
    }
    try parts.append(allocator, .{ .text = rest });
    return parts.items;
}

pub fn nativeProbes(allocator: std.mem.Allocator, logical_models: []const model.LogicalModel, native_queries: []const model.NativeQuery) Error![]const NativeProbe {
    const probes = try allocator.alloc(NativeProbe, native_queries.len);
    for (native_queries, probes) |declared, *probe| {
        const shape = for (logical_models) |logical| {
            if (std.mem.eql(u8, logical.name, declared.returns)) break logical;
        } else return Error.InvalidNativeQuery;
        const columns = try allocator.alloc([]const u8, shape.fields.len);
        var sql: std.ArrayListUnmanaged(u8) = .empty;
        try sql.appendSlice(allocator, "SELECT ");
        for (shape.fields, columns, 0..) |field, *column, index| {
            // Checked here because it is written into the SQL below.
            if (!isName(field.name)) return Error.InvalidLogicalModel;
            column.* = field.name;
            if (index > 0) try sql.appendSlice(allocator, ", ");
            try sql.appendSlice(allocator, try std.fmt.allocPrint(allocator, "(SELECT CASE WHEN b.typtype = 'e' THEN 'enum:' || b.typname ELSE pg_catalog.format_type(b.oid, NULL) END FROM pg_catalog.pg_type t JOIN pg_catalog.pg_type b ON b.oid = coalesce(nullif(t.typbasetype, 0), t.oid) WHERE t.oid = pg_catalog.pg_typeof(x.\"{s}\"))", .{field.name}));
        }
        try sql.appendSlice(allocator, " FROM (SELECT 1) AS one LEFT JOIN LATERAL (SELECT * FROM (\n");
        for (try parseTemplate(allocator, declared)) |part| {
            try sql.appendSlice(allocator, part.text);
            if (part.argument != null)
                try sql.appendSlice(allocator, try std.fmt.allocPrint(allocator, "CAST(NULL AS {s})", .{part.cast}));
        }
        try sql.appendSlice(allocator, "\n) AS q LIMIT 0) AS x ON true");
        probe.* = .{ .query = declared.name, .columns = columns, .sql = sql.items };
    }
    return probes;
}

fn applyLogicalModel(allocator: std.mem.Allocator, schema: *model.SchemaModel, declared: model.LogicalModel) Error!void {
    if (!isName(declared.name) or declared.fields.len == 0) return Error.InvalidLogicalModel;
    if (schema.collections.contains(declared.name)) return Error.DuplicateCollectionName;
    var object: model.ObjectType = .{};
    for (declared.fields) |field| {
        const scalar = pgTypeToScalarName(declaredType(field.type) orelse return Error.InvalidLogicalModel).?;
        if (!isName(field.name) or object.fields.contains(field.name)) return Error.InvalidLogicalModel;
        try object.fields.put(allocator, field.name, .{ .scalar_type = scalar, .nullable = field.nullable });
    }
    try schema.collections.put(allocator, declared.name, .{
        .db_schema = "",
        .db_table = declared.name,
        .object_type = declared.name,
        .logical = true,
        .read_only = true,
    });
    try schema.object_types.put(allocator, declared.name, object);
}

fn applyNativeQuery(allocator: std.mem.Allocator, schema: *model.SchemaModel, rows: IntrospectionRows, declared: model.NativeQuery, logical_models: []const model.LogicalModel) Error!void {
    const shape = for (logical_models) |logical| {
        if (std.mem.eql(u8, logical.name, declared.returns)) break logical;
    } else return Error.InvalidNativeQuery;
    if (!isName(declared.name)) return Error.InvalidNativeQuery;
    if (schema.collections.contains(declared.name) or schema.functions.contains(declared.name) or schema.functionRoot(declared.name) != null) return Error.DuplicateCollectionName;

    // The database's columns must still be what the model declares.
    for (shape.fields) |field| {
        const expected = pgTypeToScalarName(declaredType(field.type).?).?;
        const found = for (rows.native_columns) |row| {
            if (std.mem.eql(u8, row.query, declared.name) and std.mem.eql(u8, row.column, field.name)) break row.pg_type;
        } else return Error.NativeQueryColumnMismatch;
        const actual = pgTypeToScalarName(found) orelse return Error.NativeQueryColumnMismatch;
        if (!std.mem.eql(u8, actual, expected)) return Error.NativeQueryColumnMismatch;
    }

    const arguments = try allocator.alloc(model.Function.Argument, declared.arguments.len);
    for (declared.arguments, arguments, 0..) |argument, *out, index| {
        for (declared.arguments[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, argument.name)) return Error.InvalidNativeQuery;
        }
        if (!isName(argument.name)) return Error.InvalidNativeQuery;
        const spelled = declaredType(argument.type) orelse return Error.InvalidNativeQuery;
        out.* = .{ .name = argument.name, .scalar_type = pgTypeToScalarName(spelled).?, .has_default = argument.nullable };
    }
    try schema.functions.put(allocator, declared.name, .{
        .db_schema = "",
        .db_name = declared.name,
        .collection = declared.returns,
        .returns_set = true,
        .mutation = false,
        .arguments = arguments,
        .session_argument = null,
        .template = try parseTemplate(allocator, declared),
    });
}

pub fn matchesFunction(name: []const u8, row: FunctionRow) bool {
    return matchesTracking(name, .{ .schema_name = row.schema_name, .table_name = row.function_name });
}

fn applyFunction(allocator: std.mem.Allocator, schema: *model.SchemaModel, rows: IntrospectionRows, tracked: model.TrackedFunction) Error!void {
    var matching: std.ArrayListUnmanaged(FunctionRow) = .empty;
    for (rows.functions) |row| if (matchesFunction(tracked.name, row)) try matching.append(allocator, row);
    if (matching.items.len == 0) return Error.UnknownTrackedFunction;
    const first = matching.items[0];
    if (first.overloads != 1) return Error.OverloadedFunction;
    if (first.return_table.len == 0) return Error.UnsupportedFunction;
    const collection = findCollection(schema, first.return_schema, first.return_table) orelse return Error.UnsupportedFunction;
    const mutation = tracked.exposed_as == .mutation;
    // A volatile function may write, which a query must not.
    if (first.is_volatile and !mutation) {
        log.warn("function {s} is volatile and cannot be exposed as a query", .{tracked.name});
        return Error.VolatileFunction;
    }

    var arguments: std.ArrayListUnmanaged(model.Function.Argument) = .empty;
    var session_found = false;
    for (matching.items) |row| {
        if (row.position == 0) continue;
        if (!isName(row.argument_name)) return Error.UnsupportedFunction;
        const scalar = try argumentScalar(allocator, schema, row.argument_type);
        if (tracked.session_argument) |wanted| if (std.mem.eql(u8, wanted, row.argument_name)) {
            if (!model.isJsonScalar(scalar)) return Error.InvalidSessionArgument;
            session_found = true;
            continue;
        };
        try arguments.append(allocator, .{
            .name = row.argument_name,
            .scalar_type = scalar,
            .has_default = row.position > row.arguments - row.defaults,
        });
    }
    if (tracked.session_argument != null and !session_found) return Error.InvalidSessionArgument;

    const name = try collectionName(allocator, first.schema_name, first.function_name);
    if (!isName(name)) return Error.InvalidFunctionName;
    if (schema.collections.contains(name) or schema.functions.contains(name) or schema.functionRoot(name) != null) return Error.DuplicateCollectionName;
    const given: model.TrackedFunction.RootNames = tracked.root_fields orelse .{};
    for ([_]?[]const u8{ given.function, given.function_aggregate }) |other| {
        const root = other orelse continue;
        if (!isName(root)) return Error.UnsupportedFunction;
        const table = model.aggregateCollection(schema, root) orelse model.primaryKeyCollection(schema, root) orelse root;
        if (schema.collections.contains(table) or schema.functionRoot(root) != null) return Error.DuplicateCollectionName;
    }
    if (given.function != null and given.function_aggregate != null and std.mem.eql(u8, given.function.?, given.function_aggregate.?)) return Error.DuplicateCollectionName;
    try schema.functions.put(allocator, name, .{
        .db_schema = first.schema_name,
        .db_name = first.function_name,
        .collection = collection,
        .returns_set = first.returns_set,
        .mutation = mutation,
        .arguments = arguments.items,
        .session_argument = tracked.session_argument,
        .root_fields = given,
    });
}

pub fn buildTracked(allocator: std.mem.Allocator, rows: IntrospectionRows, tracking: Tracking) Error!model.SchemaModel {
    var schema = model.SchemaModel{};

    for (model.builtin_scalars) |name| {
        try schema.scalar_types.put(allocator, name, .{ .name = name });
    }

    const top: Place = .{};
    const listed = top.field("tables");
    if (tracking.tables) |names| {
        for (names, 0..) |name, index| {
            for (names[0..index]) |previous| {
                if (std.mem.eql(u8, name, previous)) return tracking.reasons.refuse(Error.DuplicateTrackedTable, &listed.item(index), "table '{s}' is listed twice", .{name});
            }
        }
    }

    for (rows.tables) |table| {
        const entry = if (tracking.tables) |names| for (names, 0..) |entry, index| {
            if (matchesTracking(entry, table)) break index;
        } else continue else null;
        const given = if (entry) |index| tracking.collection_names.map.get(tracking.tables.?[index]) else null;
        const name = given orelse try collectionName(allocator, table.schema_name, table.table_name);
        if (!isName(name)) {
            if (entry) |index| return tracking.reasons.refuse(Error.InvalidCollectionName, &listed.item(index), "'{s}' is no GraphQL name: give the table one in `collection_names`", .{name});
            log.warn("table {s}.{s} is left out, for '{s}' is no GraphQL name. `collection_names` in the metadata can give it one", .{ table.schema_name, table.table_name, name });
            continue;
        }
        if (schema.collections.contains(name)) return tracking.reasons.refuse(Error.DuplicateCollectionName, &listed, "'{s}' is the name of two tables, {s}.{s} for one", .{ name, table.schema_name, table.table_name });
        try schema.collections.put(allocator, name, .{
            .db_schema = table.schema_name,
            .db_table = table.table_name,
            .object_type = name,
        });
        try schema.object_types.put(allocator, name, .{});
        const catalog = try schema.catalog_collections.getOrPut(allocator, table.schema_name);
        if (!catalog.found_existing) catalog.value_ptr.* = .{};
        try catalog.value_ptr.put(allocator, table.table_name, name);
    }

    if (tracking.tables) |names| {
        if (schema.collections.count() != names.len) for (names, 0..) |name, index| {
            for (rows.tables) |table| {
                if (matchesTracking(name, table)) break;
            } else return tracking.reasons.refuse(Error.UnknownTrackedTable, &listed.item(index), "the database has no table '{s}'", .{name});
        };
    }

    try applyColumnNames(allocator, &schema, rows, tracking);

    var unsupported: ?ColumnRow = null;
    for (rows.columns) |col| {
        const name = (findCollection(&schema, col.schema_name, col.table_name)) orelse continue;
        const object_type = schema.object_types.getPtr(name).?;
        const array = std.mem.endsWith(u8, col.pg_type, "[]");
        const element = if (array) col.pg_type[0 .. col.pg_type.len - 2] else col.pg_type;
        const enumeration = enumScalarName(element);
        if (enumeration) |scalar| try schema.scalar_types.put(allocator, scalar, .{ .name = scalar, .text_enum = true });
        const row = try rowType(allocator, element);
        const scalar_name = enumeration orelse pgTypeToScalarName(element) orelse
            try opaqueScalar(allocator, &schema, if (row) |found| found.name else element) orelse {
            if (tracking.report_unsupported) |report| {
                const collection = schema.collections.get(name).?;
                report(.{ .schema_name = collection.db_schema, .table_name = collection.db_table }, col);
            }
            if (unsupported == null) unsupported = col;
            continue;
        };
        try object_type.fields.put(allocator, schema.collections.get(name).?.apiColumn(col.column_name), .{
            .scalar_type = scalar_name,
            .cast = if (row) |found| found.cast else "",
            .array = array,
            .nullable = col.nullable,
            .has_default = col.has_default,
            .is_generated = col.is_generated,
        });
    }

    if (unsupported) |col| return tracking.reasons.refuse(Error.UnknownPgType, &listed, "column '{s}' of '{s}.{s}' has the type {s}, which has no name in GraphQL", .{ col.column_name, col.schema_name, col.table_name, col.type_display orelse col.pg_type });

    var relations = schema.collections.valueIterator();
    while (relations.next()) |collection| {
        const fields = schema.object_types.get(collection.object_type).?.fields.values();
        collection.read_only = fields.len > 0 and for (fields) |field| {
            if (!field.is_generated) break false;
        } else true;
    }

    if (rows.primary_keys.len > 0) {
        var pk_columns: std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]const u8)) = .{};
        for (rows.primary_keys) |pk| {
            const name = (findCollection(&schema, pk.schema_name, pk.table_name)) orelse continue;
            const gop = try pk_columns.getOrPut(allocator, name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(allocator, schema.collections.get(name).?.apiColumn(pk.column_name));
        }
        var pk_it = pk_columns.iterator();
        while (pk_it.next()) |entry| {
            if (schema.collections.getPtr(entry.key_ptr.*)) |collection| {
                collection.primary_key = try entry.value_ptr.toOwnedSlice(allocator);
            }
        }
    }

    for (rows.conflict_constraints) |constraint| {
        if (schema.collections.getPtr((findCollection(&schema, constraint.schema_name, constraint.table_name)) orelse continue)) |collection| {
            try collection.conflict_constraints.put(allocator, constraint.name, {});
        }
    }

    var exposed_keys: std.ArrayListUnmanaged(ForeignKeyRow) = .empty;
    defer exposed_keys.deinit(allocator);
    for (rows.foreign_keys) |key| {
        var exposed = key;
        exposed.table_name = (findCollection(&schema, key.schema_name, key.table_name)) orelse continue;
        exposed.foreign_table_name = (findCollection(&schema, key.foreign_schema_name, key.foreign_table_name)) orelse continue;
        exposed.column_name = renamedColumn(&schema, key.schema_name, key.table_name, key.column_name);
        exposed.foreign_column_name = renamedColumn(&schema, key.foreign_schema_name, key.foreign_table_name, key.foreign_column_name);
        try exposed_keys.append(allocator, exposed);
    }
    const grouped = try groupForeignKeys(allocator, exposed_keys.items);
    const pending = try buildPendingRelationships(allocator, grouped);
    try addRelationships(allocator, &schema, pending, &tracking);

    for (tracking.enum_tables, 0..) |entry, i| applyEnumTable(allocator, &schema, rows, entry) catch |err| return tracking.refuse(err, "enum_tables", i, entry);
    for (tracking.functions, 0..) |tracked, i| applyFunction(allocator, &schema, rows, tracked) catch |err| return tracking.refuse(err, "functions", i, tracked.name);
    for (tracking.computed_fields, 0..) |tracked, i| applyComputedField(allocator, &schema, rows, tracked) catch |err| return tracking.refuse(err, "computed_fields", i, tracked.name);
    for (tracking.logical_models, 0..) |declared, i| applyLogicalModel(allocator, &schema, declared) catch |err| return tracking.refuse(err, "logical_models", i, declared.name);
    for (tracking.native_queries, 0..) |declared, i| applyNativeQuery(allocator, &schema, rows, declared, tracking.logical_models) catch |err| return tracking.refuse(err, "native_queries", i, declared.name);
    try reportUnnamed(allocator, &schema);
    return schema;
}

/// Says what the database has that GraphQL cannot call by its name, a line for each table.
fn reportUnnamed(allocator: std.mem.Allocator, schema: *const model.SchemaModel) Error!void {
    var collections = schema.collections.valueIterator();
    while (collections.next()) |collection| {
        const columns = try unnamed(allocator, schema.object_types.get(collection.object_type).?.fields.keys());
        if (columns.len != 0) log.warn("columns of {s}.{s} are left out, for these are no GraphQL names: {s}. `column_names` in the metadata can give them others", .{ collection.db_schema, collection.db_table, columns });
        var constraints: std.ArrayListUnmanaged([]const u8) = .empty;
        var entries = collection.conflict_constraints.keyIterator();
        while (entries.next()) |name| try constraints.append(allocator, name.*);
        const kept = try unnamed(allocator, constraints.items);
        if (kept.len != 0) log.warn("constraints of {s}.{s} cannot be used in on_conflict, for these are no GraphQL names: {s}. They can be renamed in the database", .{ collection.db_schema, collection.db_table, kept });
    }
}

/// Those of `names` that GraphQL does not have, as a list to read.
fn unnamed(allocator: std.mem.Allocator, names: []const []const u8) Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (names) |name| if (!isName(name)) try out.print(allocator, "{s}'{s}'", .{ if (out.items.len == 0) "" else ", ", name });
    return out.items;
}

/// One column of one FK constraint, source/target column names paired up
/// (ordinal order already applied by `groupForeignKeys`).
const ColumnPair = struct { source: []const u8, target: []const u8 };

/// One fully-grouped multi-column-aware foreign key: every row sharing a
/// `constraint_name` collapsed into one entry with an ordered column list.
const GroupedForeignKey = struct {
    constraint_name: []const u8,
    table_name: []const u8,
    foreign_table_name: []const u8,
    columns: []const ColumnPair,
};

/// Groups `rows` (one row per FK column, see `ForeignKeyRow`'s doc comment)
/// by `constraint_name`, sorting each group's columns by `ordinal` -- this is
/// what makes a composite (multi-column) FK become one `Relationship` with a
/// multi-entry `column_mapping` instead of N single-column
/// relationships (see docs/decisions/0012-permanent-relationship-naming.md).
fn groupForeignKeys(allocator: std.mem.Allocator, rows: []const ForeignKeyRow) Error![]const GroupedForeignKey {
    const Entry = struct {
        table_name: []const u8,
        foreign_table_name: []const u8,
        rows: std.ArrayListUnmanaged(ForeignKeyRow) = .empty,
    };
    var by_constraint: std.StringArrayHashMapUnmanaged(Entry) = .{};

    for (rows) |row| {
        const identity = try std.fmt.allocPrint(allocator, "{s}\x00{s}", .{ row.table_name, row.constraint_name });
        const gop = try by_constraint.getOrPut(allocator, identity);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .table_name = row.table_name, .foreign_table_name = row.foreign_table_name };
        }
        try gop.value_ptr.rows.append(allocator, row);
    }

    const out = try allocator.alloc(GroupedForeignKey, by_constraint.count());
    for (by_constraint.values(), out) |*entry, *dst| {
        std.mem.sort(ForeignKeyRow, entry.rows.items, {}, struct {
            fn lessThan(_: void, a: ForeignKeyRow, b: ForeignKeyRow) bool {
                return a.ordinal < b.ordinal;
            }
        }.lessThan);

        const columns = try allocator.alloc(ColumnPair, entry.rows.items.len);
        for (entry.rows.items, columns) |row, *pair| pair.* = .{ .source = row.column_name, .target = row.foreign_column_name };

        dst.* = .{ .constraint_name = entry.rows.items[0].constraint_name, .table_name = entry.table_name, .foreign_table_name = entry.foreign_table_name, .columns = columns };
    }
    return out;
}

fn joinColumnNames(allocator: std.mem.Allocator, columns: []const ColumnPair, comptime side: enum { source, target }) Error![]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    for (columns, 0..) |c, i| {
        if (i > 0) try buf.append(allocator, '_');
        try buf.appendSlice(allocator, if (side == .source) c.source else c.target);
    }
    return buf.toOwnedSlice(allocator);
}

/// Strips one trailing `_id` (the overwhelmingly common FK-column
/// convention), e.g. `artist_id` -> `artist`. Columns without that suffix
/// (e.g. self-referential `reports_to`) are used verbatim.
fn stripTrailingId(name: []const u8) []const u8 {
    const suffix = "_id";
    if (name.len > suffix.len and std.mem.endsWith(u8, name, suffix)) {
        return name[0 .. name.len - suffix.len];
    }
    return name;
}

/// A relationship candidate before naming collisions are resolved --
/// `qualified_name` is the fully-qualified fallback to try if `preferred_name`
/// collides; `null` means there is no further fallback (the reverse
/// direction's name is already maximally qualified) and a collision there is
/// an immediate hard error.
const PendingRelationship = struct {
    from_collection: []const u8,
    preferred_name: []const u8,
    qualified_name: ?[]const u8,
    relationship: ndc_ir.Relationship,
};

/// See docs/decisions/0012-permanent-relationship-naming.md for the full
/// rationale. Forward (object, child->parent): the FK source column with one
/// trailing `_id` stripped, or the qualified `<target>_by_<columns>` form on
/// collision. Reverse (array, parent->children): *always* qualified,
/// `<child>_by_<columns>` -- deliberately never the shorter form, since a
/// conditional name would silently rename an already-shipped GraphQL field
/// the moment an unrelated migration adds a second FK to the same target.
///
/// Self-referential FK special case: when `table_name == foreign_table_name`,
/// forward's qualified fallback (`<target>_by_<cols>`) and reverse's name
/// (`<child>_by_<cols>`) are the exact same formula applied to the exact same
/// table, so they'd collide with each other whenever forward actually needs
/// to fall back (which is *always* true for a non-`_id`-suffixed self-FK
/// column, since the preferred name then equals the column's own name and
/// necessarily collides with that column). Forward's fallback uses the
/// constraint name instead in that one case -- globally unique by
/// construction, and it's the only scenario where the two formulas can ever
/// coincide (any non-self-referential FK has `table_name != foreign_table_name`,
/// which alone keeps the two formulas textually distinct).
fn buildPendingRelationships(allocator: std.mem.Allocator, grouped: []const GroupedForeignKey) Error![]const PendingRelationship {
    var pending: std.ArrayListUnmanaged(PendingRelationship) = .empty;

    for (grouped) |g| {
        var forward_mapping: ndc_ir.RelationshipColumnMapping = .{};
        var reverse_mapping: ndc_ir.RelationshipColumnMapping = .{};
        for (g.columns) |c| {
            try forward_mapping.put(allocator, c.source, c.target);
            try reverse_mapping.put(allocator, c.target, c.source);
        }

        const joined_source = try joinColumnNames(allocator, g.columns, .source);
        const is_self_referential = std.mem.eql(u8, g.table_name, g.foreign_table_name);
        const qualified_forward = if (is_self_referential)
            g.constraint_name
        else
            try std.fmt.allocPrint(allocator, "{s}_by_{s}", .{ g.foreign_table_name, joined_source });
        const preferred_forward = if (g.columns.len == 1) stripTrailingId(g.columns[0].source) else qualified_forward;

        try pending.append(allocator, .{
            .from_collection = g.table_name,
            .preferred_name = preferred_forward,
            .qualified_name = qualified_forward,
            .relationship = .{ .target_collection = g.foreign_table_name, .relationship_type = .object, .column_mapping = forward_mapping },
        });

        const reverse_name = try std.fmt.allocPrint(allocator, "{s}_by_{s}", .{ g.table_name, joined_source });
        try pending.append(allocator, .{
            .from_collection = g.foreign_table_name,
            .preferred_name = reverse_name,
            .qualified_name = null,
            .relationship = .{ .target_collection = g.table_name, .relationship_type = .array, .column_mapping = reverse_mapping },
        });
    }

    return pending.toOwnedSlice(allocator);
}

/// Resolves naming collisions and inserts every relationship into `schema`.
/// A `preferred_name` collision (with a column of the owning object type, or
/// with another relationship wanting it on the same collection) falls back to `qualified_name` if one exists; a collision there, or
/// a `preferred_name` collision with no fallback available (the reverse
/// direction), is a hard `Error.DuplicateRelationshipName` -- silently
/// overwriting or dropping a relationship would be worse than refusing to
/// introspect.
fn addRelationships(allocator: std.mem.Allocator, schema: *model.SchemaModel, pending: []const PendingRelationship, tracking: *const Tracking) Error!void {
    var by_collection: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(*const PendingRelationship)) = .{};
    for (pending) |*p| {
        const gop = try by_collection.getOrPut(allocator, p.from_collection);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(allocator, p);
    }

    var it = by_collection.iterator();
    while (it.next()) |entry| {
        const collection_name = entry.key_ptr.*;
        const object_type = schema.object_types.get(collection_name);
        var chosen_names: std.StringHashMapUnmanaged(void) = .{};
        // A short name two keys want goes to neither: handing it to whichever
        // sorts first would let a new constraint repoint an existing grant.
        var wanted: std.StringHashMapUnmanaged(u32) = .{};
        for (entry.value_ptr.items) |p| {
            const count = try wanted.getOrPutValue(allocator, p.preferred_name, 0);
            count.value_ptr.* += 1;
        }

        for (entry.value_ptr.items) |p| {
            var name = p.preferred_name;
            if ((object_type != null and object_type.?.fields.contains(name)) or wanted.get(name).? > 1 or
                declaredHere(tracking.declared_relationships, collection_name, name))
            {
                name = p.qualified_name orelse return named(tracking, collection_name, name);
            }
            if ((object_type != null and object_type.?.fields.contains(name)) or chosen_names.contains(name))
                return named(tracking, collection_name, name);

            try chosen_names.put(allocator, name, {});

            const gop = try schema.relationships.getOrPut(allocator, collection_name);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            try gop.value_ptr.put(allocator, name, p.relationship);
        }
    }
}

fn named(tracking: *const Tracking, collection: []const u8, name: []const u8) Error {
    const top: Place = .{};
    return tracking.reasons.refuse(Error.DuplicateRelationshipName, &top.field("relationships"), "'{s}' has a relationship '{s}' by a foreign key, and that name is taken", .{ collection, name });
}

fn declaredHere(declared: []const DeclaredRelationship, collection: []const u8, name: []const u8) bool {
    for (declared) |item| if (std.mem.eql(u8, item.collection, collection) and std.mem.eql(u8, item.name, name)) return true;
    return false;
}

test "build populates the fixed scalar type registry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const schema = try build(arena.allocator(), .{ .tables = &.{}, .columns = &.{} });

    try std.testing.expectEqual(model.builtin_scalars.len, schema.scalar_types.count());
    try std.testing.expect(schema.scalar_types.contains("Int"));
    try std.testing.expect(schema.scalar_types.contains("timestamptz"));
}

test "columns take v2's scalar names, and arrays their element's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const columns = [_]struct { []const u8, []const u8, bool }{
        .{ "integer", "Int", false },
        .{ "smallint", "smallint", false },
        .{ "double precision", "float8", false },
        .{ "character", "bpchar", false },
        .{ "timestamp with time zone", "timestamptz", false },
        .{ "citext", "citext", false },
        .{ "uuid[]", "uuid", true },
        .{ "character varying[]", "String", true },
        .{ "enum:mood[]", "mood", true },
    };
    var rows: [columns.len]ColumnRow = undefined;
    for (columns, &rows, 0..) |column, *row, i| row.* = .{
        .schema_name = "public",
        .table_name = "t",
        .column_name = try std.fmt.allocPrint(arena.allocator(), "c{d}", .{i}),
        .pg_type = column[0],
        .nullable = true,
    };
    const schema = try build(arena.allocator(), .{ .tables = &.{.{ .schema_name = "public", .table_name = "t" }}, .columns = &rows });
    const fields = schema.object_types.get("t").?.fields;
    for (columns, fields.values()) |column, field| {
        try std.testing.expectEqualStrings(column[1], field.scalar_type);
        try std.testing.expectEqual(column[2], field.array);
    }
}

test "build maps tables and columns into collections and object types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const schema = try build(arena.allocator(), .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "artist" },
            .{ .schema_name = "public", .table_name = "album" },
        },
        .columns = &.{
            .{ .table_name = "artist", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "artist", .column_name = "name", .pg_type = "text", .nullable = false },
            .{ .table_name = "album", .column_name = "album_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "album", .column_name = "title", .pg_type = "text", .nullable = false },
            .{ .table_name = "album", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
        },
        .primary_keys = &.{
            .{ .table_name = "artist", .column_name = "artist_id" },
            .{ .table_name = "album", .column_name = "album_id" },
        },
    });

    try std.testing.expectEqual(@as(usize, 2), schema.collections.count());

    const album_collection = schema.collections.get("album").?;
    try std.testing.expectEqualStrings("album", album_collection.object_type);
    try std.testing.expectEqualStrings("album_id", album_collection.primary_key[0]);

    const album_object_type = schema.object_types.get("album").?;
    try std.testing.expectEqual(@as(usize, 3), album_object_type.fields.count());
    // ObjectType.fields preserves column order.
    try std.testing.expectEqualStrings("album_id", album_object_type.fields.keys()[0]);

    const title_field = album_object_type.fields.get("title").?;
    try std.testing.expectEqualStrings("String", title_field.scalar_type);
}

test "build derives both an object relationship and its reverse array relationship from one foreign key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const schema = try build(arena.allocator(), .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "artist" },
            .{ .schema_name = "public", .table_name = "album" },
        },
        .columns = &.{
            .{ .table_name = "artist", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "album", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
        },
        .foreign_keys = &.{
            .{ .constraint_name = "album_artist_id_fkey", .table_name = "album", .column_name = "artist_id", .foreign_table_name = "artist", .foreign_column_name = "artist_id" },
        },
    });

    // Forward: album -> artist, object, named "artist" (the "_id" suffix stripped from the FK column).
    const album_relationships = schema.relationships.get("album").?;
    const forward = album_relationships.get("artist").?;
    try std.testing.expectEqualStrings("artist", forward.target_collection);
    try std.testing.expectEqual(ndc_ir.RelationshipType.object, forward.relationship_type);
    try std.testing.expectEqualStrings("artist_id", forward.column_mapping.get("artist_id").?);

    // Reverse: artist -> album, array, always qualified as "<child>_by_<column>"
    // (see docs/decisions/0012-permanent-relationship-naming.md), with inverted column mapping.
    const artist_relationships = schema.relationships.get("artist").?;
    const reverse = artist_relationships.get("album_by_artist_id").?;
    try std.testing.expectEqualStrings("album", reverse.target_collection);
    try std.testing.expectEqual(ndc_ir.RelationshipType.array, reverse.relationship_type);
    try std.testing.expectEqualStrings("artist_id", reverse.column_mapping.get("artist_id").?);
}

test "build carries has_default and is_generated through to ObjectField" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const schema = try build(arena.allocator(), .{
        .tables = &.{.{ .schema_name = "public", .table_name = "album" }},
        .columns = &.{
            .{ .table_name = "album", .column_name = "album_id", .pg_type = "integer", .nullable = false, .has_default = true },
            .{ .table_name = "album", .column_name = "title", .pg_type = "text", .nullable = false },
            .{ .table_name = "album", .column_name = "search_text", .pg_type = "text", .nullable = true, .is_generated = true },
        },
    });

    const album_object_type = schema.object_types.get("album").?;
    try std.testing.expect(album_object_type.fields.get("album_id").?.has_default);
    try std.testing.expect(!album_object_type.fields.get("title").?.has_default);
    try std.testing.expect(album_object_type.fields.get("search_text").?.is_generated);
    try std.testing.expect(!album_object_type.fields.get("title").?.is_generated);
}

test "two foreign keys from the same table to the same target resolve to distinct names, no collision" {
    // The exact scenario ADR 0006's stopgap hard-errored on. The permanent
    // scheme (docs/decisions/0012-permanent-relationship-naming.md) resolves
    // it cleanly, and neither direction even needs its collision fallback
    // here: forward names come from each FK's own *source column*
    // ("artist_id" -> "artist", "composer_id" -> "composer" -- distinct
    // because the columns are), and reverse names are always qualified by
    // column ("album_by_artist_id"/"album_by_composer_id" -- distinct for
    // the same reason). See the separate "falls back to the qualified form"
    // test below for a case that actually exercises the fallback.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema = try build(allocator, .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "artist" },
            .{ .schema_name = "public", .table_name = "album" },
        },
        .columns = &.{
            .{ .table_name = "artist", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "album", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "album", .column_name = "composer_id", .pg_type = "integer", .nullable = true },
        },
        .foreign_keys = &.{
            .{ .constraint_name = "album_artist_id_fkey", .table_name = "album", .column_name = "artist_id", .foreign_table_name = "artist", .foreign_column_name = "artist_id" },
            .{ .constraint_name = "album_composer_id_fkey", .table_name = "album", .column_name = "composer_id", .foreign_table_name = "artist", .foreign_column_name = "artist_id" },
        },
    });

    const album_relationships = schema.relationships.get("album").?;
    try std.testing.expectEqualStrings("artist_id", album_relationships.get("artist").?.column_mapping.get("artist_id").?);
    try std.testing.expectEqualStrings("artist_id", album_relationships.get("composer").?.column_mapping.get("composer_id").?);

    const artist_relationships = schema.relationships.get("artist").?;
    try std.testing.expect(artist_relationships.contains("album_by_artist_id"));
    try std.testing.expect(artist_relationships.contains("album_by_composer_id"));
}

test "a self-referential foreign key resolves forward and reverse to distinct names" {
    // Forward's "preferred" name (no "_id" suffix to strip off "reports_to")
    // is identical to the FK column's own literal name, which always exists
    // as a column on that object type -- so it always collides and falls
    // back. The fallback can't be the usual "<target>_by_<cols>" qualified
    // form here, since target == source (self-referential) makes that
    // formula collide with reverse's own name; the constraint name
    // disambiguates instead (see docs/decisions/0012, buildPendingRelationships's
    // self-referential special case).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema = try build(allocator, .{
        .tables = &.{.{ .schema_name = "public", .table_name = "employee" }},
        .columns = &.{
            .{ .table_name = "employee", .column_name = "employee_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "employee", .column_name = "reports_to", .pg_type = "integer", .nullable = true },
        },
        .foreign_keys = &.{
            .{ .constraint_name = "employee_reports_to_fkey", .table_name = "employee", .column_name = "reports_to", .foreign_table_name = "employee", .foreign_column_name = "employee_id" },
        },
    });

    const employee_relationships = schema.relationships.get("employee").?;
    try std.testing.expect(!employee_relationships.contains("reports_to")); // claimed by the column

    const forward = employee_relationships.get("employee_reports_to_fkey").?;
    try std.testing.expectEqual(ndc_ir.RelationshipType.object, forward.relationship_type);

    const reverse = employee_relationships.get("employee_by_reports_to").?;
    try std.testing.expectEqual(ndc_ir.RelationshipType.array, reverse.relationship_type);
}

test "a composite (multi-column) foreign key becomes one relationship, not one per column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema = try build(allocator, .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "publisher" },
            .{ .schema_name = "public", .table_name = "book" },
        },
        .columns = &.{
            .{ .table_name = "publisher", .column_name = "region", .pg_type = "text", .nullable = false },
            .{ .table_name = "publisher", .column_name = "code", .pg_type = "text", .nullable = false },
            .{ .table_name = "book", .column_name = "publisher_region", .pg_type = "text", .nullable = false },
            .{ .table_name = "book", .column_name = "publisher_code", .pg_type = "text", .nullable = false },
        },
        .foreign_keys = &.{
            .{ .constraint_name = "book_publisher_fkey", .table_name = "book", .column_name = "publisher_region", .foreign_table_name = "publisher", .foreign_column_name = "region", .ordinal = 1 },
            .{ .constraint_name = "book_publisher_fkey", .table_name = "book", .column_name = "publisher_code", .foreign_table_name = "publisher", .foreign_column_name = "code", .ordinal = 2 },
        },
    });

    // Forward: named "publisher_by_<cols>" since a >1-column FK has no single
    // column to strip "_id" from -- always the qualified form.
    const book_relationships = schema.relationships.get("book").?;
    const forward = book_relationships.get("publisher_by_publisher_region_publisher_code").?;
    try std.testing.expectEqual(@as(usize, 2), forward.column_mapping.count());
    try std.testing.expectEqualStrings("region", forward.column_mapping.get("publisher_region").?);
    try std.testing.expectEqualStrings("code", forward.column_mapping.get("publisher_code").?);

    const publisher_relationships = schema.relationships.get("publisher").?;
    const reverse = publisher_relationships.get("book_by_publisher_region_publisher_code").?;
    try std.testing.expectEqual(@as(usize, 2), reverse.column_mapping.count());
    try std.testing.expectEqualStrings("publisher_region", reverse.column_mapping.get("region").?);
}

test "a relationship name colliding with a column name falls back to the qualified form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const schema = try build(allocator, .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "artist" },
            .{ .schema_name = "public", .table_name = "album" },
        },
        .columns = &.{
            .{ .table_name = "artist", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "album", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
            // A denormalized text column that happens to share the preferred relationship name.
            .{ .table_name = "album", .column_name = "artist", .pg_type = "text", .nullable = true },
        },
        .foreign_keys = &.{
            .{ .constraint_name = "album_artist_id_fkey", .table_name = "album", .column_name = "artist_id", .foreign_table_name = "artist", .foreign_column_name = "artist_id" },
        },
    });

    const album_relationships = schema.relationships.get("album").?;
    try std.testing.expect(!album_relationships.contains("artist")); // claimed by the column
    try std.testing.expect(album_relationships.contains("artist_by_artist_id"));
}

test "a declared relationship holds its name, and the foreign key's takes the qualified form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const rows: IntrospectionRows = .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "artist" },
            .{ .schema_name = "public", .table_name = "album" },
        },
        .columns = &.{
            .{ .table_name = "artist", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "album", .column_name = "artist_id", .pg_type = "integer", .nullable = false },
        },
        .foreign_keys = &.{
            .{ .constraint_name = "album_artist_id_fkey", .table_name = "album", .column_name = "artist_id", .foreign_table_name = "artist", .foreign_column_name = "artist_id" },
        },
    };
    const open = try buildTracked(allocator, rows, .{});
    try std.testing.expect(open.relationships.get("album").?.contains("artist"));

    const held = try buildTracked(allocator, rows, .{ .declared_relationships = &.{.{ .collection = "album", .name = "artist" }} });
    const album = held.relationships.get("album").?;
    try std.testing.expect(!album.contains("artist"));
    try std.testing.expect(album.contains("artist_by_artist_id"));
    // Only the declaring collection loses the short name.
    const elsewhere = try buildTracked(allocator, rows, .{ .declared_relationships = &.{.{ .collection = "artist", .name = "artist" }} });
    try std.testing.expect(elsewhere.relationships.get("album").?.contains("artist"));
}

test "build rejects an unrecognized Postgres type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = build(arena.allocator(), .{
        .tables = &.{.{ .schema_name = "public", .table_name = "widget" }},
        .columns = &.{
            .{ .table_name = "widget", .column_name = "payload", .pg_type = "raster", .nullable = true },
        },
    });

    try std.testing.expectError(Error.UnknownPgType, result);
}

test "unsupported columns only fail discovery when their table is tracked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows: IntrospectionRows = .{
        .tables = &.{
            .{ .schema_name = "public", .table_name = "course" },
            .{ .schema_name = "public", .table_name = "search_index" },
        },
        .columns = &.{
            .{ .table_name = "course", .column_name = "code", .pg_type = "text", .nullable = false },
            .{ .table_name = "search_index", .column_name = "document", .pg_type = "raster", .nullable = false },
        },
    };
    const tracked = try buildTracked(arena.allocator(), rows, .{ .tables = &.{"course"} });
    try std.testing.expect(tracked.object_types.get("course").?.fields.contains("code"));
    try std.testing.expect(!tracked.collections.contains("search_index"));
    try std.testing.expectError(error.UnknownPgType, buildTracked(arena.allocator(), rows, .{ .tables = &.{"search_index"} }));
}

test "a tracked function must be one a caller can use safely" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = [_]TableRow{.{ .schema_name = "public", .table_name = "item" }};
    const columns = [_]ColumnRow{.{ .table_name = "item", .column_name = "id", .pg_type = "integer", .nullable = false }};
    const functions = [_]FunctionRow{
        .{ .function_name = "writes", .return_table = "item", .is_volatile = true },
        .{ .function_name = "twice", .return_table = "item", .overloads = 2 },
        .{ .function_name = "elsewhere", .return_table = "hidden" },
        .{ .function_name = "unnamed", .return_table = "item", .arguments = 1, .position = 1, .argument_type = "integer" },
        .{ .function_name = "find", .return_table = "item", .arguments = 2, .defaults = 1, .position = 1, .argument_name = "who", .argument_type = "json" },
        .{ .function_name = "find", .return_table = "item", .arguments = 2, .defaults = 1, .position = 2, .argument_name = "ids", .argument_type = "_int4" },
    };
    const rows: IntrospectionRows = .{ .tables = &tables, .columns = &columns, .functions = &functions };
    const cases = [_]struct { model.TrackedFunction, Error }{
        .{ .{ .name = "missing" }, Error.UnknownTrackedFunction },
        .{ .{ .name = "writes" }, Error.VolatileFunction },
        .{ .{ .name = "twice" }, Error.OverloadedFunction },
        .{ .{ .name = "elsewhere" }, Error.UnsupportedFunction },
        .{ .{ .name = "unnamed" }, Error.UnsupportedFunction },
        .{ .{ .name = "find", .session_argument = "ids" }, Error.InvalidSessionArgument },
        .{ .{ .name = "find", .session_argument = "absent" }, Error.InvalidSessionArgument },
    };
    for (cases) |case| {
        try std.testing.expectError(case[1], buildTracked(a, rows, .{ .functions = &.{case[0]} }));
    }

    // A name of its own may not be another root's.
    for ([_]model.TrackedFunction.RootNames{
        .{ .function = "item" },
        .{ .function_aggregate = "item_aggregate" },
        .{ .function = "writes" },
        .{ .function = "same", .function_aggregate = "same" },
    }) |names| {
        try std.testing.expectError(Error.DuplicateCollectionName, buildTracked(a, rows, .{ .functions = &.{
            .{ .name = "writes", .exposed_as = .mutation }, .{ .name = "find", .root_fields = names },
        } }));
    }

    const schema = try buildTracked(a, rows, .{ .functions = &.{
        .{ .name = "writes", .exposed_as = .mutation },
        .{ .name = "find", .session_argument = "who" },
    } });
    try std.testing.expect(schema.functions.get("writes").?.mutation);
    const find = schema.functions.get("find").?;
    try std.testing.expectEqual(@as(usize, 1), find.arguments.len);
    try std.testing.expectEqualStrings("_int4", find.arguments[0].scalar_type);
    try std.testing.expect(find.arguments[0].has_default);
}

test "a computed field must read one row of its table and only that" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = [_]TableRow{.{ .schema_name = "public", .table_name = "item" }};
    const columns = [_]ColumnRow{.{ .table_name = "item", .column_name = "id", .pg_type = "integer", .nullable = false }};
    const row: FunctionRow = .{ .function_name = "label", .return_table = "", .return_type = "text", .returns_set = false, .arguments = 1, .position = 1, .argument_table_schema = "public", .argument_table = "item" };
    var volatile_row = row;
    volatile_row.function_name = "writes";
    volatile_row.is_volatile = true;
    var other = row;
    other.function_name = "other";
    other.argument_table = "elsewhere";
    var list = row;
    list.function_name = "list";
    list.return_type = "_text";
    const rows: IntrospectionRows = .{ .tables = &tables, .columns = &columns, .functions = &.{ row, volatile_row, other, list } };
    const cases = [_]struct { model.TrackedComputedField, Error }{
        .{ .{ .source = "missing", .name = "x", .function = "label" }, Error.UnknownComputedSource },
        .{ .{ .source = "item", .name = "x", .function = "missing" }, Error.UnknownTrackedFunction },
        .{ .{ .source = "item", .name = "x", .function = "writes" }, Error.VolatileFunction },
        .{ .{ .source = "item", .name = "x", .function = "other" }, Error.UnsupportedFunction },
        .{ .{ .source = "item", .name = "x", .function = "list" }, Error.UnsupportedFunction },
        .{ .{ .source = "item", .name = "id", .function = "label" }, Error.DuplicateColumnName },
    };
    for (cases) |case| {
        try std.testing.expectError(case[1], buildTracked(a, rows, .{ .computed_fields = &.{case[0]} }));
    }
    const schema = try buildTracked(a, rows, .{ .computed_fields = &.{.{ .source = "item", .name = "title", .function = "label" }} });
    const field = schema.object_types.get("item").?.fields.get("title").?;
    try std.testing.expect(field.computed and field.is_generated);
}

test "a native query must bind its placeholders and match its logical model" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shapes = [_]model.LogicalModel{.{ .name = "hit", .fields = &.{.{ .name = "id", .type = "int4" }} }};
    const query: model.NativeQuery = .{ .name = "find", .returns = "hit", .sql = "SELECT {{ q }}::int AS id, {{q}}", .arguments = &.{.{ .name = "q", .type = "int" }} };
    const tracking: Tracking = .{ .logical_models = &shapes, .native_queries = &.{query} };
    var rows: IntrospectionRows = .{ .tables = &.{}, .columns = &.{}, .native_columns = &.{.{ .query = "find", .column = "id", .pg_type = "integer" }} };

    const schema = try buildTracked(a, rows, tracking);
    const template = schema.functions.get("find").?.template.?;
    try std.testing.expectEqual(@as(usize, 3), template.len);
    try std.testing.expectEqualStrings("integer", template[1].cast);
    const probes = try nativeProbes(a, &shapes, &.{query});
    try std.testing.expect(std.mem.indexOf(u8, probes[0].sql, "CAST(NULL AS integer)::int") != null);

    // The column changed type, or is gone.
    rows.native_columns = &.{.{ .query = "find", .column = "id", .pg_type = "text" }};
    try std.testing.expectError(Error.NativeQueryColumnMismatch, buildTracked(a, rows, tracking));
    rows.native_columns = &.{};
    try std.testing.expectError(Error.NativeQueryColumnMismatch, buildTracked(a, rows, tracking));

    for ([_][]const u8{ "SELECT {{missing}}", "SELECT {{q" }) |sql| {
        var broken = query;
        broken.sql = sql;
        try std.testing.expectError(Error.InvalidNativeQuery, parseTemplate(a, broken));
    }
    var injected = query;
    injected.arguments = &.{.{ .name = "q", .type = "int); DROP TABLE item; --" }};
    try std.testing.expectError(Error.InvalidNativeQuery, parseTemplate(a, injected));
}

test "another type is a scalar of its name, and a composite one carries its cast" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const built = try build(arena.allocator(), .{
        .tables = &.{.{ .schema_name = "public", .table_name = "t" }},
        .columns = &.{
            .{ .table_name = "t", .column_name = "box", .pg_type = "cube", .nullable = true },
            .{ .table_name = "t", .column_name = "pair", .pg_type = "composite:geo.spot", .nullable = true },
            .{ .table_name = "t", .column_name = "home", .pg_type = "domain:public.address", .nullable = true },
        },
    });
    const fields = built.object_types.get("t").?.fields;
    try std.testing.expectEqualStrings("cube", fields.get("box").?.scalar_type);
    try std.testing.expectEqualStrings("", fields.get("box").?.cast);
    try std.testing.expectEqualStrings("spot_scalar", fields.get("pair").?.scalar_type);
    try std.testing.expectEqualStrings("\"geo\".\"spot\"", fields.get("pair").?.cast);
    try std.testing.expectEqualStrings("address", fields.get("home").?.scalar_type);
}
