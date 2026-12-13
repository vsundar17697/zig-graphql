const std = @import("std");

pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub fn digest(secret: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(secret, &result, .{});
    return result;
}

/// The admin secrets accepted now. More than one only while rotating.
pub const Secrets = struct {
    digests: [max]Digest = undefined,
    count: usize = 0,

    pub const max = 4;

    /// `one` is PG_GQL_ADMIN_SECRET, `several` the comma-separated
    /// PG_GQL_ADMIN_SECRETS. Null when neither is set.
    pub fn parse(one: ?[]const u8, several: ?[]const u8) !?Secrets {
        if (one != null and several != null) return error.ConflictingAdminSecrets;
        var out: Secrets = .{};
        if (one) |secret| {
            try out.add(secret);
        } else if (several) |list| {
            var secrets = std.mem.splitScalar(u8, list, ',');
            while (secrets.next()) |secret| try out.add(secret);
        } else return null;
        return out;
    }

    fn add(self: *Secrets, secret: []const u8) !void {
        if (secret.len == 0) return error.EmptyAdminSecret;
        if (self.count == max) return error.TooManyAdminSecrets;
        self.digests[self.count] = digest(secret);
        self.count += 1;
    }

    fn accepts(self: Secrets, candidate: []const u8) bool {
        const hash = digest(candidate);
        var found = false;
        // Every one is compared, so timing does not say which matched.
        for (self.digests[0..self.count]) |expected| {
            if (std.crypto.timing_safe.eql(Digest, hash, expected)) found = true;
        }
        return found;
    }
};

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

    pub fn authenticate(self: Credentials, expected: ?Secrets) bool {
        if (self.duplicate) return false;
        if (expected) |secrets| {
            const candidate = self.secret orelse return false;
            if (!secrets.accepts(candidate)) return false;
        }
        return true;
    }
};

test "admin authentication rejects missing, incorrect and duplicate credentials" {
    const expected = (try Secrets.parse("fixture", null)).?;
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

test "rotation accepts each listed admin secret and nothing else" {
    const rotating = (try Secrets.parse(null, "new-secret,old-secret")).?;
    for ([_][]const u8{ "new-secret", "old-secret" }) |secret| {
        try std.testing.expect((Credentials{ .secret = secret }).authenticate(rotating));
    }
    try std.testing.expect(!(Credentials{ .secret = "new-secret,old-secret" }).authenticate(rotating));
    try std.testing.expectError(error.ConflictingAdminSecrets, Secrets.parse("a", "b"));
    try std.testing.expectError(error.EmptyAdminSecret, Secrets.parse(null, "a,"));
    try std.testing.expectError(error.TooManyAdminSecrets, Secrets.parse(null, "a,b,c,d,e"));
    try std.testing.expectEqual(@as(?Secrets, null), try Secrets.parse(null, null));
}
