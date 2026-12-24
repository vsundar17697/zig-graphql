//! Which compiled project requests see. A request pins one generation and keeps
//! it to the end. Activation swaps the pointer, and the old generation is freed
//! when its last request lets go. At most two are ever resident.

const std = @import("std");
const engine = @import("root.zig");
const bundle = @import("bundle.zig");

pub const Generation = struct {
    gpa: std.mem.Allocator,
    /// Owns the project and everything it borrows from.
    arena: std.heap.ArenaAllocator,
    project: engine.Project = undefined,
    manifest: bundle.Manifest = undefined,
    /// The role for callers without credentials, when one is configured.
    anonymous: ?*const engine.Role = null,
    /// The metadata it was compiled from; null when tables are tracked by name.
    metadata: ?[]const u8 = null,
    /// Query results, which live and die with the revision that shaped them.
    results: engine.cache.Cache,
    /// The same on every server that serves this revision alike, for a cache they share.
    scope: [32]u8 = @splat(0),
    pins: usize = 0,

    pub fn create(gpa: std.mem.Allocator) !*Generation {
        const self = try gpa.create(Generation);
        self.* = .{ .gpa = gpa, .arena = .init(gpa), .results = .{ .gpa = gpa } };
        return self;
    }

    pub fn destroy(self: *Generation) void {
        self.results.deinit();
        self.arena.deinit();
        self.gpa.destroy(self);
    }
};

pub const Status = struct {
    revision: bundle.Digest,
    /// Requests are still running under an earlier revision.
    draining: bool,
};

pub const PublishError = error{ RevisionConflict, RevisionDraining };

pub const Active = struct {
    mutex: std.Io.Mutex = .init,
    current: *Generation,
    draining: ?*Generation = null,

    pub fn pin(self: *Active, io: std.Io) *Generation {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.current.pins += 1;
        return self.current;
    }

    pub fn unpin(self: *Active, io: std.Io, generation: *Generation) void {
        const finished = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            generation.pins -= 1;
            if (generation.pins != 0 or self.draining != generation) break :blk false;
            self.draining = null;
            break :blk true;
        };
        if (finished) generation.destroy();
    }

    /// Makes `candidate` current if `expected` still names the active revision.
    /// On success this owns it; on failure the caller still does.
    pub fn publish(self: *Active, io: std.Io, candidate: *Generation, expected: []const u8) PublishError!void {
        const finished: ?*Generation = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (!std.mem.eql(u8, &self.current.manifest.bundle, expected)) return error.RevisionConflict;
            if (self.draining != null) return error.RevisionDraining;
            const old = self.current;
            self.current = candidate;
            if (old.pins == 0) break :blk old;
            self.draining = old;
            break :blk null;
        };
        if (finished) |old| old.destroy();
    }

    pub fn status(self: *Active, io: std.Io) Status {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return .{ .revision = self.current.manifest.bundle, .draining = self.draining != null };
    }

    /// Only once no request can pin again.
    pub fn deinit(self: *Active) void {
        if (self.draining) |old| old.destroy();
        self.current.destroy();
    }
};

fn testGeneration(revision: u8) !*Generation {
    const generation = try Generation.create(std.testing.allocator);
    // A real allocation, so a leaked or twice-freed generation is reported.
    _ = try generation.arena.allocator().alloc(u8, 64);
    generation.manifest.bundle = @splat(revision);
    return generation;
}

test "a pinned request keeps its revision, and only one old revision may drain" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const one: bundle.Digest = @splat('1');
    const two: bundle.Digest = @splat('2');

    var active: Active = .{ .current = try testGeneration('1') };
    defer active.deinit();
    const slow = active.pin(io);

    const second = try testGeneration('2');
    try std.testing.expectError(error.RevisionConflict, active.publish(io, second, &two));
    try active.publish(io, second, &one);
    try std.testing.expect(active.status(io).draining);
    try std.testing.expectEqualStrings(&one, &slow.manifest.bundle);
    const fresh = active.pin(io);
    try std.testing.expectEqual(second, fresh);
    active.unpin(io, fresh);

    const third = try testGeneration('3');
    try std.testing.expectError(error.RevisionDraining, active.publish(io, third, &two));
    active.unpin(io, slow);
    try std.testing.expect(!active.status(io).draining);
    try active.publish(io, third, &two);
}
