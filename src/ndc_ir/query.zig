const std = @import("std");
const expression = @import("expression.zig");
const order_by = @import("order_by.zig");
const relationship = @import("relationship.zig");
const aggregate = @import("aggregate.zig");

pub const Expression = expression.Expression;
pub const OrderByElement = order_by.OrderByElement;
pub const Relationship = relationship.Relationship;
pub const Aggregate = aggregate.Aggregate;

/// Preserves insertion order for the same reason FieldSelection does (see
/// below) -- deterministic 'aggregates' key order in the JSON output.
pub const AggregateSelection = std.StringArrayHashMapUnmanaged(Aggregate);

/// One binding of variable name -> concrete value, supplied alongside (not
/// inside) a Query at execution time -- see docs/decisions/0009-query-variables.md.
/// A request names N of these to get N RowSets back, one per set, all sharing
/// the same rendered SQL.
pub const VariableSet = std.StringArrayHashMapUnmanaged(std.json.Value);

/// Preserves insertion order so the field selection mirrors GraphQL field
/// order (or the order a query-builder call listed columns in) — this is
/// what makes response-field ordering deterministic, which the byte-identical
/// GraphQL-path-vs-query-builder-path integration test in task #10 depends on.
pub const FieldSelection = std.StringArrayHashMapUnmanaged(Field);

/// Order doesn't matter here — this mirrors NDC's `collection_relationships`,
/// looked up by name, never iterated for its own order.
pub const RelationshipMap = std.StringHashMapUnmanaged(Relationship);

pub const ColumnField = struct {
    column: []const u8,
    /// Keys and indexes to read out of a `jsonb` column; empty is all of it.
    path: []const []const u8 = &.{},
    /// Not the column itself but this of it.
    measured: ?expression.Measured = null,
    /// How a `geometry` or `geography` is shown.
    shape: Shape = .{},
    /// Read to join on, and not shown: column permissions do not cover it.
    join_key: bool = false,
};

/// Less of a shape than all of it.
pub const Shape = struct {
    /// Its middle, alone.
    centre: bool = false,
    /// Leaves out points that move the outline by less than this, in the units
    /// of its coordinates.
    simplify: ?f64 = null,
    /// Decimal digits of a coordinate.
    digits: u4 = 15,
};

pub const RelationshipField = struct {
    relationship: []const u8,
    query: *Query,
    /// Answered as a list of rows, or as one row or null, and not as a row
    /// set: what GraphQL shows, and for one row a third less work.
    bare: bool = false,

    pub fn deinit(self: *RelationshipField, allocator: std.mem.Allocator) void {
        self.query.deinit(allocator);
        allocator.destroy(self.query);
    }
};

/// A computed field that is not read like a column: a value computed with
/// arguments, or the rows `query` reads from the function of the parent row.
pub const ComputedSelection = struct {
    call: FunctionCall,
    scalar_type: []const u8 = "",
    query: ?*Query = null,
    /// As a relationship's.
    bare: bool = false,
};

pub const Field = union(enum) {
    column: ColumnField,
    relationship: RelationshipField,
    computed: ComputedSelection,

    pub fn deinit(self: *Field, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .column => {},
            .relationship => |*r| r.deinit(allocator),
            .computed => |computed| if (computed.query) |query| {
                query.deinit(allocator);
                allocator.destroy(query);
            },
        }
    }
};

/// A piece of a native query's SQL: text, then optionally one argument.
pub const TemplatePart = struct {
    text: []const u8,
    /// Index into the call's arguments.
    argument: ?u32 = null,
    /// The PostgreSQL type the argument is cast to.
    cast: []const u8 = "",
};

/// Reads the collection's rows from a function's result.
pub const FunctionCall = struct {
    schema: []const u8,
    name: []const u8,
    arguments: []const Argument = &.{},
    /// Receives the session variables, filled in when the session is known.
    session_argument: ?[]const u8 = null,
    /// Set for a native query, which has no function: its SQL is the source.
    template: ?[]const TemplatePart = null,

    pub const Argument = struct {
        name: []const u8,
        value: std.json.Value,
        scalar_type: []const u8,
    };
};

pub const Mask = struct {
    collection: []const u8,
    /// Which rows exist at all for the reader; null is every row.
    filter: ?Expression,
    /// Columns that read as null except on the rows `when` admits.
    cells: []const Cell,
    /// Every column of the table.
    columns: []const []const u8,

    pub const Cell = struct { column: []const u8, when: Expression };
};

/// A fully-resolved query against one collection. Both graphql_parser and
/// query_builder produce this same type (see docs/architecture.md) — sql_gen
/// cannot tell which producer built any given value.
///
/// String slices (collection/column/relationship names) are always borrowed
/// from an arena the caller controls; `deinit` only tears down containers and
/// pointers this type itself allocates (the fields map, the order_by slice,
/// the relationships map, and boxed nested Query/Expression values).
pub const Query = struct {
    collection: []const u8,
    function: ?FunctionCall = null,
    /// Reads rows a mutation just wrote, supplied at run time, instead of the
    /// collection's table.
    over_written_rows: bool = false,
    fields: FieldSelection = .{},
    predicate: ?Expression = null,
    order_by: []OrderByElement = &.{},
    distinct_on: []const []const u8 = &.{},
    limit: ?u32 = null,
    /// Whether rows that order the same as the last are read past `limit`.
    with_ties: bool = false,
    offset: ?u32 = null,
    relationships: RelationshipMap = .{},
    aggregates: AggregateSelection = .{},
    requires_aggregate_permission: bool = false,
    include_empty_rows: bool = false,
    /// Set when a permission caps the rows returned: aggregates still cover
    /// what the request asked for, as in v2.
    aggregate_window: ?struct { limit: ?u32 } = null,
    /// On a root query only: tables whose every read in this statement is
    /// narrowed to what the role may see.
    masks: []const Mask = &.{},

    /// Has every nested selection, but for aggregates, answered bare.
    pub fn bareNested(self: *Query) void {
        for (self.fields.values()) |*field| switch (field.*) {
            .column => {},
            .relationship => |*nested| {
                nested.bare = !nested.query.requires_aggregate_permission;
                nested.query.bareNested();
            },
            .computed => |*computed| if (computed.query) |query| {
                computed.bare = true;
                query.bareNested();
            },
        };
    }

    pub fn distinctOrderMatches(self: *const Query) bool {
        if (self.distinct_on.len == 0 or self.order_by.len == 0) return true;
        if (self.order_by.len < self.distinct_on.len) return false;
        const prefix = self.order_by[0..self.distinct_on.len];
        for (prefix) |order| {
            if (order.target.path.len != 0 or order.target.measured != null) return false;
            for (self.distinct_on) |column| {
                if (std.mem.eql(u8, column, order.target.name)) break;
            } else return false;
        }
        for (self.distinct_on) |column| {
            for (prefix) |order| {
                if (std.mem.eql(u8, column, order.target.name)) break;
            } else return false;
        }
        return true;
    }

    pub fn deinit(self: *Query, allocator: std.mem.Allocator) void {
        var field_it = self.fields.iterator();
        while (field_it.next()) |entry| {
            entry.value_ptr.deinit(allocator);
        }
        self.fields.deinit(allocator);

        if (self.predicate) |*p| p.deinit(allocator);

        allocator.free(self.order_by);
        allocator.free(self.distinct_on);

        var rel_it = self.relationships.valueIterator();
        while (rel_it.next()) |rel| {
            rel.deinit(allocator);
        }
        self.relationships.deinit(allocator);

        for (self.aggregates.values()) |metric| switch (metric) {
            .composite_count => |count| allocator.free(count.columns),
            else => {},
        };
        self.aggregates.deinit(allocator);

        self.* = undefined;
    }
};

test "empty Query needs no allocation to construct or free" {
    var q = Query{ .collection = "album" };
    q.deinit(std.testing.allocator);
}

test "Query with a column field selection" {
    const allocator = std.testing.allocator;
    var q = Query{ .collection = "album" };
    try q.fields.put(allocator, "AlbumId", .{ .column = .{ .column = "AlbumId" } });
    try q.fields.put(allocator, "Title", .{ .column = .{ .column = "Title" } });
    defer q.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), q.fields.count());
    // FieldSelection preserves insertion order.
    try std.testing.expectEqualStrings("AlbumId", q.fields.keys()[0]);
    try std.testing.expectEqualStrings("Title", q.fields.keys()[1]);
}

test "Query with one nested relationship field owns the nested Query" {
    const allocator = std.testing.allocator;
    var q = Query{ .collection = "album" };

    const nested = try allocator.create(Query);
    nested.* = Query{ .collection = "artist" };
    try nested.fields.put(allocator, "Name", .{ .column = .{ .column = "Name" } });

    try q.fields.put(allocator, "Artist", .{ .relationship = .{
        .relationship = "AlbumToArtist",
        .query = nested,
    } });

    var rel = Relationship{ .target_collection = "artist", .relationship_type = .object };
    try rel.column_mapping.put(allocator, "artist_id", "artist_id");
    try q.relationships.put(allocator, "AlbumToArtist", rel);

    q.deinit(allocator); // must free the nested Query, its fields map, and the relationship map
}

test "Query with a predicate, order_by, limit and offset" {
    const allocator = std.testing.allocator;
    var q = Query{ .collection = "album" };

    q.predicate = Expression{ .binary_op = .{
        .column = .{ .name = "ArtistId" },
        .operator = .eq,
        .value = .{ .scalar = .{ .integer = 1 } },
    } };

    const elements = try allocator.alloc(OrderByElement, 1);
    elements[0] = .{ .target = .{ .name = "Title" }, .direction = .asc };
    q.order_by = elements;

    q.limit = 10;
    q.offset = 0;

    defer q.deinit(allocator);

    try std.testing.expectEqual(@as(?u32, 10), q.limit);
    try std.testing.expectEqual(@as(usize, 1), q.order_by.len);
}
