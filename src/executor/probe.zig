//! Asks of many reads at once whether their answers are still what they were.
//! Only whether: a read whose answer changed is run by itself, as any other.

const std = @import("std");
const ndc_ir = @import("ndc_ir");
const schema = @import("schema");
const sql_gen = @import("sql_gen");
const pg_wire = @import("pg_wire");
const run = @import("run.zig");

pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

/// A read as it was run. Reads of the same `sql` can be asked about together.
pub const Probe = struct {
    sql: []const u8,
    params: []const ?[]const u8,
    /// Of the answer as PostgreSQL wrote it.
    answer: Digest,
};

pub fn digest(answer: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(answer, &out, .{});
    return out;
}

/// Null for a read without parameters: there is only one of it.
pub fn of(arena: std.mem.Allocator, query: *const ndc_ir.Query, schema_model: *const schema.SchemaModel, answer: Digest) run.Error!?Probe {
    const rendered = try sql_gen.generate(arena, query, schema_model);
    if (rendered.params.len == 0) return null;
    const params = try arena.alloc(?[]const u8, rendered.params.len);
    for (rendered.params, params) |value, *param| param.* = switch (try run.toQueryParam(arena, value)) {
        .null_ => null,
        .text => |text| text,
    };
    return .{ .sql = rendered.sql, .params = params, .answer = answer };
}

/// The statement that asks about many reads of `sql`.
pub fn statement(arena: std.mem.Allocator, connection: *pg_wire.Connection, sql: []const u8) pg_wire.Error![]const u8 {
    return sql_gen.batch.digests(arena, sql, try connection.parameterTypes(arena, sql));
}

/// Sets `same` where the answer is what it was. `asking` is what `statement`
/// made of the SQL all `probes` have.
pub fn compare(arena: std.mem.Allocator, connection: *pg_wire.Connection, asking: []const u8, probes: []const *const Probe, same: []bool) run.Error!void {
    const params = try arena.alloc(pg_wire.QueryParam, probes[0].params.len);
    const column = try arena.alloc(?[]const u8, probes.len);
    for (params, 0..) |*param, index| {
        for (probes, column) |probe, *value| value.* = probe.params[index];
        param.* = .{ .text = try sql_gen.pg_array.encodeLiteral(arena, column) };
    }
    @memset(same, false);
    var result = try connection.queryKept(asking, params);
    defer result.deinit();
    if (result.rows.len != probes.len) return error.UnexpectedResultShape;
    for (result.rows) |row| {
        const place = std.fmt.parseInt(usize, row.columns[0].?, 10) catch return error.UnexpectedResultShape;
        same[place - 1] = std.mem.eql(u8, row.columns[1] orelse continue, &std.fmt.bytesToHex(probes[place - 1].answer, .lower));
    }
}
