//! `@cached` answers that servers share through a Redis, which is trusted with
//! nothing: what it holds is sealed, and says itself what it is and until when.
//! See docs/decisions/0039.

const std = @import("std");
const redis = @import("redis.zig");

const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;

pub const Digest = [32]u8;
/// A value here is as large as one a server keeps itself.
pub const max_entry = 1024 * 1024;
const format = "pggql:1:";
const Name = [format.len + 64]u8;
/// The nonce, the tag, and when it expires, which is sealed with the answer.
const overhead = Aead.nonce_length + Aead.tag_length + 8;

/// Two uses, two keys, from the one that is set.
pub const Keys = struct {
    naming: [32]u8,
    sealing: [32]u8,

    pub fn from(secret: []const u8) Keys {
        const root = Hkdf.extract("pg-gql shared cache", secret);
        var keys: Keys = undefined;
        Hkdf.expand(&keys.naming, "name", root);
        Hkdf.expand(&keys.sealing, "seal", root);
        return keys;
    }

    /// Where an answer is. Redis learns nothing of the question from it.
    pub fn name(self: *const Keys, scope: *const Digest, key: *const Digest) Name {
        var hmac: Hmac = .init(&self.naming);
        hmac.update(scope);
        hmac.update(key);
        var digest: Digest = undefined;
        hmac.final(&digest);
        return (format ++ std.fmt.bytesToHex(digest, .lower)).*;
    }

    fn seal(self: *const Keys, out: []u8, at: *const Name, answer: []const u8, expires_ms: i64, nonce: [Aead.nonce_length]u8) void {
        std.debug.assert(out.len == answer.len + overhead);
        const body = out[Aead.nonce_length + Aead.tag_length ..];
        @memcpy(out[0..Aead.nonce_length], &nonce);
        std.mem.writeInt(i64, body[0..8], expires_ms, .little);
        @memcpy(body[8..], answer);
        Aead.encrypt(body, out[Aead.nonce_length..][0..Aead.tag_length], body, at, nonce, self.sealing);
    }

    /// The answer, in `sealed`'s memory, or null if this key did not seal it for
    /// this name. An answer moved to another question's name does not open.
    fn open(self: *const Keys, sealed: []u8, at: *const Name) ?struct { answer: []const u8, expires_ms: i64 } {
        if (sealed.len < overhead) return null;
        const body = sealed[Aead.nonce_length + Aead.tag_length ..];
        Aead.decrypt(body, body, sealed[Aead.nonce_length..][0..Aead.tag_length].*, at, sealed[0..Aead.nonce_length].*, self.sealing) catch return null;
        return .{ .answer = body[8..], .expires_ms = std.mem.readInt(i64, body[0..8], .little) };
    }
};

pub const Found = struct { answer: []const u8, remaining_ms: i64 };

pub const Shared = struct {
    client: redis.Client,
    keys: Keys,
    /// The server's version, its database and its tenant: nothing is another's.
    identity: Digest,
    hits: std.atomic.Value(u64) = .init(0),
    misses: std.atomic.Value(u64) = .init(0),
    /// Read, and not ours: altered, or sealed by another key under this name.
    rejected: std.atomic.Value(u64) = .init(0),

    pub fn get(self: *Shared, io: std.Io, arena: std.mem.Allocator, scope: *const Digest, key: *const Digest) ?Found {
        const at = self.nameOf(scope, key);
        const found = self.look(io, arena, &at);
        _ = (if (found == null) &self.misses else &self.hits).fetchAdd(1, .monotonic);
        return found;
    }

    fn look(self: *Shared, io: std.Io, arena: std.mem.Allocator, at: *const Name) ?Found {
        const held = self.client.get(io, arena, at) orelse return null;
        const opened = self.keys.open(@constCast(held.value), at) orelse {
            _ = self.rejected.fetchAdd(1, .monotonic);
            return null;
        };
        // Redis measures the time left, whatever the servers' clocks say; the sealed
        // time keeps an old answer from being put back with a new one.
        const left = @min(held.remaining_ms, opened.expires_ms -| std.Io.Clock.real.now(io).toMilliseconds());
        if (left <= 0) return null;
        return .{ .answer = opened.answer, .remaining_ms = left };
    }

    pub fn put(self: *Shared, io: std.Io, arena: std.mem.Allocator, scope: *const Digest, key: *const Digest, answer: []const u8, ttl_ms: i64) void {
        if (answer.len > max_entry or !self.client.up.load(.acquire)) return;
        const at = self.nameOf(scope, key);
        const sealed = arena.alloc(u8, answer.len + overhead) catch return;
        var nonce: [Aead.nonce_length]u8 = undefined;
        io.random(&nonce);
        self.keys.seal(sealed, &at, answer, std.Io.Clock.real.now(io).toMilliseconds() + ttl_ms, nonce);
        _ = self.client.put(io, &at, sealed, ttl_ms);
    }

    pub fn render(self: *const Shared, writer: *std.Io.Writer) !void {
        try writer.print(
            \\# TYPE pg_gql_shared_cache_up gauge
            \\pg_gql_shared_cache_up {d}
            \\# TYPE pg_gql_shared_cache_hits_total counter
            \\pg_gql_shared_cache_hits_total {d}
            \\# TYPE pg_gql_shared_cache_misses_total counter
            \\pg_gql_shared_cache_misses_total {d}
            \\# TYPE pg_gql_shared_cache_failures_total counter
            \\pg_gql_shared_cache_failures_total {d}
            \\# TYPE pg_gql_shared_cache_rejected_total counter
            \\pg_gql_shared_cache_rejected_total {d}
            \\
        , .{ @intFromBool(self.client.up.load(.monotonic)), self.hits.load(.monotonic), self.misses.load(.monotonic), self.client.failures.load(.monotonic), self.rejected.load(.monotonic) });
    }

    fn nameOf(self: *const Shared, scope: *const Digest, key: *const Digest) Name {
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        hash.update(&self.identity);
        hash.update(scope);
        var whole: Digest = undefined;
        hash.final(&whole);
        return self.keys.name(&whole, key);
    }
};

test "an answer opens only whole, under its own name and with its own key" {
    const keys: Keys = .from(&@as([32]u8, @splat('a')));
    const scope: Digest = @splat(1);
    const at = keys.name(&scope, &@splat(2));
    var sealed: [5 + overhead]u8 = undefined;
    keys.seal(&sealed, &at, "hello", 77, @splat(9));
    try std.testing.expect(std.mem.indexOf(u8, &sealed, "hello") == null);

    var copy = sealed;
    const opened = keys.open(&copy, &at).?;
    try std.testing.expectEqualStrings("hello", opened.answer);
    try std.testing.expectEqual(77, opened.expires_ms);

    for (0..sealed.len) |index| {
        copy = sealed;
        copy[index] ^= 1;
        try std.testing.expect(keys.open(&copy, &at) == null);
    }
    for (0..sealed.len) |length| {
        copy = sealed;
        try std.testing.expect(keys.open(copy[0..length], &at) == null);
    }
    copy = sealed;
    try std.testing.expect(keys.open(&copy, &keys.name(&scope, &@splat(3))) == null);
    copy = sealed;
    const other: Keys = .from(&@as([32]u8, @splat('b')));
    try std.testing.expect(other.open(&copy, &at) == null);
    try std.testing.expect(!std.mem.eql(u8, &at, &other.name(&scope, &@splat(2))));
    try std.testing.expect(!std.mem.eql(u8, &at, &keys.name(&@splat(2), &scope)));
}
