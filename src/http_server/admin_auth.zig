const std = @import("std");

pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub fn digest(secret: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(secret, &result, .{});
    return result;
}

pub const Credentials = struct {
    secret: ?[]const u8 = null,
    role: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    duplicate: bool = false,

    pub fn add(self: *Credentials, header: std.http.Header) void {
        const slot = if (std.ascii.eqlIgnoreCase(header.name, "x-hasura-admin-secret"))
            &self.secret
        else if (std.ascii.eqlIgnoreCase(header.name, "x-hasura-role"))
            &self.role
        else if (std.ascii.eqlIgnoreCase(header.name, "authorization"))
            &self.authorization
        else
            return;
        if (slot.* != null) self.duplicate = true;
        slot.* = header.value;
    }

    pub fn authenticate(self: Credentials, expected: ?Digest) bool {
        if (self.duplicate) return false;
        if (expected) |hash| {
            const candidate = self.secret orelse return false;
            if (!std.crypto.timing_safe.eql(Digest, digest(candidate), hash)) return false;
        }
        return true;
    }
};

test "admin authentication rejects missing, incorrect and duplicate credentials" {
    const expected = digest("fixture");
    var credentials: Credentials = .{};
    try std.testing.expect(!credentials.authenticate(expected));
    credentials.add(.{ .name = "X-Hasura-Admin-Secret", .value = "wrong" });
    try std.testing.expect(!credentials.authenticate(expected));
    credentials = .{};
    credentials.add(.{ .name = "X-Hasura-Admin-Secret", .value = "fixture" });
    try std.testing.expect(credentials.authenticate(expected));
    credentials.add(.{ .name = "x-hasura-role", .value = "user" });
    credentials.add(.{ .name = "x-hasura-admin-secret", .value = "fixture" });
    try std.testing.expect(!credentials.authenticate(expected));
}
