//! `new` copies the starter application once and records each file's digest.
//! `upgrade` replaces only files still as recorded. An edited file is never
//! overwritten; when the starter changed it too, the new one is put beside the
//! record to merge by hand.

const std = @import("std");
const pg_gql = @import("pg_gql");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const format = 1;
const engine_version = pg_gql.engine.bundle.compiler;
const record_path = ".pg-gql/scaffold.json";
/// The app's own package file: it holds the engine pin and is never upgraded.
const package = "build.zig.zon";
/// Isolation, project identity and where its tenants are.
pub const declaration = "project/tenancy.json";

const File = struct { path: []const u8, content: []const u8 };

fn starter(comptime path: []const u8) File {
    // Stored without the dot, so it does not act on this repository.
    const installed = if (std.mem.eql(u8, path, "gitignore")) ".gitignore" else path;
    return .{ .path = installed, .content = @embedFile("starter/" ++ path) };
}

const files = [_]File{
    starter("build.zig"),
    starter("dev/seed.sql"),
    starter("gitignore"),
    starter("migrations/0001_reservations.sql"),
    starter("project/metadata.json"),
    starter("src/main.zig"),
    starter("src/features/reservations/module.zig"),
    starter("src/features/reservations/rules.zig"),
};

const Record = struct {
    format: u32,
    engine: []const u8,
    /// Where the engine was when the app was created, relative to the app.
    pin: []const u8,
    /// The digest of each starter file as it was last offered.
    files: std.json.ArrayHashMap([]const u8),
};

pub const Status = enum { created, unchanged, updated, kept, removed, conflict };
pub const Entry = struct { path: []const u8, status: Status };

pub const Report = struct {
    engine: []const u8 = engine_version,
    files: []const Entry,
    conflicts: usize,
};

fn digest(arena: Allocator, content: []const u8) ![]const u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &hash, .{});
    return arena.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
}

fn readOptional(arena: Allocator, io: Io, directory: Io.Dir, path: []const u8) !?[]const u8 {
    return directory.readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn write(io: Io, directory: Io.Dir, path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try directory.createDirPath(io, parent);
    var file = try directory.createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, content);
    try file.replace(io);
}

fn save(arena: Allocator, io: Io, directory: Io.Dir, record: Record) !void {
    try write(io, directory, record_path, try std.json.Stringify.valueAlloc(arena, record, .{ .whitespace = .indent_1 }));
}

/// The path from the app to the engine checkout, as build.zig.zon wants it.
fn pin(arena: Allocator, io: Io, app: Io.Dir, engine: []const u8) ![]const u8 {
    var target = try Io.Dir.cwd().openDir(io, engine, .{});
    defer target.close(io);
    target.access(io, "build.zig.zon", .{}) catch return error.NotAnEngine;
    var from_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var to_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const from = from_buffer[0..try app.realPath(io, &from_buffer)];
    const to = to_buffer[0..try target.realPath(io, &to_buffer)];
    return std.fs.path.relative(arena, from, null, from, to);
}

/// The starter's package file with this app's pin and its own fingerprint.
fn packageFile(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    const template = @embedFile("starter/" ++ package);
    var id: u32 = 0;
    while (id == 0 or id == std.math.maxInt(u32)) io.random(std.mem.asBytes(&id));
    const fingerprint = (@as(u64, std.hash.Crc32.hash("reservations")) << 32) | id;

    const marker = ".fingerprint = ";
    const start = std.mem.indexOf(u8, template, marker).? + marker.len;
    const end = std.mem.indexOfScalarPos(u8, template, start, ',').?;
    const numbered = try std.fmt.allocPrint(arena, "{s}0x{x}{s}", .{ template[0..start], fingerprint, template[end..] });
    const quoted = try std.json.Stringify.valueAlloc(arena, path, .{});
    return std.mem.replaceOwned(u8, arena, numbered, ".path = \"../..\"", try std.fmt.allocPrint(arena, ".path = {s}", .{quoted}));
}

pub fn create(arena: Allocator, io: Io, destination: []const u8, engine: []const u8, model: pg_gql.engine.isolation.Model) !Report {
    try Io.Dir.cwd().createDirPath(io, destination);
    var directory = try Io.Dir.cwd().openDir(io, destination, .{ .iterate = true });
    defer directory.close(io);
    var entries = directory.iterate();
    // Anything already there could be someone's work.
    if (try entries.next(io) != null) return error.DirectoryNotEmpty;

    var record: Record = .{ .format = format, .engine = engine_version, .pin = try pin(arena, io, directory, engine), .files = .{} };
    var report: std.ArrayListUnmanaged(Entry) = .empty;
    try write(io, directory, package, try packageFile(arena, io, record.pin));
    for (files) |file| {
        try write(io, directory, file.path, file.content);
        try record.files.map.put(arena, file.path, try digest(arena, file.content));
        try report.append(arena, .{ .path = file.path, .status = .created });
    }
    // The project's own choice: written once, never upgraded.
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const absolute = path_buffer[0..try directory.realPath(io, &path_buffer)];
    const name = std.fs.path.basename(absolute);
    try write(io, directory, declaration, if (model == .shared) try std.json.Stringify.valueAlloc(arena, .{
        .project = name,
        .isolation = model,
        .shared = .{ .target = "main", .epoch = 1, .column = "tenant_id" },
    }, .{ .whitespace = .indent_1 }) else try std.json.Stringify.valueAlloc(arena, .{
        .project = name,
        .isolation = model,
        .tenants = &.{.{ .id = "main", .target = "main", .epoch = 1, .schema = if (model == .schema) "main" else "" }},
    }, .{ .whitespace = .indent_1 }));
    try report.append(arena, .{ .path = declaration, .status = .created });
    try save(arena, io, directory, record);
    return .{ .files = report.items, .conflicts = 0 };
}

fn newer(version: []const u8) !bool {
    const theirs = std.SemanticVersion.parse(version) catch return error.UnknownScaffold;
    return theirs.order(try std.SemanticVersion.parse(engine_version)) == .gt;
}

/// `engine`, when given, repins the app to that checkout.
pub fn upgrade(arena: Allocator, io: Io, destination: []const u8, engine: ?[]const u8) !Report {
    var directory = try Io.Dir.cwd().openDir(io, destination, .{});
    defer directory.close(io);
    const text = try readOptional(arena, io, directory, record_path) orelse return error.NotAScaffold;
    var record = std.json.parseFromSliceLeaky(Record, arena, text, .{}) catch return error.UnknownScaffold;
    if (record.format != format or try newer(record.engine)) return error.UnknownScaffold;

    // Checked before anything is written.
    var repinned: ?[]const u8 = null;
    if (engine) |target| {
        const path = try pin(arena, io, directory, target);
        if (!std.mem.eql(u8, path, record.pin)) {
            const current = try readOptional(arena, io, directory, package) orelse return error.EnginePinNotFound;
            const before = try std.fmt.allocPrint(arena, ".path = {s}", .{try std.json.Stringify.valueAlloc(arena, record.pin, .{})});
            if (std.mem.count(u8, current, before) != 1) return error.EnginePinNotFound;
            const after = try std.fmt.allocPrint(arena, ".path = {s}", .{try std.json.Stringify.valueAlloc(arena, path, .{})});
            repinned = try std.mem.replaceOwned(u8, arena, current, before, after);
            record.pin = path;
        }
    }

    var report: std.ArrayListUnmanaged(Entry) = .empty;
    var conflicts: usize = 0;
    for (files) |file| {
        const offered = try digest(arena, file.content);
        const recorded = record.files.map.get(file.path);
        const current = try readOptional(arena, io, directory, file.path);
        const status: Status = if (current) |content| blk: {
            const actual = try digest(arena, content);
            if (std.mem.eql(u8, actual, offered)) break :blk .unchanged;
            const original = recorded orelse break :blk .conflict;
            if (std.mem.eql(u8, actual, original)) break :blk .updated;
            break :blk if (std.mem.eql(u8, offered, original)) .kept else .conflict;
        } else if (recorded == null) .created else .removed;

        switch (status) {
            .created, .updated => try write(io, directory, file.path, file.content),
            .conflict => {
                conflicts += 1;
                try write(io, directory, try std.fmt.allocPrint(arena, ".pg-gql/upgrade/{s}", .{file.path}), file.content);
            },
            .unchanged, .kept, .removed => {},
        }
        // A conflict stays one until the file matches or is merged and accepted.
        if (status != .conflict) try record.files.map.put(arena, file.path, offered);
        try report.append(arena, .{ .path = file.path, .status = status });
    }
    if (repinned) |content| try write(io, directory, package, content);
    record.engine = engine_version;
    try save(arena, io, directory, record);
    return .{ .files = report.items, .conflicts = conflicts };
}
