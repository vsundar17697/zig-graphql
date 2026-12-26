//! What a PostgreSQL extension adds to the columns of its types, declared in
//! JSON: values measured from a column and an argument, such as a distance,
//! and filters. A declaration only names functions and operators, and each is
//! looked up in the catalog when the schema is compiled. It cannot hold SQL,
//! so it cannot reach past a permission. See docs/decisions/0038.

const std = @import("std");
const model = @import("model.zig");
const introspect = @import("introspect.zig");
const metadata = @import("metadata.zig");

/// An entry of the metadata's `extensions`.
pub const Extension = struct {
    name: []const u8,
    /// The columns to add to, as `<table>.<column>`. All of its types, if absent.
    only: ?[]const []const u8 = null,
    /// The PostgreSQL extension its functions belong to.
    requires: ?[]const u8 = null,
    /// Or, with none, the schema they are in. `pg_catalog` is always searched.
    schema: []const u8 = "pg_catalog",
    /// Absent for one that is built in.
    types: ?[]const Type = null,

    pub const Type = struct {
        /// PostgreSQL's name of it.
        type: []const u8,
        /// Whether a client may write a value as a list, whose JSON is then the
        /// type's own text: a `vector`'s is.
        lists: bool = false,
        measures: []const DeclaredMeasure = &.{},
        filters: []const DeclaredCall = &.{},
    };

    pub const DeclaredMeasure = struct {
        name: []const u8,
        /// Null for one that takes no value, as an area.
        argument: ?[]const u8 = "to",
        /// Sorts the greatest first unless told otherwise.
        highest_first: bool = false,
        /// Its index may skip rows, so what comes after a position is not
        /// known: `<table>_page` does not order by it.
        approximate: bool = false,
        /// Ways to compute it. The first is used when a query names none.
        methods: []const DeclaredCall,
    };

    /// `column <operator> value` or `function(column, value)`.
    pub const DeclaredCall = struct {
        name: []const u8,
        operator: ?[]const u8 = null,
        function: ?[]const u8 = null,
        /// A function of the value a client gives, whose result is what the
        /// column meets.
        through: ?[]const u8 = null,
        /// Tells whether a measure is at most a number, from an index.
        within: ?Within = null,
    };

    /// `function(column, value, number)`, or with `last`,
    /// `function(column, value, number, last)`.
    pub const Within = struct { function: []const u8, last: ?bool = null };
};

/// A function or operator that a declaration names, as the catalog has it.
pub const CallableRow = struct {
    /// The PostgreSQL extension it is a part of.
    extension: []const u8 = "",
    schema_name: []const u8,
    name: []const u8,
    operator: bool = false,
    /// Its first two arguments' types.
    left: []const u8,
    right_schema: []const u8 = "",
    right: []const u8 = "",
    left_schema: []const u8 = "",
    /// Its third, if it has one.
    third: []const u8 = "",
    result: []const u8,
    /// How many arguments it takes, and how many of them it must be given.
    arguments: u32,
    required: u32,
    is_volatile: bool = false,
};

/// Published on a column as `<column>_<name>`.
pub const Measure = struct {
    field: []const u8,
    /// Names the types it needs: `<type>_<name>`.
    type: []const u8,
    /// Empty for one that takes no value.
    argument: []const u8,
    highest_first: bool,
    approximate: bool = false,
    methods: []const Call,

    pub fn method(self: Measure, name: []const u8) ?Call {
        if (name.len == 0) return self.methods[0];
        for (self.methods) |found| if (std.mem.eql(u8, found.name, name)) return found;
        return null;
    }
};

pub const Call = struct {
    /// The method's name, or a filter's published `<column>_<name>`.
    name: []const u8,
    schema_name: []const u8,
    function: []const u8,
    operator: bool,
    /// Applied to the value first.
    through: ?struct { schema_name: []const u8, function: []const u8 } = null,
    /// Tells whether the measure is at most a number, from an index.
    within: ?struct { schema_name: []const u8, function: []const u8, last: ?bool } = null,
    /// `real` or `double precision`, for a measure.
    result: []const u8 = "float8",
    /// What the client gives: its scalar, and its type in PostgreSQL. Empty
    /// where nothing is given.
    scalar: []const u8,
    type_schema: []const u8,
    type_name: []const u8,
};

pub const Error = std.mem.Allocator.Error || error{
    UnknownExtension,
    InvalidExtension,
    DuplicateExtension,
    ExtensionNotInstalled,
    UnknownExtensionFunction,
    UnsupportedExtensionFunction,
    UnknownExtensionColumn,
};

/// What an error is about.
pub const Problem = struct { extension: []const u8 = "", about: []const u8 = "" };

const built_in = [_][]const u8{
    @embedFile("extensions/postgis.json"),
    @embedFile("extensions/vector.json"),
    @embedFile("extensions/text_search.json"),
    @embedFile("extensions/pg_trgm.json"),
};

fn declared(arena: std.mem.Allocator, entry: Extension) Error!Extension {
    var found: ?Extension = null;
    for (built_in) |json| {
        const known = std.json.parseFromSliceLeaky(Extension, arena, json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // Tested below.
        };
        if (std.mem.eql(u8, known.name, entry.name)) found = known;
    }
    if (entry.types != null) return if (found == null) entry else error.DuplicateExtension;
    var out = found orelse return error.UnknownExtension;
    if (entry.requires != null) return error.InvalidExtension;
    out.only = entry.only;
    return out;
}

/// PostGIS, which needs no listing: a `geometry` or `geography` column says that
/// a project wants it. Listing it narrows it.
fn native(entries: []const Extension) []const Extension {
    for (entries) |entry| if (std.mem.eql(u8, entry.name, "postgis")) return &.{};
    return &.{.{ .name = "postgis" }};
}

/// What a database with spatial columns is asked for besides `callables`.
pub fn nativeCallables(arena: std.mem.Allocator, entries: []const Extension) Error![]const []const u8 {
    return callables(arena, native(entries));
}

/// What the catalog is asked for.
pub const Callables = struct {
    listed: []const []const u8 = &.{},
    /// Only where some column is spatial.
    spatial: []const []const u8 = &.{},
};

/// Every function and operator the entries name, for the catalog to look up.
pub fn callables(arena: std.mem.Allocator, entries: []const Extension) Error![]const []const u8 {
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (entries) |entry| for ((try declared(arena, entry)).types.?) |kind| {
        for (kind.measures) |measure| for (measure.methods) |call| try note(arena, &names, call);
        for (kind.filters) |call| try note(arena, &names, call);
    };
    return names.keys();
}

fn note(arena: std.mem.Allocator, names: *std.StringArrayHashMapUnmanaged(void), call: Extension.DeclaredCall) std.mem.Allocator.Error!void {
    for ([_]?[]const u8{ call.operator, call.function, call.through, if (call.within) |within_| within_.function else null }) |name|
        try names.put(arena, name orelse continue, {});
}

/// Adds to each column what its type's extensions declare. Runs once the
/// tables have all their own names, which always win over a declared one.
pub fn apply(arena: std.mem.Allocator, schema: *model.SchemaModel, rows: []const CallableRow, entries: []const Extension, problem: *Problem) Error!void {
    try applyListed(arena, schema, rows, entries, problem);
    // Not asked for, so it gives way to what was, and is no reason to stop.
    applyListed(arena, schema, rows, native(entries), null) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    };
}

/// With nowhere to report a problem, the entries were not asked for.
fn applyListed(arena: std.mem.Allocator, schema: *model.SchemaModel, rows: []const CallableRow, entries: []const Extension, report: ?*Problem) Error!void {
    var unread: Problem = .{};
    const problem = report orelse &unread;
    for (entries, 0..) |given, index| {
        problem.* = .{ .extension = given.name };
        for (entries[0..index]) |earlier| if (std.mem.eql(u8, earlier.name, given.name)) return error.DuplicateExtension;
        const entry = try declared(arena, given);
        // On no column: how what needs no listing is left out.
        if (entry.only) |chosen_columns| if (chosen_columns.len == 0) continue;
        if (entry.requires) |wanted| {
            for (rows) |row| {
                if (std.mem.eql(u8, row.extension, wanted)) break;
            } else return error.ExtensionNotInstalled;
        }
        for (entry.types.?) |kind| {
            const compiled = try compile(arena, entry, kind, rows, problem);
            if (kind.lists) if (schema.scalar_types.getPtr(compiled.scalar)) |scalar| {
                scalar.lists = true;
            };
            var collections = schema.collections.iterator();
            while (collections.next()) |found| {
                const object = schema.object_types.getPtr(found.value_ptr.object_type) orelse continue;
                for (object.fields.keys(), object.fields.values()) |column, *field| {
                    if (field.array or field.computed or field.cast.len != 0 or !std.mem.eql(u8, field.scalar_type, compiled.scalar)) continue;
                    if (!chosen(entry.only, found.key_ptr.*, column)) continue;
                    try add(arena, schema, found.key_ptr.*, object, column, field, compiled, report);
                }
            }
        }
        for (entry.only orelse &.{}) |name| {
            problem.about = name;
            const dot = std.mem.indexOfScalar(u8, name, '.') orelse return error.UnknownExtensionColumn;
            const collection = schema.collections.get(name[0..dot]) orelse return error.UnknownExtensionColumn;
            const field = schema.object_types.get(collection.object_type).?.fields.get(name[dot + 1 ..]) orelse return error.UnknownExtensionColumn;
            for (entry.types.?) |kind| {
                if (std.mem.eql(u8, introspect.scalarName(kind.type), field.scalar_type) and !field.array) break;
            } else return error.UnknownExtensionColumn;
        }
    }
}

fn chosen(only: ?[]const []const u8, collection: []const u8, column: []const u8) bool {
    for (only orelse return true) |name| {
        if (name.len == collection.len + 1 + column.len and std.mem.startsWith(u8, name, collection) and
            name[collection.len] == '.' and std.mem.endsWith(u8, name, column)) return true;
    }
    return false;
}

const Compiled = struct { scalar: []const u8, measures: []const Measure, filters: []const Call };

fn compile(arena: std.mem.Allocator, entry: Extension, kind: Extension.Type, rows: []const CallableRow, problem: *Problem) Error!Compiled {
    const measures = try arena.alloc(Measure, kind.measures.len);
    for (kind.measures, measures) |measure, *out| {
        problem.about = measure.name;
        // `<relationship>_aggregate` is a field of its own.
        if (!metadata.validGraphQLName(measure.name) or measure.methods.len == 0 or std.mem.eql(u8, measure.name, "aggregate")) return error.InvalidExtension;
        if (measure.argument) |argument| {
            // The others are fields of their own beside it.
            if (!metadata.validGraphQLName(argument) or argument[0] == '_' or std.mem.eql(u8, argument, "by") or std.mem.eql(u8, argument, "direction"))
                return error.InvalidExtension;
        }
        const methods = try arena.alloc(Call, measure.methods.len);
        for (measure.methods, methods, 0..) |call, *method, index| {
            for (measure.methods[0..index]) |earlier| if (std.mem.eql(u8, earlier.name, call.name)) return error.InvalidExtension;
            method.* = try resolve(entry, kind.type, call, measure.argument != null, rows, &.{ "float4", "float8" }, problem);
        }
        // One argument has one type, whichever method takes it.
        for (methods[1..]) |method| if (!std.mem.eql(u8, method.scalar, methods[0].scalar)) return error.InvalidExtension;
        out.* = .{
            .field = measure.name,
            .type = try std.fmt.allocPrint(arena, "{s}_{s}", .{ introspect.scalarName(kind.type), measure.name }),
            .argument = measure.argument orelse "",
            .highest_first = measure.highest_first,
            .approximate = measure.approximate,
            .methods = methods,
        };
    }
    const filters = try arena.alloc(Call, kind.filters.len);
    for (kind.filters, filters) |call, *out| out.* = try resolve(entry, kind.type, call, true, rows, &.{"bool"}, problem);
    return .{ .scalar = introspect.scalarName(kind.type), .measures = measures, .filters = filters };
}

fn resolve(entry: Extension, column: []const u8, call: Extension.DeclaredCall, takes: bool, rows: []const CallableRow, results: []const []const u8, problem: *Problem) Error!Call {
    if (!metadata.validGraphQLName(call.name) or (call.operator == null) == (call.function == null)) return error.InvalidExtension;
    if (!takes and (call.operator != null or call.through != null or call.within != null)) return error.InvalidExtension;
    const name = call.operator orelse call.function.?;
    problem.about = name;
    // It is written as it is, and not quoted.
    if (call.operator) |symbol| if (symbol.len == 0 or symbol.len > 63 or std.mem.indexOfNone(u8, symbol, "+-*/<>=~!@#%^&|`?") != null) return error.InvalidExtension;

    const prepared = if (call.through) |through| find: {
        problem.about = through;
        for (rows) |row| {
            if (row.operator or !std.mem.eql(u8, row.name, through) or !within(entry, row) or row.required > 1 or row.arguments == 0) continue;
            // PostgreSQL has these of text in a few shapes; a client gives text.
            if (!std.mem.eql(u8, row.left, "text")) continue;
            if (row.is_volatile) return error.UnsupportedExtensionFunction;
            break :find row;
        }
        return error.UnknownExtensionFunction;
    } else null;
    problem.about = name;

    var found: ?CallableRow = null;
    for (rows) |row| {
        if (row.operator != (call.operator != null) or !std.mem.eql(u8, row.name, name) or !within(entry, row) or
            !std.mem.eql(u8, row.left, column) or row.required > @as(u32, if (takes) 2 else 1) or (takes and row.arguments < 2)) continue;
        // Between two of the column's type, unless the value is prepared.
        if (takes and !std.mem.eql(u8, row.right, if (prepared) |first| first.result else column)) continue;
        // The extension's own goes before PostgreSQL's of the same name.
        if (found == null or std.mem.eql(u8, found.?.schema_name, "pg_catalog")) found = row;
    }
    const row = found orelse return error.UnknownExtensionFunction;
    for (results) |allowed| {
        if (std.mem.eql(u8, row.result, allowed)) break;
    } else return error.UnsupportedExtensionFunction;
    if (row.is_volatile) return error.UnsupportedExtensionFunction;
    const given = if (!takes) .{ "", "" } else if (prepared) |first| .{ first.left_schema, first.left } else .{ row.right_schema, row.right };
    const bound = if (call.within) |wanted| find: {
        problem.about = wanted.function;
        const count: u32 = if (wanted.last == null) 3 else 4;
        for (rows) |one| {
            if (one.operator or !std.mem.eql(u8, one.name, wanted.function) or !within(entry, one) or !std.mem.eql(u8, one.left, column) or
                !std.mem.eql(u8, one.right, row.right) or !std.mem.eql(u8, one.third, "float8") or one.arguments < count or one.required > count) continue;
            if (one.is_volatile or !std.mem.eql(u8, one.result, "bool") or prepared != null) return error.UnsupportedExtensionFunction;
            break :find one;
        }
        return error.UnknownExtensionFunction;
    } else null;
    return .{
        .name = call.name,
        .schema_name = row.schema_name,
        .function = row.name,
        .operator = row.operator,
        .through = if (prepared) |first| .{ .schema_name = first.schema_name, .function = first.name } else null,
        .within = if (bound) |one| .{ .schema_name = one.schema_name, .function = one.name, .last = call.within.?.last } else null,
        .result = row.result,
        .scalar = if (takes) introspect.scalarName(given[1]) else "",
        .type_schema = given[0],
        .type_name = given[1],
    };
}

fn within(entry: Extension, row: CallableRow) bool {
    if (std.mem.eql(u8, row.schema_name, "pg_catalog") and row.extension.len == 0) return true;
    if (entry.requires) |wanted| return std.mem.eql(u8, row.extension, wanted);
    return std.mem.eql(u8, row.schema_name, entry.schema);
}

fn add(arena: std.mem.Allocator, schema: *const model.SchemaModel, collection: []const u8, object: *const model.ObjectType, column: []const u8, field: *model.ObjectField, compiled: Compiled, report: ?*Problem) Error!void {
    var measures: std.ArrayListUnmanaged(Measure) = .empty;
    try measures.appendSlice(arena, field.measures);
    for (compiled.measures) |measure| {
        var published = measure;
        published.field = try std.fmt.allocPrint(arena, "{s}_{s}", .{ column, measure.field });
        if (report) |problem| problem.about = published.field;
        if (taken(schema, collection, object, published.field)) continue;
        if (measureNamed(object, published.field) != null) {
            if (report == null) continue;
            return error.DuplicateExtension;
        }
        try measures.append(arena, published);
    }
    var filters: std.ArrayListUnmanaged(Call) = .empty;
    try filters.appendSlice(arena, field.filters);
    for (compiled.filters) |filter| {
        var published = filter;
        published.name = try std.fmt.allocPrint(arena, "{s}_{s}", .{ column, filter.name });
        if (report) |problem| problem.about = published.name;
        if (taken(schema, collection, object, published.name)) continue;
        if (filterNamed(object, published.name) != null) return error.DuplicateExtension;
        try filters.append(arena, published);
    }
    field.measures = measures.items;
    field.filters = filters.items;
}

fn taken(schema: *const model.SchemaModel, collection: []const u8, object: *const model.ObjectType, name: []const u8) bool {
    if (object.fields.contains(name) or schema.collections.get(collection).?.computedField(name) != null) return true;
    const relationships = schema.relationships.get(collection) orelse return false;
    if (relationships.contains(name)) return true;
    return std.mem.endsWith(u8, name, "_aggregate") and relationships.contains(name[0 .. name.len - "_aggregate".len]);
}

pub const Found = struct { column: []const u8, measure: Measure };

/// The column and measure a field of this name reads.
pub fn measureNamed(object: *const model.ObjectType, name: []const u8) ?Found {
    for (object.fields.keys(), object.fields.values()) |column, field| for (field.measures) |measure| {
        if (std.mem.eql(u8, measure.field, name)) return .{ .column = column, .measure = measure };
    };
    return null;
}

pub fn filterNamed(object: *const model.ObjectType, name: []const u8) ?struct { column: []const u8, filter: Call } {
    for (object.fields.keys(), object.fields.values()) |column, field| for (field.filters) |filter| {
        if (std.mem.eql(u8, filter.name, name)) return .{ .column = column, .filter = filter };
    };
    return null;
}

const vector_rows = [_]CallableRow{
    .{ .extension = "vector", .schema_name = "ext", .name = "<=>", .operator = true, .left = "vector", .left_schema = "ext", .right = "vector", .right_schema = "ext", .result = "float8", .arguments = 2, .required = 2 },
    .{ .extension = "vector", .schema_name = "ext", .name = "<->", .operator = true, .left = "vector", .left_schema = "ext", .right = "vector", .right_schema = "ext", .result = "float8", .arguments = 2, .required = 2 },
    .{ .extension = "vector", .schema_name = "ext", .name = "<#>", .operator = true, .left = "vector", .left_schema = "ext", .right = "vector", .right_schema = "ext", .result = "float8", .arguments = 2, .required = 2 },
    .{ .schema_name = "public", .name = "jitter", .left = "vector", .right = "vector", .result = "float8", .arguments = 2, .required = 2, .is_volatile = true },
    .{ .schema_name = "public", .name = "label", .left = "vector", .right = "vector", .result = "text", .arguments = 2, .required = 2 },
    .{ .schema_name = "public", .name = "weigh", .left = "vector", .right = "vector", .result = "float4", .arguments = 3, .required = 2 },
};

fn testModel(arena: std.mem.Allocator) !model.SchemaModel {
    return introspect.build(arena, .{
        .tables = &.{.{ .schema_name = "public", .table_name = "item" }},
        .columns = &.{
            .{ .table_name = "item", .column_name = "id", .pg_type = "integer", .nullable = false },
            .{ .table_name = "item", .column_name = "embedding", .pg_type = "vector", .nullable = true },
            .{ .table_name = "item", .column_name = "other", .pg_type = "vector", .nullable = true },
            .{ .table_name = "item", .column_name = "other_distance", .pg_type = "integer", .nullable = true },
            .{ .table_name = "item", .column_name = "many", .pg_type = "vector[]", .nullable = true },
        },
        .foreign_keys = &.{},
    });
}

test "PostGIS is there unlisted, when it is installed, and gives way to what is listed" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const input: introspect.IntrospectionRows = .{
        .tables = &.{.{ .schema_name = "public", .table_name = "item" }},
        .columns = &.{.{ .table_name = "item", .column_name = "loc", .pg_type = "geometry", .nullable = true }},
        .foreign_keys = &.{},
    };
    const call: CallableRow = .{ .extension = "postgis", .schema_name = "geo", .name = "", .left = "geometry", .result = "float8", .arguments = 1, .required = 1 };
    var rows: [4]CallableRow = @splat(call);
    rows[0].name = "<->";
    rows[0].operator = true;
    rows[1].name = "st_dwithin";
    rows[1].result = "bool";
    rows[1].third = "float8";
    for (rows[0..2], [_]u32{ 2, 3 }) |*row, count| {
        row.right = "geometry";
        row.arguments = count;
        row.required = count;
    }
    rows[2].name = "st_area";
    rows[3].name = "st_length";
    var problem: Problem = .{};
    var schema = try introspect.build(a, input);
    try apply(a, &schema, &rows, &.{}, &problem);
    const object = schema.object_types.getPtr("item").?;
    const distance = measureNamed(object, "loc_distance").?.measure;
    try std.testing.expectEqualStrings("st_dwithin", distance.methods[0].within.?.function);
    try std.testing.expectEqualStrings("", measureNamed(object, "loc_area").?.measure.argument);
    // Not installed, or asked for on no column.
    schema = try introspect.build(a, input);
    try apply(a, &schema, &.{}, &.{}, &problem);
    try std.testing.expect(measureNamed(schema.object_types.getPtr("item").?, "loc_distance") == null);
    schema = try introspect.build(a, input);
    try apply(a, &schema, &rows, &.{.{ .name = "postgis", .only = &.{} }}, &problem);
    try std.testing.expect(measureNamed(schema.object_types.getPtr("item").?, "loc_distance") == null);
    // The project's own `distance` is the one that is served.
    schema = try introspect.build(a, input);
    try apply(a, &schema, &rows, &.{.{ .name = "own", .requires = "postgis", .types = &.{.{ .type = "geometry", .measures = &.{
        .{ .name = "distance", .argument = null, .methods = &.{.{ .name = "m", .function = "st_area" }} },
    } }} }}, &problem);
    try std.testing.expectEqualStrings("st_area", measureNamed(schema.object_types.getPtr("item").?, "loc_distance").?.measure.methods[0].function);
}

test "every built-in declaration parses, and names what it needs" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const names = try callables(state.allocator(), &.{ .{ .name = "postgis" }, .{ .name = "vector" }, .{ .name = "text_search" }, .{ .name = "pg_trgm" } });
    for ([_][]const u8{ "<->", "st_distance", "<=>", "<#>", "@@", "ts_rank", "websearch_to_tsquery", "%", "similarity" }) |wanted| {
        for (names) |name| {
            if (std.mem.eql(u8, name, wanted)) break;
        } else return error.Missing;
    }
}

test "a measure is added to the columns of its type, and a table's own name wins" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var problem: Problem = .{};
    var schema = try testModel(a);
    try apply(a, &schema, &vector_rows, &.{.{ .name = "vector" }}, &problem);
    const object = schema.object_types.getPtr("item").?;
    const found = measureNamed(object, "embedding_distance").?;
    try std.testing.expectEqualStrings("embedding", found.column);
    try std.testing.expectEqualStrings("<=>", found.measure.method("").?.function);
    try std.testing.expectEqualStrings("<->", found.measure.method("l2").?.function);
    try std.testing.expect(found.measure.method("x") == null);
    try std.testing.expectEqualStrings("ext", found.measure.methods[0].type_schema);
    try std.testing.expect(measureNamed(object, "other_distance") == null);
    try std.testing.expect(measureNamed(object, "many_distance") == null);

    var some = try testModel(a);
    try apply(a, &some, &vector_rows, &.{.{ .name = "vector", .only = &.{"item.embedding"} }}, &problem);
    try std.testing.expect(some.object_types.get("item").?.fields.get("embedding").?.measures.len == 1);
    try std.testing.expect(some.object_types.get("item").?.fields.get("other").?.measures.len == 0);
}

test "a declaration that PostgreSQL cannot carry out is refused" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const own = struct {
        fn of(call: Extension.DeclaredCall) Extension {
            const Held = struct {
                var methods: [1]Extension.DeclaredCall = undefined;
                var measures: [1]Extension.DeclaredMeasure = undefined;
                var types: [1]Extension.Type = undefined;
            };
            Held.methods[0] = call;
            Held.measures[0] = .{ .name = "weight", .methods = &Held.methods };
            Held.types[0] = .{ .type = "vector", .measures = &Held.measures };
            return .{ .name = "own", .schema = "public", .types = &Held.types };
        }
    }.of;
    // `own` keeps one declaration at a time.
    try expectResult(a, own(.{ .name = "a", .function = "weigh" }), null);
    try expectResult(a, own(.{ .name = "a", .function = "jitter" }), error.UnsupportedExtensionFunction);
    try expectResult(a, own(.{ .name = "a", .function = "label" }), error.UnsupportedExtensionFunction);
    try expectResult(a, own(.{ .name = "a", .function = "missing" }), error.UnknownExtensionFunction);
    try expectResult(a, own(.{ .name = "a", .function = "weigh(1); --" }), error.UnknownExtensionFunction);
    try expectResult(a, own(.{ .name = "a", .operator = "<-> 1 OR" }), error.InvalidExtension);
    try expectResult(a, own(.{ .name = "a", .operator = "<->" }), error.UnknownExtensionFunction);
    try expectResult(a, own(.{ .name = "a", .operator = "<->", .function = "weigh" }), error.InvalidExtension);
    try expectResult(a, own(.{ .name = "a b", .function = "weigh" }), error.InvalidExtension);
    try expectResult(a, .{ .name = "unheard_of" }, error.UnknownExtension);
    try expectResult(a, .{ .name = "postgis" }, error.ExtensionNotInstalled);
    try expectResult(a, .{ .name = "vector", .only = &.{"item.id"} }, error.UnknownExtensionColumn);
    try expectResult(a, .{ .name = "vector", .only = &.{"item.missing"} }, error.UnknownExtensionColumn);
}

fn expectResult(a: std.mem.Allocator, entry: Extension, expected: ?anyerror) !void {
    var problem: Problem = .{};
    var schema = try testModel(a);
    const result = apply(a, &schema, &vector_rows, &.{entry}, &problem);
    if (expected) |err| try std.testing.expectError(err, result) else try result;
}
