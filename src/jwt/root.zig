//! Verification of signed tokens (RFC 7519) for one issuer and audience, by a
//! shared HS256 key or the asymmetric keys of a JWK set, never both.
const std = @import("std");
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Decoder = std.base64.url_safe_no_pad.Decoder;
pub const jwks = @import("jwks.zig");

pub const max_token = 8192;

pub const Config = struct {
    /// The shared key, for HS256.
    key: []const u8 = "",
    /// Set instead of `key` for the algorithms of `jwks.Algorithm`.
    keys: ?*jwks.Store = null,
    issuer: []const u8,
    audience: []const u8,
    /// The claim that names the audience: `client_id` or `azp` for access
    /// tokens that carry no `aud` of the application's.
    audience_claim: []const u8 = "aud",
    /// How far the issuer's clock may differ from this one.
    skew_seconds: u32 = 0,
};

pub const Error = std.mem.Allocator.Error || error{InvalidToken};

/// The issuer a token names, not verified: only for choosing whose keys to
/// verify it with.
pub fn unverifiedIssuer(arena: std.mem.Allocator, token: []const u8) Error![]const u8 {
    if (token.len > max_token) return error.InvalidToken;
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next();
    return stringField(try decodeObject(arena, parts.next() orelse return error.InvalidToken), "iss");
}

/// The claims of a token signed for this audience and good at `now`,
/// in seconds since 1970. They borrow from `arena`.
pub fn verify(arena: std.mem.Allocator, config: Config, token: []const u8, now: i64) Error!std.json.ObjectMap {
    if (token.len > max_token) return error.InvalidToken;
    var parts = std.mem.splitScalar(u8, token, '.');
    const header_segment = parts.next().?;
    const payload_segment = parts.next() orelse return error.InvalidToken;
    const signature_segment = parts.next() orelse return error.InvalidToken;
    if (parts.next() != null) return error.InvalidToken;

    const header = try decodeObject(arena, header_segment);
    const alg = try stringField(header, "alg");
    if (header.contains("crit") or header.contains("b64")) return error.InvalidToken;
    const signed = token[0 .. header_segment.len + 1 + payload_segment.len];
    var signature: [512]u8 = undefined;
    const length = Decoder.calcSizeForSlice(signature_segment) catch return error.InvalidToken;
    if (length > signature.len) return error.InvalidToken;
    Decoder.decode(signature[0..length], signature_segment) catch return error.InvalidToken;

    // The configuration, not the token, decides what kind of key verifies.
    if (config.keys) |store| {
        const algorithm = jwks.Algorithm.parse(alg) orelse return error.InvalidToken;
        const id: ?[]const u8 = if (header.get("kid")) |kid| if (kid == .string) kid.string else return error.InvalidToken else null;
        const key = store.find(id, now) orelse return error.InvalidToken;
        if (!key.verifies(algorithm, signed, signature[0..length])) return error.InvalidToken;
    } else {
        if (!std.mem.eql(u8, alg, "HS256") or config.key.len == 0 or length != Hmac.mac_length) return error.InvalidToken;
        var expected: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&expected, signed, config.key);
        if (!std.crypto.timing_safe.eql([Hmac.mac_length]u8, signature[0..Hmac.mac_length].*, expected)) return error.InvalidToken;
    }

    const payload = try decodeObject(arena, payload_segment);
    if (!std.mem.eql(u8, try stringField(payload, "iss"), config.issuer)) return error.InvalidToken;
    if (!matchesAudience(payload.get(config.audience_claim) orelse return error.InvalidToken, config.audience))
        return error.InvalidToken;
    const expiration = payload.get("exp") orelse return error.InvalidToken;
    if (expiration != .integer or expiration.integer <= now - config.skew_seconds) return error.InvalidToken;
    if (payload.get("nbf")) |nbf| {
        if (nbf != .integer or nbf.integer > now + config.skew_seconds) return error.InvalidToken;
    }
    return payload;
}

fn matchesAudience(aud: std.json.Value, expected: []const u8) bool {
    switch (aud) {
        .string => |value| return std.mem.eql(u8, value, expected),
        .array => |values| {
            var matched = false;
            for (values.items) |audience| {
                if (audience != .string) return false;
                matched = matched or std.mem.eql(u8, audience.string, expected);
            }
            return matched;
        },
        else => return false,
    }
}

fn decodeObject(arena: std.mem.Allocator, segment: []const u8) Error!std.json.ObjectMap {
    const len = Decoder.calcSizeForSlice(segment) catch return error.InvalidToken;
    const decoded = try arena.alloc(u8, len);
    Decoder.decode(decoded, segment) catch return error.InvalidToken;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, decoded, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidToken,
    };
    if (value != .object) return error.InvalidToken;
    return value.object;
}

/// A claim that must be a string and not empty.
pub fn stringField(object: std.json.ObjectMap, name: []const u8) Error![]const u8 {
    const value = object.get(name) orelse return error.InvalidToken;
    return if (value == .string and value.string.len != 0) value.string else error.InvalidToken;
}

fn signTestToken(arena: std.mem.Allocator, header: []const u8, payload: []const u8, key: []const u8) ![]const u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const h = encoder.encode(try arena.alloc(u8, encoder.calcSize(header.len)), header);
    const p = encoder.encode(try arena.alloc(u8, encoder.calcSize(payload.len)), payload);
    const signed = try std.fmt.allocPrint(arena, "{s}.{s}", .{ h, p });
    var signature: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&signature, signed, key);
    const encoded = encoder.encode(try arena.alloc(u8, encoder.calcSize(signature.len)), &signature);
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ signed, encoded });
}

test "a token is bound to its clock, issuer, audience, key and algorithm" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: Config = .{ .key = "fixture-key-for-test-000000000000", .issuer = "fixture", .audience = "zig" };
    const payload =
        \\{"iss":"fixture","aud":["app","zig"],"exp":20,"nbf":10,"sub":"alice"}
    ;
    const token = try signTestToken(a, "{\"alg\":\"HS256\"}", payload, config.key);
    try std.testing.expectEqualStrings("fixture", try unverifiedIssuer(a, token));
    try std.testing.expectEqualStrings("alice", try stringField(try verify(a, config, token, 10), "sub"));
    try std.testing.expectError(error.InvalidToken, verify(a, config, token, 9));
    try std.testing.expectError(error.InvalidToken, verify(a, config, token, 20));
    inline for (.{ "issuer", "audience", "key" }) |field| {
        var different = config;
        @field(different, field) = "other";
        try std.testing.expectError(error.InvalidToken, verify(a, different, token, 10));
    }
    for ([_][]const u8{ "{\"alg\":\"none\"}", "{\"alg\":\"HS256\",\"alg\":\"HS256\"}" }) |header|
        try std.testing.expectError(error.InvalidToken, verify(a, config, try signTestToken(a, header, payload, config.key), 10));
}

test {
    _ = jwks;
}
