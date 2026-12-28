//! Why a request cannot run and where in it, said as Hasura v2 says it: a
//! message, a path such as `$.selectionSet.author.args.where`, and a code.

const std = @import("std");

pub const Refusal = struct {
    message: []const u8 = "",
    path: []const u8 = "$",
    code: []const u8 = "validation-failed",

    /// In one line, for whoever has no place for more.
    pub fn format(self: Refusal, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(self.message);
        if (self.path.len > 1) try writer.print(" at {s}", .{self.path});
    }

    /// For whoever outlives the arena it was written in.
    pub fn dupe(self: Refusal, arena: std.mem.Allocator) std.mem.Allocator.Error!Refusal {
        return .{ .message = try arena.dupe(u8, self.message), .path = try arena.dupe(u8, self.path), .code = self.code };
    }
};

/// A step into a request, on the stack of the walk that took it: only a
/// refusal writes the path out.
pub const Place = struct {
    above: ?*const Place = null,
    step: union(enum) { name: []const u8, index: usize } = .{ .name = "$" },

    pub fn field(self: *const Place, name: []const u8) Place {
        return .{ .above = self, .step = .{ .name = name } };
    }

    pub fn item(self: *const Place, index: usize) Place {
        return .{ .above = self, .step = .{ .index = index } };
    }

    pub fn format(self: Place, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.above) |above| try above.format(writer);
        switch (self.step) {
            .name => |name| {
                if (self.above != null) try writer.writeByte('.');
                try writer.writeAll(name);
            },
            .index => |index| try writer.print("[{d}]", .{index}),
        }
    }
};

/// Where a walk puts its reason, if its caller wants one.
pub const Reasons = struct {
    arena: std.mem.Allocator,
    into: ?*Refusal = null,

    /// For whoever does not ask.
    pub const none: Reasons = .{ .arena = std.mem.Allocator.failing };

    /// `err`, with why and where.
    pub fn refuse(self: Reasons, err: anytype, at: *const Place, comptime format: []const u8, args: anytype) (@TypeOf(err) || std.mem.Allocator.Error) {
        const refusal = self.into orelse return err;
        refusal.* = .{
            .message = try std.fmt.allocPrint(self.arena, format, args),
            .path = try std.fmt.allocPrint(self.arena, "{f}", .{at.*}),
        };
        return err;
    }
};

test "a place is written as the steps to it" {
    const root: Place = .{};
    const args = root.field("args");
    const list = args.field("order_by");
    const first = list.item(0);
    const name = first.field("name");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var refusal: Refusal = .{};
    const reasons: Reasons = .{ .arena = arena.allocator(), .into = &refusal };
    try std.testing.expectEqual(error.Wrong, reasons.refuse(error.Wrong, &name, "not '{s}'", .{"up"}));
    try std.testing.expectEqualStrings("$.args.order_by[0].name", refusal.path);
    try std.testing.expectEqualStrings("not 'up'", refusal.message);
    try std.testing.expectFmt("not 'up' at $.args.order_by[0].name", "{f}", .{refusal});
    try std.testing.expectFmt("no such thing", "{f}", .{Refusal{ .message = "no such thing" }});
    try std.testing.expectEqual(error.Wrong, Reasons.none.refuse(error.Wrong, &root, "", .{}));
}
