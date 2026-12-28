//! Reads a Hasura v2 metadata export: one JSON file, or the CLI's directory of
//! YAML files with `!include` references. Both become the same value. Nothing
//! outside the directory is read and no environment variable is resolved.

const std = @import("std");
const yaml = @import("yaml.zig");
const Value = std.json.Value;

const max_file = @import("schema").metadata.max_bytes;
const max_total = 2 * max_file;
const max_include_depth = 16;

pub const Failure = struct { file: []const u8 = "", line: usize = 0, reason: []const u8 = "" };

pub const Error = std.mem.Allocator.Error || error{InvalidBundle};

pub const Bundle = struct {
    metadata: Value,
    /// Files in the directory that nothing reads.
    unread: []const []const u8 = &.{},
    /// Each remote service's schema, by its name. An export does not carry them.
    remote_sdls: Files = .empty,
};

/// The files of a directory bundle, by path relative to it.
pub const Files = std.StringArrayHashMapUnmanaged([]const u8);

const Loader = struct {
    arena: std.mem.Allocator,
    files: *const Files,
    read: std.StringHashMapUnmanaged(void) = .empty,
    open: std.ArrayListUnmanaged([]const u8) = .empty,
    failure: *Failure,
    included: usize = 0,

    fn fail(self: *Loader, name: []const u8, line: usize, reason: []const u8) Error {
        self.failure.* = .{ .file = name, .line = line, .reason = reason };
        return error.InvalidBundle;
    }

    fn file(self: *Loader, path: []const u8) Error!Value {
        for (self.open.items) |parent|
            if (std.mem.eql(u8, parent, path)) return self.fail(path, 0, "include cycle");
        if (self.open.items.len >= max_include_depth) return self.fail(path, 0, "includes nested too deeply");
        const text = self.files.get(path) orelse return self.fail(path, 0, "missing file");
        // Repeated includes are legitimate; repeated expansion is bounded.
        self.included += text.len;
        if (self.included > max_total) return self.fail(path, 0, "includes expand too far");
        try self.read.put(self.arena, path, {});
        var diagnostic: yaml.Diagnostic = .{};
        const value = yaml.parse(self.arena, text, &diagnostic) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidYaml => return self.fail(path, diagnostic.line, diagnostic.reason),
        };
        try self.open.append(self.arena, path);
        defer _ = self.open.pop();
        return self.expand(value, path);
    }

    fn expand(self: *Loader, value: Value, from: []const u8) Error!Value {
        switch (value) {
            .string => |text| {
                if (!std.mem.startsWith(u8, text, "!include ")) return value;
                return self.file(try self.resolve(from, std.mem.trim(u8, text["!include ".len..], " ")));
            },
            .array => |items| {
                var out = std.json.Array.init(self.arena);
                for (items.items) |item| try out.append(try self.expand(item, from));
                return .{ .array = out };
            },
            .object => |object| {
                var out: std.json.ObjectMap = .empty;
                for (object.keys(), object.values()) |key, item| try out.put(self.arena, key, try self.expand(item, from));
                return .{ .object = out };
            },
            else => return value,
        }
    }

    fn resolve(self: *Loader, from: []const u8, target: []const u8) Error![]const u8 {
        if (target.len == 0 or target[0] == '/' or std.mem.indexOfScalar(u8, target, '\\') != null)
            return self.fail(from, 0, "include path must be relative");
        var parts: std.ArrayListUnmanaged([]const u8) = .empty;
        if (std.fs.path.dirnamePosix(from)) |directory| try parts.append(self.arena, directory);
        var segments = std.mem.splitScalar(u8, target, '/');
        while (segments.next()) |segment| {
            if (std.mem.eql(u8, segment, "..")) return self.fail(from, 0, "include path leaves its directory");
            if (segment.len != 0 and !std.mem.eql(u8, segment, ".")) try parts.append(self.arena, segment);
        }
        return std.mem.join(self.arena, "/", parts.items);
    }
};

/// Assembles a directory bundle already read into `files`.
pub fn assemble(arena: std.mem.Allocator, files: *const Files, failure: *Failure) Error!Bundle {
    var loader: Loader = .{ .arena = arena, .files = files, .failure = failure };
    var metadata: std.json.ObjectMap = .empty;

    const version = try loader.file("version.yaml");
    if (version != .object or version.object.count() != 1 or version.object.get("version") == null)
        return loader.fail("version.yaml", 0, "expected only a version");
    try metadata.put(arena, "version", version.object.get("version").?);
    try metadata.put(arena, "sources", try loader.file("databases/databases.yaml"));

    // Every other top-level file contributes the metadata key it is named for.
    for (files.keys()) |path| {
        if (std.mem.indexOfScalar(u8, path, '/') != null or std.mem.eql(u8, path, "version.yaml")) continue;
        if (std.mem.eql(u8, path, "actions.graphql")) {
            try loader.read.put(arena, path, {});
            if (std.mem.trim(u8, files.get(path).?, " \r\n\t").len != 0)
                try metadata.put(arena, "action_types_sdl", .{ .string = files.get(path).? });
            continue;
        }
        if (!std.mem.endsWith(u8, path, ".yaml")) continue;
        const value = try loader.file(path);
        const name = path[0 .. path.len - ".yaml".len];
        // actions.yaml holds two keys.
        if (std.mem.eql(u8, name, "actions") and value == .object) {
            for (value.object.keys(), value.object.values()) |key, item| try metadata.put(arena, key, item);
        } else try metadata.put(arena, name, value);
    }

    var unread: std.ArrayListUnmanaged([]const u8) = .empty;
    for (files.keys()) |path| if (!loader.read.contains(path)) try unread.append(arena, path);
    return .{ .metadata = .{ .object = metadata }, .unread = unread.items };
}

pub fn parseJson(arena: std.mem.Allocator, text: []const u8, failure: *Failure) Error!Bundle {
    var value = std.json.parseFromSliceLeaky(Value, arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            failure.* = .{ .reason = "invalid JSON or duplicate key" };
            return error.InvalidBundle;
        },
    };
    // The `export_metadata` API wraps the document.
    if (value == .object and value.object.count() == 2 and value.object.contains("resource_version")) {
        if (value.object.get("metadata")) |inner| value = inner;
    }
    return .{ .metadata = value };
}

/// Loads a `.json` file or a metadata directory.
pub fn load(arena: std.mem.Allocator, io: std.Io, path: []const u8, failure: *Failure) !Bundle {
    const cwd = std.Io.Dir.cwd();
    if (std.mem.endsWith(u8, path, ".json"))
        return parseJson(arena, try cwd.readFileAlloc(io, path, arena, .limited(max_file)), failure);

    var directory = try cwd.openDir(io, path, .{ .iterate = true });
    defer directory.close(io);
    var walker = try directory.walk(arena);
    var files: Files = .empty;
    var total: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        // A link could name anything on the host.
        if (entry.kind != .file) {
            failure.* = .{ .file = try arena.dupe(u8, entry.path), .reason = "not a regular file" };
            return error.InvalidBundle;
        }
        const text = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(max_file));
        total += text.len;
        if (total > max_total) {
            failure.* = .{ .reason = "bundle too large" };
            return error.InvalidBundle;
        }
        try files.put(arena, try arena.dupe(u8, entry.path), text);
    }
    // Directory order is not stable across systems.
    const Sort = struct {
        keys: []const []const u8,
        pub fn lessThan(self: @This(), a: usize, b: usize) bool {
            return std.mem.lessThan(u8, self.keys[a], self.keys[b]);
        }
    };
    files.sort(Sort{ .keys = files.keys() });
    return assemble(arena, &files, failure);
}

fn testAssemble(arena: std.mem.Allocator, extra: []const [2][]const u8, failure: *Failure) Error!Bundle {
    var files: Files = .empty;
    try files.put(arena, "version.yaml", "version: 3\n");
    try files.put(arena, "databases/databases.yaml", "- name: default\n  tables: '!include default/tables.yaml'\n");
    try files.put(arena, "databases/default/tables.yaml", "- '!include public_a.yaml'\n");
    try files.put(arena, "databases/default/public_a.yaml", "table:\n  name: a\n");
    for (extra) |entry| try files.put(arena, entry[0], entry[1]);
    return assemble(arena, &files, failure);
}

test "includes resolve inside the bundle and nowhere else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};

    const bundle = try testAssemble(arena, &.{ .{ "stray.txt", "x" }, .{ "cron_triggers.yaml", "[]\n" } }, &failure);
    try std.testing.expectEqualStrings(
        "{\"version\":3,\"sources\":[{\"name\":\"default\",\"tables\":[{\"table\":{\"name\":\"a\"}}]}],\"cron_triggers\":[]}",
        try std.json.Stringify.valueAlloc(arena, bundle.metadata, .{}),
    );
    try std.testing.expectEqual(@as(usize, 1), bundle.unread.len);
    try std.testing.expectEqualStrings("stray.txt", bundle.unread[0]);

    for ([_]struct { content: []const u8, reason: []const u8 }{
        .{ .content = "- '!include public_a.yaml'\n- '!include tables.yaml'\n", .reason = "include cycle" },
        .{ .content = "- '!include ../../version.yaml'\n", .reason = "include path leaves its directory" },
        .{ .content = "- '!include /etc/passwd'\n", .reason = "include path must be relative" },
        .{ .content = "- '!include absent.yaml'\n", .reason = "missing file" },
    }) |case| {
        try std.testing.expectError(error.InvalidBundle, testAssemble(arena, &.{.{ "databases/default/tables.yaml", case.content }}, &failure));
        try std.testing.expectEqualStrings(case.reason, failure.reason);
    }
}
