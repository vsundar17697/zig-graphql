const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");

/// What a parameter is bound to. Never written into SQL text: render.zig emits
/// each as a `$N` placeholder (see docs/architecture.md on SQL injection).
pub const Value = union(enum) {
    null_,
    /// As PostgreSQL reads it, whatever its type.
    text: []const u8,
    variable: *const Variable,
    /// The rows a mutation returned, as JSON text, bound when it has run.
    written_rows,
    /// A GeoJSON value `inner` binds, which `ST_GeomFromGeoJSON` reads. Only
    /// `render` sees it: `inner` is what reaches the parameter list.
    geo: struct { inner: *const Value, geography: bool },
};

/// A query variable, encoded as a `type` once each variable set says what it
/// is (see docs/decisions/0009-query-variables.md).
pub const Variable = struct { name: []const u8, type: schema.ObjectField };

pub const ColumnRef = struct {
    table_alias: []const u8,
    column: []const u8,
    /// The scalar it is read as in place of its own, as `_cast` asks.
    read_as: []const u8 = "",
    /// What a value compared with it is cast to.
    cast: []const u8 = "",
    /// Not a column but this function of the aliased row, where no source
    /// computes it: the table a mutation writes.
    call: ?struct { schema: []const u8, name: []const u8 } = null,
    /// Likewise, the row's global ID.
    identity: ?*const schema.Identity = null,
};

/// What a column is compared with: one value, the rest of a function's
/// arguments after the column, or another column, as a join has it.
pub const BinaryRhs = union(enum) {
    value: Value,
    arguments: []const Value,
    column: ColumnRef,
};

pub const BinaryExpr = struct {
    column: ColumnRef,
    op: ndc_ir.BinaryOperator,
    rhs: BinaryRhs,
};

pub const SqlExpr = union(enum) {
    and_: []const SqlExpr,
    or_: []const SqlExpr,
    not_: *const SqlExpr,
    binary: BinaryExpr,
    is_null: ColumnRef,
    holds: Measured,
    compared: Compared,
    /// What a role may see, and what its caller asked for.
    ruled: struct { rule: *const SqlExpr, asked: *const SqlExpr },
    /// Rendered as `EXISTS (SELECT 1 FROM ... WHERE ...)`. `items` on the
    /// referenced Select is always empty (an existence check needs no column
    /// list); render.zig's ordinary empty-items handling renders `SELECT NULL`,
    /// which is valid and semantically equivalent to the conventional `SELECT 1`.
    exists: *const Select,
    aggregate_exists: *const AggregateExists,
};

/// Rendered as `EXISTS (SELECT 1 FROM (SELECT <function>(...) FROM <select>)
/// AS "pg_gql_aggregate" WHERE <condition>)`.
pub const AggregateExists = struct {
    function: []const u8,
    distinct: bool,
    arguments: []const ColumnRef,
    /// `items` is empty; only its source and condition are read.
    select: *const Select,
    condition: SqlExpr,
};

pub const aggregate_alias = "pg_gql_aggregate";

pub const OrderValue = union(enum) {
    column: ColumnRef,
    measured: Measured,
    related: *const RelatedOrder,
    aggregate: struct {
        function: ndc_ir.OrderAggregate,
        column: ?ColumnRef,
        distinct: bool = false,
    },
};

pub const RelatedOrder = struct {
    from: TableRef,
    where: SqlExpr,
    value: OrderValue,
    aggregate_limit: ?u32 = null,
};

pub const OrderByItem = struct {
    value: OrderValue,
    direction: ndc_ir.OrderDirection,
};

pub const TableRef = struct {
    schema: []const u8,
    table: []const u8,
    alias: []const u8,
    /// Set for a table with renamed columns: reads see the API names.
    columns: []const schema.ColumnName = &.{},
    /// Read `Value.written_rows` as rows of this table, not the table itself.
    written: bool = false,
    /// `table` is a function returning rows, called with these arguments.
    function: ?[]const FunctionArgument = null,
    /// A native query: this SQL is the source and `function` its arguments.
    template: ?[]const ndc_ir.TemplatePart = null,
    /// The function's first argument, when it computes from a parent row.
    function_row: ?ColumnRef = null,
    /// The table's computed fields: the source then offers each one that reads
    /// like a column, and the whole row as `row_column` for the others.
    computed: []const schema.ComputedField = &.{},
    /// Index into the statement's masks, narrowing what this source shows.
    mask: ?u32 = null,
};

/// A source narrowed to what a composed role reads.
pub const Mask = struct {
    filter: ?SqlExpr,
    cells: []const Cell,
    columns: []const []const u8,
    /// Value computed fields the source offers as columns.
    computed: []const []const u8 = &.{},

    pub const Cell = struct { column: []const u8, when: SqlExpr };
};

pub const masked_alias = "__pg_gql_masked";

pub const row_column = "__pg_gql_row";
pub const row_alias = "__pg_gql";

pub const FunctionArgument = struct { name: []const u8, value: Value };

/// `column <operator> value` or `function(column, value)`, of an extension.
pub const Measured = struct {
    column: ColumnRef,
    call: schema.extension.Call,
    value: Value,
};

/// A measure beside a number, or with none, whether it is null.
pub const Compared = struct {
    measured: Measured,
    op: ndc_ir.BinaryOperator = .eq,
    value: ?Value,
};

pub const ColumnItem = struct {
    /// Computed from the column, and shown in its place.
    measured: ?Measured = null,
    stringify: bool = false,
    /// `geometry` or `geography`, read as GeoJSON.
    geojson: bool = false,
    shape: ndc_ir.Shape = .{},
    /// `stringify` applies to each element of an array.
    array: bool = false,
    /// Read from within a `jsonb` column, bound as parameters.
    path: []const []const u8 = &.{},
    column: ColumnRef,
    alias: []const u8,
};

/// A relationship field is rendered as a correlated scalar subquery in the
/// SELECT list (`(SELECT json_build_object(...) FROM (...) AS "t") AS "alias"`)
/// rather than a LATERAL join. Plain correlated subqueries are standard SQL
/// (no LATERAL needed since they appear in the SELECT list, not the FROM
/// clause) and this single shape handles both object and array relationships
/// uniformly — `single_row` just forces `LIMIT 1` on the nested select for
/// object relationships. See docs/decisions/0003-json-shaping-sql-in-generator.md.
pub const RelationshipItem = struct {
    alias: []const u8,
    subquery: *const RowSetQuery,
    single_row: bool,
    /// The rows, or the single row or null, without a row set around them.
    bare: bool = false,
};

pub const SelectItem = union(enum) {
    column: ColumnItem,
    /// A function of the row, with arguments.
    call: CallItem,
    relationship: RelationshipItem,
};

pub const Select = struct {
    items: []const SelectItem,
    from: TableRef,
    where: ?SqlExpr = null,
    order_by: []const OrderByItem = &.{},
    distinct_on: []const ColumnRef = &.{},
    limit: ?u32 = null,
    with_ties: bool = false,
    offset: ?u32 = null,
};

pub const AggregateFunction = ndc_ir.AggregateFunction;

/// Every aggregate is computed against the row-set wrapper render.zig builds
/// around `Select` (the alias it calls "t"), never against the base table
/// directly -- `column` is therefore just the alias a column was given inside
/// `Select.items` (or one added solely to support this aggregate; see
/// docs/decisions/0008-aggregate-rendering.md), not a raw table column name.
pub const AggregateExpr = union(enum) {
    star_count,
    column_count: struct { column_alias: []const u8, distinct: bool },
    composite_count: struct { column_aliases: []const []const u8, distinct: bool },
    single_column: struct { column_alias: []const u8, function: AggregateFunction },
};

pub const AggregateItem = struct {
    stringify: bool = false,
    array: bool = false,
    alias: []const u8,
    expr: AggregateExpr,
};

/// One key of an answered row, and the column of the row it shows.
pub const RowField = struct {
    key: []const u8,
    column: []const u8,

    /// PostgreSQL keeps 63 bytes of a name, and takes no empty one.
    pub fn isName(key: []const u8) bool {
        return key.len != 0 and key.len <= 63;
    }

    pub fn of(allocator: std.mem.Allocator, key: []const u8, index: usize) std.mem.Allocator.Error!RowField {
        return .{ .key = key, .column = if (isName(key)) key else try std.fmt.allocPrint(allocator, "__pg_gql_key_{d}", .{index}) };
    }

    /// Null where the names of the columns are the keys already.
    pub fn unlessNamed(fields: []const RowField) ?[]const RowField {
        for (fields) |field| if (!isName(field.key)) return fields;
        return if (fields.len == 0) fields else null;
    }
};

/// The unit sql_gen renders as one NDC RowSet JSON object
/// (`{"rows": [...], "aggregates": {...}}`, either key optional -- see
/// docs/decisions/0008-aggregate-rendering.md). Every top-level query and
/// every relationship field is one of these.
pub const RowSetQuery = struct {
    select: *const Select,
    /// Set when the aggregates cover more rows than are returned: the limit
    /// they use instead. Everything else about their scan is `select`'s.
    aggregate_window: ?struct { limit: ?u32 } = null,
    /// What a row shows, where that is not simply every item under its alias:
    /// some items are there for `aggregates` alone, or a key is no SQL name.
    row_fields: ?[]const RowField = null,
    include_empty_rows: bool = false,
    aggregates: []const AggregateItem = &.{},
};

/// A data-modifying statement always writes to one base table, addressed
/// exactly like a Select's `from` -- `alias` is unused for mutations (there's
/// nothing to self-join against) but kept for type reuse; render.zig always
/// names the CTE that wraps this "mutated" instead. See
/// docs/decisions/0011-mutation-transactions.md.
pub const InsertStatement = struct {
    table: TableRef,
    columns: []const []const u8,
    rows: []const []const ?Value, // null slot means DEFAULT, .null_ means SQL NULL
    conflict: ?InsertConflict = null,
};

pub const insert_target_alias = "pg_gql_insert_target";

pub const InsertConflict = struct {
    constraint: []const u8,
    update_columns: []const []const u8,
    presets: []const ConflictAssignment = &.{},
    predicate: ?SqlExpr = null,
};

pub const ConflictAssignment = struct {
    column: []const u8,
    value: Value,
};

pub const UpdateAssignment = struct {
    column: []const u8,
    value: Value,
    operator: ndc_ir.UpdateOperator = ._set,
};

pub const UpdateStatement = struct {
    table: TableRef,
    assignments: []const UpdateAssignment,
    pk_columns: []const []const u8 = &.{},
    pk_values: []const Value = &.{},
    predicate: ?SqlExpr = null,
};

pub const DeleteStatement = struct {
    table: TableRef,
    pk_columns: []const []const u8 = &.{},
    pk_values: []const Value = &.{},
    predicate: ?SqlExpr = null,
};

pub const MutationOp = union(enum) {
    insert: InsertStatement,
    update: UpdateStatement,
    delete: DeleteStatement,
};

/// Renders as a `WITH mutated AS (...) SELECT json_build_object(...)`
/// statement that always returns exactly one row, regardless of how many
/// rows the data-modifying CTE itself affected -- see
/// docs/decisions/0011-mutation-transactions.md for why the naive
/// `SELECT ... FROM mutated` form is wrong. `returning` is `null` when the
/// caller requested no RETURNING data at all (only `affected_rows` is
/// computed then); a non-null, possibly-empty slice includes the `returning`
/// key. Each item reads from the CTE's own alias ("mutated"), reusing
/// `ColumnItem` since the shape (column + response alias) is identical to a
/// read-path display field.
pub const MutationStatement = struct {
    op: MutationOp,
    returning: ?[]const ColumnItem = null,
    /// As `RowSetQuery.row_fields`, for `returning`.
    returning_fields: ?[]const RowField = null,
    post_check: ?SqlExpr = null,
    /// Replaces `post_check` for the rows an upsert updated.
    conflict_check: ?SqlExpr = null,
    /// Also return the whole written rows as `rows`, JSON text under the
    /// database's column names.
    rows: bool = false,
};

test "ast types are plain data, no behavior to test directly" {
    const select = Select{
        .items = &.{},
        .from = .{ .schema = "public", .table = "album", .alias = "album" },
    };
    try std.testing.expectEqualStrings("album", select.from.table);
}

pub const CallItem = struct {
    schema: []const u8,
    name: []const u8,
    row: ColumnRef,
    arguments: []const FunctionArgument,
    alias: []const u8,
    /// Read as text: an exact decimal, or an array.
    stringify: bool = false,
};
