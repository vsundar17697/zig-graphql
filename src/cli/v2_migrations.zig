//! v2 keeps a directory for each migration, `<version>_<name>/up.sql` and
//! `down.sql`. Here it is `<version>_<name>.sql` beside `<name>.down.sql`,
//! applied in name order. Nothing is written unless all of it converts.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Report = struct {
    ok: bool,
    /// In the order they apply.
    migrations: []const []const u8,
    /// What `baseline` takes for a database v2 had already migrated.
    newest: ?[]const u8,
    problems: []const []const u8,
    warnings: []const []const u8,
};

pub const File = struct { name: []const u8, data: []const u8 };
pub const Plan = struct { report: Report, files: []const File };

/// One of v2's directories: its version without leading zeros, for order.
const Found = struct { directory: []const u8, number: []const u8, width: usize, name: []const u8 };

const Converting = struct {
    arena: Allocator,
    io: Io,
    problems: std.ArrayListUnmanaged([]const u8) = .empty,
    warnings: std.ArrayListUnmanaged([]const u8) = .empty,

    fn problem(self: *Converting, comptime format: []const u8, args: anytype) !void {
        try self.problems.append(self.arena, try std.fmt.allocPrint(self.arena, format, args));
    }

    /// `up.sql` or `down.sql`, or null where there is none.
    fn script(self: *Converting, folder: Io.Dir, directory: []const u8, file: []const u8) !?[]const u8 {
        const text = folder.readFileAlloc(self.io, file, self.arena, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            error.StreamTooLong => {
                try self.problem("{s}/{s} is over 1 MiB", .{ directory, file });
                return null;
            },
            else => return err,
        };
        for ([_][]const u8{ "hdb_catalog", "hdb_views" }) |schema| {
            if (std.mem.indexOf(u8, text, schema) != null) try self.warnings.append(self.arena, try std.fmt.allocPrint(
                self.arena,
                "{s}/{s} names {s}, which a new database does not have",
                .{ directory, file, schema },
            ));
        }
        return text;
    }
};

fn before(_: void, a: Found, b: Found) bool {
    if (a.number.len != b.number.len) return a.number.len < b.number.len;
    const order = std.mem.order(u8, a.number, b.number);
    return order == .lt or (order == .eq and std.mem.lessThan(u8, a.directory, b.directory));
}

/// The files `source`, one database's migrations in v2, becomes in `output`.
pub fn plan(arena: Allocator, io: Io, source: []const u8, output: []const u8) !Plan {
    var converting: Converting = .{ .arena = arena, .io = io };
    var found: std.ArrayListUnmanaged(Found) = .empty;
    var opened = try Io.Dir.cwd().openDir(io, source, .{ .iterate = true });
    defer opened.close(io);
    var entries = opened.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.name[0] == '.') continue;
        const directory = try arena.dupe(u8, entry.name);
        if (entry.kind != .directory) {
            try converting.problem("{s} is not a migration's directory", .{directory});
            continue;
        }
        const digits = for (directory, 0..) |byte, at| {
            if (!std.ascii.isDigit(byte)) break at;
        } else directory.len;
        const name = directory[digits..];
        if (digits == 0 or (name.len != 0 and name[0] != '_') or std.mem.endsWith(u8, name, ".down")) {
            try converting.problem("{s} is not named `<version>_<name>`; give one database's directory", .{directory});
            continue;
        }
        const zeros = for (directory[0 .. digits - 1], 0..) |byte, at| {
            if (byte != '0') break at;
        } else digits - 1;
        try found.append(arena, .{ .directory = directory, .number = directory[zeros..digits], .width = digits, .name = name });
    }
    std.mem.sort(Found, found.items, {}, before);

    var width: usize = 0;
    for (found.items) |migration| width = @max(width, migration.width);
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var files: std.ArrayListUnmanaged(File) = .empty;
    for (found.items, 0..) |migration, index| {
        if (index != 0 and std.mem.eql(u8, found.items[index - 1].number, migration.number))
            try converting.problem("{s} and {s} have the same version", .{ found.items[index - 1].directory, migration.directory });
        var folder = try opened.openDir(io, migration.directory, .{ .iterate = true });
        defer folder.close(io);
        var inside = folder.iterate();
        while (try inside.next(io)) |entry| {
            if (entry.name[0] == '.' or std.mem.eql(u8, entry.name, "up.sql") or std.mem.eql(u8, entry.name, "down.sql")) continue;
            try converting.problem("{s}/{s} is not up.sql or down.sql", .{ migration.directory, entry.name });
        }
        // One width, so name order is version order.
        const padding = try arena.alloc(u8, width - migration.number.len);
        @memset(padding, '0');
        const stem = try std.mem.concat(arena, u8, &.{ padding, migration.number, migration.name });
        const up = try converting.script(folder, migration.directory, "up.sql") orelse {
            try converting.problem("{s} has no up.sql", .{migration.directory});
            continue;
        };
        const name = try std.fmt.allocPrint(arena, "{s}.sql", .{stem});
        try names.append(arena, name);
        try files.append(arena, .{ .name = name, .data = up });
        if (try converting.script(folder, migration.directory, "down.sql")) |down|
            try files.append(arena, .{ .name = try std.fmt.allocPrint(arena, "{s}.down.sql", .{stem}), .data = down });
    }
    if (found.items.len == 0) try converting.problem("no migrations in {s}", .{source});

    if (Io.Dir.cwd().openDir(io, output, .{ .iterate = true })) |directory| {
        var existing = directory;
        defer existing.close(io);
        var held = existing.iterate();
        if (try held.next(io) != null) try converting.problem("{s} is not empty", .{output});
    } else |err| if (err != error.FileNotFound) return err;

    const ok = converting.problems.items.len == 0;
    return .{
        .report = .{
            .ok = ok,
            .migrations = names.items,
            .newest = if (names.items.len == 0) null else names.items[names.items.len - 1],
            .problems = converting.problems.items,
            .warnings = converting.warnings.items,
        },
        .files = if (ok) files.items else &.{},
    };
}
