//! The public keys that sign tokens, from a JWK set. A background refresh
//! replaces them, so no request waits on the provider.
const std = @import("std");
const Decoder = std.base64.url_safe_no_pad.Decoder;
const outbound = @import("outbound.zig");
const rsa = std.crypto.Certificate.rsa;
const Es256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;

pub const max_keys = 16;
pub const max_document = 64 * 1024;
/// Keys that could not be refreshed for this long are no longer trusted.
pub const max_stale_seconds = 3600;

pub const Algorithm = enum { RS256, RS384, RS512, ES256 };

pub const Key = struct {
    id_buffer: [128]u8 = undefined,
    id_len: usize = 0,
    kind: enum { rsa, p256 } = .rsa,
    /// An RSA modulus, or an uncompressed P-256 point.
    material: [512]u8 = undefined,
    material_len: usize = 0,
    exponent: [4]u8 = undefined,
    exponent_len: usize = 0,
    /// The one algorithm the set allows for this key, when it says.
    algorithm: ?Algorithm = null,

    pub fn id(self: *const Key) []const u8 {
        return self.id_buffer[0..self.id_len];
    }

    pub fn verifies(self: *const Key, algorithm: Algorithm, message: []const u8, signature: []const u8) bool {
        if (self.algorithm) |only| if (only != algorithm) return false;
        const material = self.material[0..self.material_len];
        if (algorithm == .ES256) {
            if (self.kind != .p256 or signature.len != Es256.Signature.encoded_length) return false;
            const public = Es256.PublicKey.fromSec1(material) catch return false;
            Es256.Signature.fromBytes(signature[0..Es256.Signature.encoded_length].*).verify(message, public) catch return false;
            return true;
        }
        if (self.kind != .rsa or signature.len != material.len) return false;
        const public = rsa.PublicKey.fromBytes(self.exponent[0..self.exponent_len], material) catch return false;
        const sha2 = std.crypto.hash.sha2;
        return switch (material.len) {
            inline 256, 384, 512 => |length| switch (algorithm) {
                .RS256 => verifyRsa(length, signature, message, public, sha2.Sha256),
                .RS384 => verifyRsa(length, signature, message, public, sha2.Sha384),
                .RS512 => verifyRsa(length, signature, message, public, sha2.Sha512),
                .ES256 => false,
            },
            else => false,
        };
    }
};

fn verifyRsa(comptime length: usize, signature: []const u8, message: []const u8, public: rsa.PublicKey, comptime Hash: type) bool {
    rsa.PKCS1v1_5Signature.verify(length, signature[0..length], message, public, Hash) catch return false;
    return true;
}

pub const Keys = struct {
    items: [max_keys]Key = undefined,
    count: usize = 0,

    /// The key a token names. A token without `kid` needs a set of one.
    pub fn find(self: *const Keys, id: ?[]const u8) ?Key {
        const wanted = id orelse return if (self.count == 1) self.items[0] else null;
        for (self.items[0..self.count]) |*key| if (std.mem.eql(u8, key.id(), wanted)) return key.*;
        return null;
    }
};

const Jwk = struct {
    kty: []const u8,
    kid: []const u8 = "",
    use: ?[]const u8 = null,
    alg: ?[]const u8 = null,
    crv: ?[]const u8 = null,
    n: ?[]const u8 = null,
    e: ?[]const u8 = null,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
};

fn decode(out: []u8, text: []const u8) !usize {
    const length = try Decoder.calcSizeForSlice(text);
    if (length > out.len) return error.InvalidJwkSet;
    try Decoder.decode(out[0..length], text);
    return length;
}

/// Signing keys of a supported kind; others in the set are skipped. A set with
/// none, or with two of one name, is refused.
pub fn parse(arena: std.mem.Allocator, document: []const u8) !Keys {
    const set = std.json.parseFromSliceLeaky(struct { keys: []const Jwk }, arena, document, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidJwkSet;
    var keys: Keys = .{};
    for (set.keys) |jwk| {
        if (jwk.use) |use| if (!std.mem.eql(u8, use, "sig")) continue;
        var key: Key = .{};
        if (jwk.alg) |name| key.algorithm = std.meta.stringToEnum(Algorithm, name) orelse continue;
        if (std.mem.eql(u8, jwk.kty, "RSA")) {
            key.material_len = try decode(&key.material, jwk.n orelse return error.InvalidJwkSet);
            key.exponent_len = try decode(&key.exponent, jwk.e orelse return error.InvalidJwkSet);
            // Smaller keys are not accepted.
            if (key.material_len < 256) return error.InvalidJwkSet;
        } else if (std.mem.eql(u8, jwk.kty, "EC") and std.mem.eql(u8, jwk.crv orelse "", "P-256")) {
            key.kind = .p256;
            key.material[0] = 4;
            if (try decode(key.material[1..33], jwk.x orelse return error.InvalidJwkSet) != 32) return error.InvalidJwkSet;
            if (try decode(key.material[33..65], jwk.y orelse return error.InvalidJwkSet) != 32) return error.InvalidJwkSet;
            key.material_len = 65;
        } else continue;
        if (jwk.kid.len > key.id_buffer.len or keys.count == max_keys or
            (keys.count != 0 and keys.find(jwk.kid) != null)) return error.InvalidJwkSet;
        @memcpy(key.id_buffer[0..jwk.kid.len], jwk.kid);
        key.id_len = jwk.kid.len;
        keys.items[keys.count] = key;
        keys.count += 1;
    }
    if (keys.count == 0) return error.InvalidJwkSet;
    return keys;
}

pub const Source = union(enum) { file: []const u8, url: []const u8 };

pub const Store = struct {
    io: std.Io,
    source: Source,
    mutex: std.Io.Mutex = .init,
    keys: Keys = .{},
    loaded_at: i64 = 0,

    pub fn find(self: *Store, id: ?[]const u8, now: i64) ?Key {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (now - self.loaded_at > max_stale_seconds) return null;
        return self.keys.find(id);
    }

    pub fn replace(self: *Store, keys: Keys, now: i64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.keys = keys;
        self.loaded_at = now;
    }

    /// Reads the set again. A failure leaves the current keys in place.
    pub fn refresh(self: *Store, allocator: std.mem.Allocator) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const document = switch (self.source) {
            .file => |path| try std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(max_document)),
            .url => |url| fetched: {
                const answer = try outbound.fetch(self.io, a, .{ .url = url, .max_body = max_document });
                if (answer.status != .ok) return error.JwkSetUnavailable;
                break :fetched answer.body;
            },
        };
        self.replace(try parse(a, document), std.Io.Clock.real.now(self.io).toSeconds());
    }
};

const test_set =
    \\{"keys":[{"kty":"RSA","kid":"r1","alg":"RS256","use":"sig","n":"oJ98bXSuQCzZ5y4o8Bt-mzxBx23uMGYr22JBHoL6KZE5MTpDRxgR6QA7T4SLS6SjpFkJK79Mg7BrxRbTo2FkaXnf5mkyBbocBAKXmWiO2ZhIRXiKxQKlCpDSFrtj2Sv30AEr3SX9v0fl4v3vyuAxi51F6TKmVnUnpMWe8WokIuSrq2UmPbfemXZVwfSFTuP3sOOPEFuLWVcmiKL-x9gWHU3TH2CLb1jOAhDsAkZcPhnc4cnAQC9Q6zBrbXbuYan-jl5z2jD4oZ6-s4vrFJqTGj0_QQLlCGC-AaezJ2hMm2lSjF8zJTqsEFFl1Q0-8mQQN7e3Rlpbxyl-z2CChkX1UQ","e":"AQAB"},{"kty":"EC","kid":"e1","crv":"P-256","alg":"ES256","x":"BsIHYD0VkouPRKI0RSbXzHEA7X6rCJq51qI6cqZ6X1g","y":"0TnAK_uQLf2QedajE_jqrMglh1LdrQnFBaO4pJQNXBY"}]}
;

test "a JWK set verifies the signatures of its keys and nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const keys = try parse(arena.allocator(), test_set);
    var rs: [256]u8 = undefined;
    try Decoder.decode(&rs, "m-MOAbDBPH7SM7xH94NC0ZspsqwOyjLTdQC0Xvks03xwE9dHE06jbPQkP7yo9c0W_Fk7CRpz1VKecoPhdC-a5e9G1mZBjSvXmu-MWt0JaweCVFB1hEG8lUezVBxPQptLYUZPHeDFOjFZOv3Fq0XLX5Y3aloT2cOQBuUQ4kRSO-8XLM5j_6qCO4wQlfKYw0foSNfMjXbtJ3Rp5VciSNPuHTaQTb0M-9rPDk8tspJmK5Bg7eFP5fvIhII1iW_fx0hny_OJ1RrApnfi0pnMRCvjRAkR0b5u0-irevU2upRnUWcmgCnVQwQ1BV5vgsor-plNJT3Sm2NEHgJnDow5CKontA");
    var es: [64]u8 = undefined;
    try Decoder.decode(&es, "Ct0Cx2RH4g-mPs-LZ__lY-3ixcoTVE-BunfDyhQpkXUH89WyCYocNANZ2bveyOGWrgqRZlUVhBGRr7PXC0ZHqw");
    const rsa_key = keys.find("r1").?;
    const ec_key = keys.find("e1").?;
    try std.testing.expect(rsa_key.verifies(.RS256, "signed message", &rs));
    try std.testing.expect(ec_key.verifies(.ES256, "signed message", &es));
    try std.testing.expect(!rsa_key.verifies(.RS256, "signed messagf", &rs));
    try std.testing.expect(!ec_key.verifies(.ES256, "signed messagf", &es));
    // The key's declared algorithm and kind both bind.
    try std.testing.expect(!rsa_key.verifies(.RS384, "signed message", &rs));
    try std.testing.expect(!rsa_key.verifies(.ES256, "signed message", &es));
    try std.testing.expect(!ec_key.verifies(.RS256, "signed message", &rs));
    try std.testing.expect(keys.find("unknown") == null);
    try std.testing.expect(keys.find(null) == null);
    for ([_][]const u8{ "{}", "{\"keys\":[]}", "{\"keys\":[{\"kty\":\"oct\",\"k\":\"c2VjcmV0\"}]}" }) |document|
        try std.testing.expectError(error.InvalidJwkSet, parse(arena.allocator(), document));

    var store: Store = .{ .io = std.testing.io, .source = .{ .file = "unused" } };
    store.replace(keys, 1000);
    try std.testing.expect(store.find("r1", 1000 + max_stale_seconds) != null);
    try std.testing.expect(store.find("r1", 1001 + max_stale_seconds) == null);
}
