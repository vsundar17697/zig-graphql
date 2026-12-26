//! Pure (Query, SchemaModel) -> (sql text, params) translation. No I/O.
//! See docs/decisions/0003-json-shaping-sql-in-generator.md for why the
//! generated SQL shapes its own JSON output rather than executor doing it.

const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const ast_mod = @import("ast.zig");
const ir_to_sql = @import("ir_to_sql.zig");
const mutation_to_sql = @import("mutation_to_sql.zig");
const render = @import("render.zig");

pub const ast = ast_mod;
pub const pg_array = @import("pg_array.zig");
pub const batch = @import("batch.zig");
pub const RenderedSql = render.RenderedSql;
pub const Error = ir_to_sql.Error;
pub const MutationError = mutation_to_sql.Error;

/// Translates and renders in one step: the entry point `executor` calls.
/// `allocator` is expected to be an arena (see docs/architecture.md) — both
/// the intermediate SQL AST and the returned sql/params slices come from it.
pub const bounded = render.bounded;
pub const boundedByParam = render.boundedByParam;

pub const Order = render.Order;

pub fn generate(allocator: std.mem.Allocator, query: *const ndc_ir.Query, schema_model: *const schema.SchemaModel) Error!RenderedSql {
    return generateIn(.any, allocator, query, schema_model);
}

/// `generate`, saying in which order a rule and what is asked are tried.
pub fn generateIn(order: Order, allocator: std.mem.Allocator, query: *const ndc_ir.Query, schema_model: *const schema.SchemaModel) Error!RenderedSql {
    if (query.masks.len == 0) return render.renderRowSetIn(order, allocator, try ir_to_sql.translate(allocator, query, schema_model), &.{});
    // Every read of a masked table, at any depth, comes from its narrowed source.
    var narrowed = schema_model.*;
    narrowed.collections = try schema_model.collections.clone(allocator);
    const masks = try allocator.alloc(ast.Mask, query.masks.len);
    for (query.masks, masks, 0..) |mask, *out, index| {
        const collection = narrowed.collections.getPtr(mask.collection) orelse return Error.UnknownCollection;
        const cells = try allocator.alloc(ast.Mask.Cell, mask.cells.len);
        const nulled = try allocator.alloc([]const u8, mask.cells.len);
        for (mask.cells, cells, nulled) |cell, *translated, *name| {
            // Conditions read the tables themselves, never a mask.
            translated.* = .{ .column = cell.column, .when = try ir_to_sql.condition(allocator, query, schema_model, mask.collection, ast.masked_alias, cell.when) };
            name.* = cell.column;
        }
        var computed: std.ArrayListUnmanaged([]const u8) = .empty;
        for (collection.computed) |field| if (field.isColumn()) try computed.append(allocator, field.name);
        // The table's object type lists computed columns too; name each once.
        var stored: std.ArrayListUnmanaged([]const u8) = .empty;
        for (mask.columns) |name| {
            for (computed.items) |other| {
                if (std.mem.eql(u8, name, other)) break;
            } else try stored.append(allocator, name);
        }
        out.* = .{
            .filter = if (mask.filter) |filter| try ir_to_sql.condition(allocator, query, schema_model, mask.collection, ast.masked_alias, filter) else null,
            .cells = cells,
            .columns = stored.items,
            .computed = computed.items,
        };
        collection.mask = @intCast(index);
        collection.masked = nulled;
    }
    return render.renderRowSetIn(order, allocator, try ir_to_sql.translate(allocator, query, &narrowed), masks);
}

/// Translates and renders one mutation operation in one step -- the
/// mutation-side counterpart to `generate`. See
/// docs/decisions/0011-mutation-transactions.md.
pub fn generateMutation(allocator: std.mem.Allocator, operation: *const ndc_ir.MutationOperation, schema_model: *const schema.SchemaModel) MutationError!RenderedSql {
    return generateMutationIn(.any, allocator, operation, schema_model);
}

pub fn generateMutationIn(order: Order, allocator: std.mem.Allocator, operation: *const ndc_ir.MutationOperation, schema_model: *const schema.SchemaModel) MutationError!RenderedSql {
    const stmt = try mutation_to_sql.translateMutation(allocator, operation, schema_model);
    return render.renderMutation(order, allocator, stmt);
}

test "generate produces a full statement end-to-end from IR + schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });

    var query = ndc_ir.Query{ .collection = "album" };
    try query.fields.put(allocator, "Title", .{ .column = .{ .column = "Title" } });

    const rendered = try generate(allocator, &query, &schema_model);

    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "json_build_object('rows'") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "\"album\".\"Title\" AS \"Title\"") != null);
}

test "generate renders _in with a variable as `= ANY($N)` bound to one array param" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var schema_model = schema.SchemaModel{};
    try schema_model.collections.put(allocator, "album", .{ .db_schema = "public", .db_table = "album", .object_type = "album" });

    var query = ndc_ir.Query{ .collection = "album" };
    try query.fields.put(allocator, "Title", .{ .column = .{ .column = "Title" } });
    query.predicate = .{ .binary_op = .{
        .column = .{ .name = "Title" },
        .operator = .in,
        .value = .{ .variable = "titles" },
    } };

    const rendered = try generate(allocator, &query, &schema_model);

    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, "\"album\".\"Title\" = ANY($1)") != null);
    try std.testing.expectEqual(@as(usize, 1), rendered.params.len);
    try std.testing.expectEqualStrings("titles", rendered.params[0].array_variable_ref);
}

test "a measure is the schema's, and its value a parameter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const distance: schema.extension.Call = .{ .name = "cosine", .schema_name = "ext", .function = "<=>", .operator = true, .scalar = "vector", .type_schema = "ext", .type_name = "vector" };
    const matches: schema.extension.Call = .{ .name = "body_matches", .schema_name = "pg_catalog", .function = "@@", .operator = true, .through = .{ .schema_name = "pg_catalog", .function = "to_query" }, .scalar = "String", .type_schema = "pg_catalog", .type_name = "text" };
    var model: schema.SchemaModel = .{};
    var object: schema.ObjectType = .{};
    try object.fields.put(a, "e", .{ .scalar_type = "vector", .nullable = true, .measures = &.{.{ .field = "e_distance", .type = "vector_distance", .argument = "to", .highest_first = false, .methods = &.{distance} }} });
    try object.fields.put(a, "body", .{ .scalar_type = "tsvector", .nullable = true, .filters = &.{matches} });
    try model.object_types.put(a, "item", object);
    try model.collections.put(a, "item", .{ .db_schema = "public", .db_table = "item", .object_type = "item" });

    var given: std.json.Array = .init(a);
    try given.append(.{ .integer = 1 });
    try given.append(.{ .number_string = "0.50" });
    var order = [_]ndc_ir.OrderByElement{.{ .target = .{ .name = "e", .measured = .{ .name = "e_distance", .value = .{ .array = given } } }, .direction = .asc }};
    var query = ndc_ir.Query{ .collection = "item", .order_by = &order };
    query.predicate = .{ .unary_op = .{ .column = .{ .name = "body", .measured = .{ .name = "body_matches", .value = .{ .string = "'; --" } } }, .operator = .holds } };
    const rendered = try generate(a, &query, &model);
    // On the bare column, so that an index can answer it.
    try std.testing.expect(std.mem.indexOf(u8, rendered.sql, " WHERE (\"item\".\"body\" OPERATOR(\"pg_catalog\".@@) \"pg_catalog\".\"to_query\"($1::\"pg_catalog\".\"text\"))" ++
        " ORDER BY (\"item\".\"e\" OPERATOR(\"ext\".<=>) $2::\"ext\".\"vector\") ASC") != null);
    try std.testing.expectEqualStrings("'; --", rendered.params[0].text);
    try std.testing.expectEqualStrings("[1,0.50]", rendered.params[1].text);

    for ([_]ndc_ir.Measured{ .{ .name = "other", .value = .null }, .{ .name = "e_distance", .method = "l2", .value = .null } }) |wrong| {
        order[0].target.measured = wrong;
        try std.testing.expectError(error.UnsupportedComparisonValue, generate(a, &query, &model));
    }
    query.order_by = &.{};
    query.predicate = .{ .binary_op = .{ .column = .{ .name = "body", .measured = .{ .name = "body_matches", .value = .null } }, .operator = .eq, .value = .{ .scalar = .null } } };
    try std.testing.expectError(error.UnsupportedComparisonValue, generate(a, &query, &model));
}

test {
    std.testing.refAllDecls(@This());
}
