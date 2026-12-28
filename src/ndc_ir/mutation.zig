const std = @import("std");
const query_mod = @import("query.zig");

pub const FieldSelection = query_mod.FieldSelection;

/// A named argument's value -- in practice always a JSON object (the `object`,
/// `pk_columns`, or `_set` argument every auto-derived procedure takes, see
/// docs/decisions/0010-mutation-procedure-naming.md), but kept as the raw
/// std.json.Value the caller supplied rather than a narrower type so parsing
/// (ndc_request.zig) and building (MutationBuilder) don't need a dedicated
/// argument-shape type -- schema-aware validation of that shape happens later,
/// in schema/procedures.zig + sql_gen, not here.
pub const ArgumentMap = std.StringArrayHashMapUnmanaged(std.json.Value);

pub const UpdateOperator = enum { _set, _inc, _append, _prepend, _delete_key, _delete_elem, _delete_at_path };

/// One call to an auto-derived procedure. `name` (e.g. "insert_album") is
/// resolved against the schema by `schema/procedures.zig`, not here -- ndc_ir
/// stays schema-agnostic, exactly like Query/Expression (see
/// docs/architecture.md).
pub const MutationOperation = struct {
    name: []const u8,
    arguments: ArgumentMap = .{},
    /// Arena-owned filter for predicate-based writes, or an additional
    /// ownership condition alongside a primary key.
    predicate: ?@import("expression.zig").Expression = null,
    /// Arena-owned filter evaluated on the existing row of an upsert.
    conflict_predicate: ?@import("expression.zig").Expression = null,
    /// Trusted assignments for the conflict-update branch, owned by the policy arena.
    conflict_presets: std.json.ObjectMap = .{},
    /// Trusted, arena-owned check evaluated on every row produced by a write.
    post_check: ?@import("expression.zig").Expression = null,
    /// The check for rows an upsert updated, where `post_check` is for the
    /// rows it inserted.
    conflict_check: ?@import("expression.zig").Expression = null,
    /// RETURNING selection. Reuses the read-side FieldSelection/Field union so
    /// producers don't need a second field-selection type; only `Field.column`
    /// is meaningful in milestone 3 -- relationship fields inside `returning`
    /// are deferred (see docs/archive/roadmap.md). `null` means the caller requested no
    /// returning data at all (only `affected_rows`).
    fields: ?FieldSelection = null,
    /// Returning selections that follow relationships. Each is read back from
    /// the written rows, after the write, in the same transaction.
    returning: []const Returning = &.{},
    /// The written rows are needed even with no returning selection.
    wants_rows: bool = false,
    /// `update_<t>_many`: these run in order and `arguments` is empty.
    batch: ?[]const MutationOperation = null,
    /// An insert through relationships: these rows are written in order,
    /// and `arguments` is empty.
    nested: ?[]const InsertRow = null,
    /// A function exposed as a mutation: this read runs in the transaction.
    call: ?*const query_mod.Query = null,

    pub const Returning = struct { key: []const u8, query: *const query_mod.Query };

    pub fn updateValues(self: *const MutationOperation, operator: UpdateOperator) error{UnexpectedArgumentShape}!std.json.ObjectMap {
        return switch (self.arguments.get(@tagName(operator)) orelse .null) {
            .object => |values| values,
            .null => .empty,
            else => error.UnexpectedArgumentShape,
        };
    }

    /// Frees the containers this type itself allocates (the arguments map,
    /// the fields map) -- like ndc_ir.Expression's deinit, it does not
    /// recursively free any std.json.Value.object/.array an argument value
    /// happens to carry (see docs/architecture.md's arena-per-request
    /// convention, which is why nothing here needs to).
    pub fn deinit(self: *MutationOperation, allocator: std.mem.Allocator) void {
        self.arguments.deinit(allocator);
        if (self.fields) |*f| {
            var it = f.iterator();
            while (it.next()) |entry| entry.value_ptr.deinit(allocator);
            f.deinit(allocator);
        }
        self.* = undefined;
    }
};

/// One row of a nested insert: the rows it points at, the row, then the rows
/// that point at it.
pub const InsertRow = struct {
    /// Holds one row, or several that nothing further is linked to.
    insert: MutationOperation,
    before: []const InsertLink = &.{},
    after: []const InsertLink = &.{},
};

pub const InsertLink = struct {
    keys: []const Key,
    rows: []const InsertRow,

    /// A key copied from the row already written into the one about to be.
    pub const Key = struct {
        /// The written row's database column.
        from: []const u8,
        /// The next row's API column.
        to: []const u8,
    };
};

/// NDC's `operations[]`: a multi-operation request runs as one all-or-nothing
/// transaction (see docs/decisions/0011-mutation-transactions.md).
pub const MutationRequest = struct {
    operations: []MutationOperation,
    /// The caller's session variables as JSON, which triggers and row-level
    /// security read from `hasura.user`, as under v2. Borrowed.
    session: ?[]const u8 = null,

    pub fn deinit(self: *MutationRequest, allocator: std.mem.Allocator) void {
        for (self.operations) |*op| op.deinit(allocator);
        allocator.free(self.operations);
        self.* = undefined;
    }
};

test "MutationOperation with no arguments or fields needs no allocation to construct or free" {
    var op = MutationOperation{ .name = "insert_album" };
    op.deinit(std.testing.allocator);
}

test "MutationOperation owns its arguments map and returning field selection" {
    // Mirrors ndc_ir.Expression's convention (see expression.zig): deinit frees
    // the containers this type itself allocates (the arguments map, the
    // fields map), not any nested std.json.Value substructure a value happens
    // to carry -- that's the caller's/arena's responsibility. A bare scalar
    // argument value here (not an object/array) is enough to exercise that.
    const allocator = std.testing.allocator;
    var op = MutationOperation{ .name = "delete_album_by_pk" };
    try op.arguments.put(allocator, "album_id", .{ .integer = 1 });

    var fields: FieldSelection = .{};
    try fields.put(allocator, "AlbumId", .{ .column = .{ .column = "AlbumId" } });
    op.fields = fields;

    op.deinit(allocator);
}

test "MutationRequest owns and frees a slice of operations" {
    const allocator = std.testing.allocator;
    const operations = try allocator.alloc(MutationOperation, 2);
    operations[0] = .{ .name = "insert_album" };
    operations[1] = .{ .name = "delete_album_by_pk" };

    var request = MutationRequest{ .operations = operations };
    request.deinit(allocator);
}
