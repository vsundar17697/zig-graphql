//! pg-gql <command>
//!
//!   import <metadata dir or .json> <catalog snapshot> <output.json>
//!     Converts Hasura v2 metadata. Prints a report classifying every path and
//!     writes the output only when nothing is blocked (exit 2 otherwise).
//!   bundle <metadata.json> <catalog snapshot>
//!     Compiles the project and prints its manifest of digests.
//!
//! The catalog snapshot is what the server writes with PG_GQL_EXPORT_SCHEMA_FILE.
//! Exit 1: unreadable input.

const std = @import("std");
const pg_gql = @import("pg_gql");
const importer = pg_gql.importer;

const usage =
    \\usage: pg-gql import <metadata dir or .json> <catalog snapshot> <output.json>
    \\       pg-gql bundle <metadata.json> <catalog snapshot>
;

pub fn main(init: std.process.Init) !u8 {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const arguments = try init.minimal.args.toSlice(a);
    const command = if (arguments.len > 1) arguments[1] else "";

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    defer stdout.interface.flush() catch {};
    if (std.mem.eql(u8, command, "import") and arguments.len == 5)
        return import(a, init.io, &stdout.interface, arguments[2], arguments[3], arguments[4]);
    if (std.mem.eql(u8, command, "bundle") and arguments.len == 4)
        return bundle(a, init.io, &stdout.interface, arguments[2], arguments[3]);
    std.log.err("{s}", .{usage});
    return 1;
}

fn read(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(pg_gql.schema.snapshot.max_bytes));
}

fn print(out: *std.Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{ .whitespace = .indent_1 }, out);
    try out.writeByte('\n');
}

fn import(a: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, source: []const u8, snapshot: []const u8, output: []const u8) !u8 {
    var failure: importer.load.Failure = .{};
    const input = importer.load.load(a, io, source, &failure) catch |err| {
        std.log.err("cannot read the metadata: {t} {s}:{d} {s}", .{ err, failure.file, failure.line, failure.reason });
        return 1;
    };
    const catalog = try pg_gql.schema.snapshot.parse(a, try read(a, io, snapshot));
    const report = try importer.convert(a, input, catalog);
    try print(out, .{
        .ok = report.metadata != null,
        .blocked = report.blocked(),
        .environment = report.environment,
        .entries = report.entries,
    });

    const metadata = report.metadata orelse return 2;
    var file = try std.Io.Dir.cwd().createFileAtomic(io, output, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, metadata);
    try file.replace(io);
    return 0;
}

fn bundle(a: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, metadata_path: []const u8, snapshot: []const u8) !u8 {
    const metadata = try pg_gql.schema.metadata.parse(a, try read(a, io, metadata_path));
    const catalog = try pg_gql.schema.snapshot.parse(a, try read(a, io, snapshot));
    const project = try pg_gql.engine.compileProject(a, catalog, null, metadata);
    try print(out, try pg_gql.engine.bundle.manifest(a, &project, catalog));
    return 0;
}
