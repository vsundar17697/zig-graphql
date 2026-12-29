//! The built console, answered on the management listener under `/console/`.
//! Read whole at start: a request names one of these files or nothing, and
//! never reaches the disk.
const std = @import("std");
const routes = @import("routes.zig");
const startup_policy = @import("startup_policy.zig");

/// What a page of the console may do, though it is only ever our own.
const policy = "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; font-src 'self'; img-src 'self' data:; " ++
    "connect-src http: https:; base-uri 'none'; form-action 'self'; frame-ancestors 'none'";
const max_bytes = 16 * 1024 * 1024;

const File = struct { body: []const u8, media: []const u8 };

pub const Files = struct {
    by_path: std.StringArrayHashMapUnmanaged(File) = .empty,

    /// `a` holds the files as long as the server runs.
    pub fn load(a: std.mem.Allocator, io: std.Io, path: []const u8) !Files {
        var files: Files = .{};
        var directory = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer directory.close(io);
        var walker = try directory.walk(a);
        defer walker.deinit();
        var left: usize = max_bytes;
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const media = mediaOf(entry.path) orelse continue;
            const body = try entry.dir.readFileAlloc(io, entry.basename, a, .limited(left));
            left -= body.len;
            const name = try a.dupe(u8, entry.path);
            std.mem.replaceScalar(u8, name, '\\', '/');
            try files.by_path.put(a, name, .{ .body = body, .media = media });
        }
        if (!files.by_path.contains("index.html")) return error.ConsoleNotBuilt;
        return files;
    }

    /// Answers a request for the console; false where it is for something else.
    pub fn answer(files: *const Files, request: *std.http.Server.Request) !bool {
        const target = request.head.target;
        const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
        if (std.mem.eql(u8, path, "/console")) {
            try routes.respond(request, "", .{ .status = .permanent_redirect, .extra_headers = &.{.{ .name = "location", .value = "/console/" }} });
            return true;
        }
        if (!std.mem.startsWith(u8, path, "/console/")) return false;
        const name = path["/console/".len..];
        const file = files.by_path.get(if (name.len == 0) "index.html" else name) orelse {
            try routes.respondJson(request, "{\"error\":\"not found\"}", .not_found);
            return true;
        };
        if (request.head.method != .GET and request.head.method != .HEAD) {
            try routes.methodNotAllowed(request, "{\"error\":\"method not allowed\"}", "GET, HEAD");
            return true;
        }
        try routes.respond(request, file.body, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = file.media },
                // The name of an asset changes with what it holds.
                .{ .name = "cache-control", .value = if (std.mem.startsWith(u8, name, "assets/")) "public, max-age=31536000, immutable" else "no-cache" },
                .{ .name = "content-security-policy", .value = policy },
                .{ .name = "x-content-type-options", .value = "nosniff" },
                .{ .name = "referrer-policy", .value = "no-referrer" },
            },
        });
        return true;
    }
};

fn mediaOf(path: []const u8) ?[]const u8 {
    const known = [_][2][]const u8{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".svg", "image/svg+xml" },
        // The licences of what the console is made from.
        .{ ".txt", "text/plain; charset=utf-8" },
        .{ ".woff2", "font/woff2" },
    };
    for (known) |each| if (std.mem.endsWith(u8, path, each[0])) return each[1];
    return null;
}

/// The page's own origin, where it was opened on this machine or through a
/// tunnel to it. Any other name in Host may be one an attacker pointed here.
pub fn ownOrigin(request: *const std.http.Server.Request, buffer: *[startup_policy.max_origin]u8) ?[]const u8 {
    if (!routes.loopbackHost(request)) return null;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "host")) return std.fmt.bufPrint(buffer, "http://{s}", .{header.value}) catch null;
    }
    return null;
}

test "only a built console is served, and only what a page needs of it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    try std.testing.expectError(error.ConsoleNotBuilt, Files.load(arena.allocator(), io, path));
    try tmp.dir.createDirPath(io, "assets");
    for ([_][]const u8{ "index.html", "assets/a.js", "assets/a.js.map" }) |name|
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = name });
    const files = try Files.load(arena.allocator(), io, path);
    try std.testing.expectEqual(2, files.by_path.count());
    try std.testing.expectEqualStrings("assets/a.js", files.by_path.get("assets/a.js").?.body);
}
