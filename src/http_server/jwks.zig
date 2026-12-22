//! The public keys that sign tokens, from a JWK set. A background refresh
//! replaces them, so no request waits on the provider.
const std = @import("std");
const Decoder = std.base64.url_safe_no_pad.Decoder;
const outbound = @import("outbound.zig");
const rsa = std.crypto.Certificate.rsa;
const Es256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Es384 = std.crypto.sign.ecdsa.EcdsaP384Sha384;
const Ed25519 = std.crypto.sign.Ed25519;

pub const max_keys = 16;
pub const max_document = 64 * 1024;
/// Keys that could not be refreshed for this long are no longer trusted.
pub const max_stale_seconds = 3600;

/// An unknown key name asks for a refresh, at most this often.
pub const min_refresh_seconds = 5;

pub const Algorithm = enum {
    RS256,
    RS384,
    RS512,
    PS256,
    PS384,
    PS512,
    ES256,
    ES384,
    EdDSA,

    pub fn parse(name: []const u8) ?Algorithm {
        // RFC 9864's name for the one curve supported here.
        if (std.mem.eql(u8, name, "Ed25519")) return .EdDSA;
        return std.meta.stringToEnum(Algorithm, name);
    }
};

pub const Key = struct {
    id_buffer: [128]u8 = undefined,
    id_len: usize = 0,
    kind: enum { rsa, p256, p384, ed25519 } = .rsa,
    /// An RSA modulus, an uncompressed curve point, or an Ed25519 key.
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
        switch (algorithm) {
            .ES256 => return self.kind == .p256 and verifyEc(Es256, material, message, signature),
            .ES384 => return self.kind == .p384 and verifyEc(Es384, material, message, signature),
            .EdDSA => {
                if (self.kind != .ed25519 or material.len != Ed25519.PublicKey.encoded_length or
                    signature.len != Ed25519.Signature.encoded_length) return false;
                const public = Ed25519.PublicKey.fromBytes(material[0..Ed25519.PublicKey.encoded_length].*) catch return false;
                Ed25519.Signature.fromBytes(signature[0..Ed25519.Signature.encoded_length].*).verify(message, public) catch return false;
                return true;
            },
            else => {},
        }
        if (self.kind != .rsa or signature.len != material.len) return false;
        const public = rsa.PublicKey.fromBytes(self.exponent[0..self.exponent_len], material) catch return false;
        const sha2 = std.crypto.hash.sha2;
        return switch (material.len) {
            inline 256, 384, 512 => |length| switch (algorithm) {
                .RS256 => verifyRsa(length, signature, message, public, sha2.Sha256),
                .RS384 => verifyRsa(length, signature, message, public, sha2.Sha384),
                .RS512 => verifyRsa(length, signature, message, public, sha2.Sha512),
                .PS256 => self.pssSafe() and verifyPss(length, signature, message, public, sha2.Sha256),
                .PS384 => self.pssSafe() and verifyPss(length, signature, message, public, sha2.Sha384),
                .PS512 => self.pssSafe() and verifyPss(length, signature, message, public, sha2.Sha512),
                .ES256, .ES384, .EdDSA => false,
            },
            else => false,
        };
    }

    /// std checks one byte of the PSS zero padding rather than all of it, which
    /// a small exponent makes forgeable, and asserts the modulus fills its
    /// bytes. Every provider's key has this exponent and a full modulus.
    fn pssSafe(self: *const Key) bool {
        return std.mem.eql(u8, self.exponent[0..self.exponent_len], &.{ 1, 0, 1 }) and self.material[0] & 0x80 != 0;
    }
};

fn verifyEc(comptime Scheme: type, material: []const u8, message: []const u8, signature: []const u8) bool {
    const length = Scheme.Signature.encoded_length;
    if (signature.len != length) return false;
    const public = Scheme.PublicKey.fromSec1(material) catch return false;
    Scheme.Signature.fromBytes(signature[0..length].*).verify(message, public) catch return false;
    return true;
}

fn verifyPss(comptime length: usize, signature: []const u8, message: []const u8, public: rsa.PublicKey, comptime Hash: type) bool {
    rsa.PSSSignature.verify(length, signature[0..length], message, public, Hash) catch return false;
    return true;
}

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
        if (jwk.alg) |name| key.algorithm = Algorithm.parse(name) orelse continue;
        if (std.mem.eql(u8, jwk.kty, "RSA")) {
            key.material_len = try decode(&key.material, jwk.n orelse return error.InvalidJwkSet);
            key.exponent_len = try decode(&key.exponent, jwk.e orelse return error.InvalidJwkSet);
            // Smaller keys are not accepted.
            if (key.material_len < 256) return error.InvalidJwkSet;
        } else if (std.mem.eql(u8, jwk.kty, "EC")) {
            const curve = jwk.crv orelse "";
            key.kind = if (std.mem.eql(u8, curve, "P-256")) .p256 else if (std.mem.eql(u8, curve, "P-384")) .p384 else continue;
            const width: usize = if (key.kind == .p256) 32 else 48;
            key.material[0] = 4;
            if (try decode(key.material[1..][0..width], jwk.x orelse return error.InvalidJwkSet) != width) return error.InvalidJwkSet;
            if (try decode(key.material[1 + width ..][0..width], jwk.y orelse return error.InvalidJwkSet) != width) return error.InvalidJwkSet;
            key.material_len = 1 + 2 * width;
        } else if (std.mem.eql(u8, jwk.kty, "OKP") and std.mem.eql(u8, jwk.crv orelse "", "Ed25519")) {
            key.kind = .ed25519;
            key.material_len = try decode(key.material[0..32], jwk.x orelse return error.InvalidJwkSet);
            if (key.material_len != 32) return error.InvalidJwkSet;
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

pub const Source = union(enum) {
    file: []const u8,
    url: []const u8,
    /// The issuer, whose OpenID Connect discovery document names the set.
    issuer: []const u8,
};

/// The JWK set's URL in the discovery document of `issuer`.
fn discovered(arena: std.mem.Allocator, issuer: []const u8, document: []const u8) ![]const u8 {
    const found = std.json.parseFromSliceLeaky(struct { issuer: []const u8, jwks_uri: []const u8 }, arena, document, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidDiscoveryDocument;
    // As OpenID Connect Discovery 4.3: a document for another issuer is not this one's.
    if (!std.mem.eql(u8, found.issuer, issuer)) return error.IssuerMismatch;
    if (!outbound.secure(found.jwks_uri)) return error.InsecureJwkSetUrl;
    return found.jwks_uri;
}

pub const Store = struct {
    io: std.Io,
    source: Source,
    mutex: std.Io.Mutex = .init,
    keys: Keys = .{},
    loaded_at: i64 = 0,
    /// A token named a key this set lacks: the provider may have rotated.
    wanted: std.atomic.Value(bool) = .init(false),

    pub fn find(self: *Store, id: ?[]const u8, now: i64) ?Key {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (now - self.loaded_at > max_stale_seconds) return null;
        if (self.keys.find(id)) |key| return key;
        if (id != null) self.wanted.store(true, .release);
        return null;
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
            .url => |url| try self.get(a, url),
            .issuer => |issuer| try self.get(a, try discovered(a, issuer, try self.get(a, try std.fmt.allocPrint(
                a,
                "{s}/.well-known/openid-configuration",
                .{std.mem.trimEnd(u8, issuer, "/")},
            )))),
        };
        self.replace(try parse(a, document), std.Io.Clock.real.now(self.io).toSeconds());
    }

    fn get(self: *Store, a: std.mem.Allocator, url: []const u8) ![]const u8 {
        const answer = try outbound.fetch(self.io, a, .{ .url = url, .max_body = max_document });
        return if (answer.status == .ok) answer.body else error.JwkSetUnavailable;
    }
};

test "a discovery document speaks for its own issuer only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const document =
        \\{"issuer":"https://idp.test/","jwks_uri":"https://keys.test/set","other":1}
    ;
    try std.testing.expectEqualStrings("https://keys.test/set", try discovered(a, "https://idp.test/", document));
    try std.testing.expectError(error.IssuerMismatch, discovered(a, "https://idp.test", document));
    try std.testing.expectError(error.InsecureJwkSetUrl, discovered(a, "i",
        \\{"issuer":"i","jwks_uri":"http://keys.test/set"}
    ));
    try std.testing.expectError(error.InvalidDiscoveryDocument, discovered(a, "i", "{}"));
}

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
    try std.testing.expect(!store.wanted.load(.acquire));
    try std.testing.expect(store.find("rotated", 1000) == null and store.wanted.load(.acquire));
    try std.testing.expect(store.find("r1", 1001 + max_stale_seconds) == null);
}

test "PS256, ES384 and EdDSA verify with a key of their kind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const keys = try parse(arena.allocator(),
        \\{"keys":[{"kty":"EC","kid":"e384","crv":"P-384","x":"laspg-aaJKEk-4qn-lSbTeBpxTeWrCmpBuV25yf_PLh9QZ1YvuFEDLmA-8GWJlQw","y":"UFwZXsfq-7iJ1UbG_FNWkuJzARsfDvbtHloHulKLZK6NoGvaYp94WWaMJWq1ZzHm"},{"kty":"OKP","kid":"ed","crv":"Ed25519","alg":"Ed25519","x":"0cy_n0qnpLBp9Q1l2tRa1Jk5DDxZ1HbatsBg3pEhB2k"},{"kty":"RSA","kid":"p65537","n":"rSTPKYTgAIHE0WhPs_Yuho8sRvCHb-bBAN760C0WiKiiUUwBNErhr-6zp-153rbocJro-2bUaX07594mgto2TUHJx2cUVOHZZLgmmqm89LpLf_QuOiwbwbm-gX3SDUkhuy7OZg6DMZLgq9XgHr4Tf7mPCrdiJN4zDl5fvp-5UpE5YtCLAeOQjHaGUhiyVIjgnuNhJ-PwKQfDrtIZMteDcND8AaD3Q4xd5sRxazG-aHCOrNhTtLhMh-PtuGWBJfF9SCb3FB_rhGc7KwZ-T7mLx5sgQLqNJmEFs0Lk-gn76SXf_N2cwFzjj-U5feQg0dRebC1-yT1VsXdsJGEWCWSHOQ","e":"AQAB"},{"kty":"RSA","kid":"p3","n":"vpbkAYv_SuwgkpVSsCiWWMmDIJSYqFwHmlDizpm6vD0SFYviQFZ71v5OEs9zpFFCRhS2HGn_dXEpCZKliTJG5IS4y4ipyxwgovkg5PITdS9yGymR_ROx7cdKMqoyiqH4Vy0RdEIHgBqIQJmhHvAgobx7zO-fWrmnli0mD2tjukkhqg6xSV10dCF1XyKQcBBAb3SyahvpQuFTuARDBHuiyW-UWk1tmHlzFf1Hz6eejflA1Wq5PHW6qGwbhUMT1I0ijfU6wsQ8y05zglxFNWnJ-lXdbPUkWhgiU-svbSeyIoaFHAoLsJhWh-cMG9dKSeRToMwjG5tBWoPM97WY3WFO2w","e":"Aw"},{"kty":"EC","kid":"later","crv":"P-521","x":"AA","y":"AA"}]}
    );
    // The curve this server does not know is passed over.
    try std.testing.expectEqual(4, keys.count);
    const cases = [_]struct { []const u8, Algorithm, []const u8 }{
        .{ "e384", .ES384, "1fXAX6kgDmoT-NXi-CKfH6ed2vMcHD0yNlNQA-Fi2yzJuJgqMKTg2D1-LzFAQQb7XbbK4ECIQAN0idpjZNN64J_BuMymW9EynwPu7NqSLwcpZ-Kjxep6qCXmSFZt9_Hi" },
        .{ "ed", .EdDSA, "YNaYiB5FzimrGjYls4SBI_r9s8H7KP-2Boi0filrUhqL004noG75sK86YYL-wCEKrgpL3Zkak5jDSt9EMOU5DQ" },
        .{ "p65537", .PS256, "hXoZu5EfwNxm5n7XuCWGmycxw0jO02lXIlrOVOhwdFKWjSeJEW41tpRghqOxOQ4CRE9J5WmZnaDy6xPVFtsG6wyZ9gXgCQNVI28RQXRHj6QwXQohn18__G6AqC_lpd1xAerd93b8EXSQH--BWbcVDeG0BA5aKXfA7qkDdevmfbugS3HVMpJKcONxdc1N7krt6PCeMpTpSQNPuL8FfYHjgfujNQWU9yBOtHwd3q47bQelyE4EWbEfDVXD56WqlOPQH46etGMSmy1M91h0EyAuCxdB2UWBh1bEBfNI9Pbf4KcwPOyMoY72kWq78R5o3Zbrerk-Ipxi3Lg52yvfs_HuZw" },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const signature = buffer[0..try decode(&buffer, case[2])];
        for (keys.items[0..keys.count]) |*key| for (std.enums.values(Algorithm)) |algorithm|
            try std.testing.expectEqual(algorithm == case[1] and std.mem.eql(u8, key.id(), case[0]), key.verifies(algorithm, "signed message", signature));
        try std.testing.expect(!keys.find(case[0]).?.verifies(case[1], "signed messagf", signature));
        signature[signature.len / 2] ^= 1;
        try std.testing.expect(!keys.find(case[0]).?.verifies(case[1], "signed message", signature));
    }
    // A sound PSS signature, but by a key whose exponent makes others forgeable.
    var small: [256]u8 = undefined;
    _ = try decode(&small, "NfaWXlZVnkY5RcnZPwHMDxvz5hxbLDHSrpx2y__YJ_AT6nqKkjfzwXMqiPs0BwFE2dZ8ZCB-R4K6qGcbSUHsF81uA8bmOan3F0wv4N5PGbr8TM_YhaJz1szvjgi2MV_K29fBYrdv1O28Yzbn8nzneSeqiLecqNGQjpNmRFQ0Z8DMU1epAfOl5dOiJu93TEmFpVXb46ZwH5YOAO_ZusRF5z0Of816Vd1EFP7--NC5Kv28H1Vn_lenYQbb4Rlo--5wb5TdwiyDfYS6hBBMfrPe7stCBtlDu90g-x3FWuLHpeWWbM_VvU2watOylVM5DJS5DylfWnEjiIty_EOCIg8MCA");
    try std.testing.expect(!keys.find("p3").?.verifies(.PS256, "signed message", &small));
}
