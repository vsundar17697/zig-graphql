//! pg-gql-import <metadata dir or .json> <catalog snapshot> <output.json>
//!
//! Prints a report classifying every path. Writes the output only when nothing
//! is blocked. Exit 0: written. Exit 2: blocked. Exit 1: unreadable input.
//! The catalog snapshot is what the server writes with PG_GQL_EXPORT_SCHEMA_FILE.

const std = @import("std");
const pg_gql = @import("pg_gql");
const importer = pg_gql.importer;

pub fn main(init: std.process.Init) !u8 {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = init.io;
    const arguments = try init.minimal.args.toSlice(a);
    if (arguments.len != 4) {
        std.log.err("usage: pg-gql-import <metadata dir or .json> <catalog snapshot> <output.json>", .{});
        return 1;
    }

    var failure: importer.load.Failure = .{};
    const bundle = importer.load.load(a, io, arguments[1], &failure) catch |err| {
        std.log.err("cannot read the metadata: {t} {s}:{d} {s}", .{ err, failure.file, failure.line, failure.reason });
        return 1;
    };
    const snapshot = try std.Io.Dir.cwd().readFileAlloc(io, arguments[2], a, .limited(pg_gql.schema.snapshot.max_bytes));
    const catalog = try pg_gql.schema.snapshot.parse(a, snapshot);
    const report = try importer.convert(a, bundle, catalog);

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try std.json.Stringify.value(.{
        .ok = report.metadata != null,
        .blocked = report.blocked(),
        .environment = report.environment,
        .entries = report.entries,
    }, .{ .whitespace = .indent_1 }, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();

    const metadata = report.metadata orelse return 2;
    var file = try std.Io.Dir.cwd().createFileAtomic(io, arguments[3], .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, metadata);
    try file.replace(io);
    return 0;
}
