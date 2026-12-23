//! Answers kept for a while: query results for one revision, and what an
//! authentication hook said. Each process keeps its own. See
//! docs/decisions/0025.

const std = @import("std");

pub const Key = [32]u8;

const Entry = struct { value: []const u8, expires_ms: i64 };

/// Bounded by the bytes of what it keeps. When full, any entry may go.
pub const Cache = struct {
    gpa: std.mem.Allocator,
    max_bytes: usize = 16 * 1024 * 1024,
    /// One value may take no more than this.
    max_entry: usize = 1024 * 1024,
    mutex: std.Io.Mutex = .init,
    entries: std.AutoArrayHashMapUnmanaged(Key, Entry) = .empty,
    bytes: usize = 0,

    /// The value, if one is kept and has not expired, as the caller's copy.
    pub fn get(self: *Cache, io: std.Io, arena: std.mem.Allocator, key: Key, now_ms: i64) !?[]const u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const found = self.entries.get(key) orelse return null;
        if (found.expires_ms <= now_ms) {
            self.remove(key);
            return null;
        }
        return try arena.dupe(u8, found.value);
    }

    /// Keeping is never required, so a failure to is not one.
    pub fn put(self: *Cache, io: std.Io, key: Key, value: []const u8, expires_ms: i64) void {
        if (value.len > @min(self.max_entry, self.max_bytes)) return;
        const copy = self.gpa.dupe(u8, value) catch return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.remove(key);
        while (self.bytes + copy.len > self.max_bytes) self.remove(self.entries.keys()[0]);
        self.entries.put(self.gpa, key, .{ .value = copy, .expires_ms = expires_ms }) catch return self.gpa.free(copy);
        self.bytes += copy.len;
    }

    fn remove(self: *Cache, key: Key) void {
        const found = self.entries.fetchSwapRemove(key) orelse return;
        self.bytes -= found.value.value.len;
        self.gpa.free(found.value.value);
    }

    pub fn deinit(self: *Cache) void {
        for (self.entries.values()) |entry| self.gpa.free(entry.value);
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }
};

test "a cache forgets what expired and what does not fit" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cache: Cache = .{ .gpa = std.testing.allocator, .max_bytes = 8, .max_entry = 6 };
    defer cache.deinit();
    const one: Key = @splat(1);
    const two: Key = @splat(2);
    cache.put(io, one, "abcd", 100);
    try std.testing.expectEqualStrings("abcd", (try cache.get(io, a, one, 99)).?);
    try std.testing.expect(try cache.get(io, a, one, 100) == null);
    try std.testing.expectEqual(0, cache.bytes);
    cache.put(io, one, "abcdefg", 100);
    try std.testing.expect(try cache.get(io, a, one, 0) == null);
    cache.put(io, one, "abcde", 100);
    cache.put(io, two, "fghij", 100);
    try std.testing.expect(try cache.get(io, a, one, 0) == null);
    try std.testing.expectEqualStrings("fghij", (try cache.get(io, a, two, 0)).?);
    cache.put(io, two, "k", 100);
    try std.testing.expectEqual(1, cache.bytes);
}
