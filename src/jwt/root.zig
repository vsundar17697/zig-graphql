//! Verification of signed tokens (RFC 7519) for one issuer and audience, by a
//! shared HS256 key or the asymmetric keys of a JWK set, never both.
const std = @import("std");
const json = @import("json");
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

/// Which check a token failed, so that its bearer can be told.
pub const Refusal = error{
    MalformedToken,
    /// By no key configured, or under an algorithm it is not for.
    WrongSignature,
    WrongIssuer,
    WrongAudience,
    TokenExpired,
    /// It does not say when it expires, and a token must here.
    NoExpiry,
    TokenNotYetValid,
};

pub const Error = std.mem.Allocator.Error || Refusal;

/// The issuer a token names, not verified: only for choosing whose keys to
/// verify it with.
pub fn unverifiedIssuer(arena: std.mem.Allocator, token: []const u8) Error![]const u8 {
    if (token.len > max_token) return error.MalformedToken;
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next();
    return stringField(try decodeObject(arena, parts.next() orelse return error.MalformedToken), "iss") orelse error.WrongIssuer;
}

/// The claims of a token signed for this audience and good at `now`,
/// in seconds since 1970. They borrow from `arena`.
pub fn verify(arena: std.mem.Allocator, config: Config, token: []const u8, now: i64) Error!std.json.ObjectMap {
    if (token.len > max_token) return error.MalformedToken;
    var parts = std.mem.splitScalar(u8, token, '.');
    const header_segment = parts.next().?;
    const payload_segment = parts.next() orelse return error.MalformedToken;
    const signature_segment = parts.next() orelse return error.MalformedToken;
    if (parts.next() != null) return error.MalformedToken;

    const header = try decodeObject(arena, header_segment);
    const alg = stringField(header, "alg") orelse return error.MalformedToken;
    if (header.contains("crit") or header.contains("b64")) return error.MalformedToken;
    const signed = token[0 .. header_segment.len + 1 + payload_segment.len];
    var signature: [512]u8 = undefined;
    const length = Decoder.calcSizeForSlice(signature_segment) catch return error.MalformedToken;
    if (length > signature.len) return error.WrongSignature;
    Decoder.decode(signature[0..length], signature_segment) catch return error.MalformedToken;

    // The configuration, not the token, decides what kind of key verifies.
    if (config.keys) |store| {
        const algorithm = jwks.Algorithm.parse(alg) orelse return error.WrongSignature;
        const id: ?[]const u8 = if (header.get("kid")) |kid| if (kid == .string) kid.string else return error.MalformedToken else null;
        const key = store.find(id, now) orelse return error.WrongSignature;
        if (!key.verifies(algorithm, signed, signature[0..length])) return error.WrongSignature;
    } else {
        if (!std.mem.eql(u8, alg, "HS256") or config.key.len == 0 or length != Hmac.mac_length) return error.WrongSignature;
        var expected: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&expected, signed, config.key);
        if (!std.crypto.timing_safe.eql([Hmac.mac_length]u8, signature[0..Hmac.mac_length].*, expected)) return error.WrongSignature;
    }

    const payload = try decodeObject(arena, payload_segment);
    if (!std.mem.eql(u8, stringField(payload, "iss") orelse return error.WrongIssuer, config.issuer)) return error.WrongIssuer;
    if (!matchesAudience(payload.get(config.audience_claim) orelse return error.WrongAudience, config.audience))
        return error.WrongAudience;
    if ((expiry(payload) orelse return error.NoExpiry) <= now - config.skew_seconds) return error.TokenExpired;
    if (payload.get("nbf")) |nbf| {
        if ((seconds(nbf) orelse return error.MalformedToken) > now + config.skew_seconds) return error.TokenNotYetValid;
    }
    return payload;
}

/// When a token stops being good, in seconds since 1970.
pub fn expiry(payload: std.json.ObjectMap) ?i64 {
    return seconds(payload.get("exp") orelse return null);
}

/// A time as RFC 7519 writes it: a number of seconds that may have a fraction.
fn seconds(claim: std.json.Value) ?i64 {
    const value = switch (claim) {
        .integer => |whole| return whole,
        .float => |value| value,
        // Microseconds are a digit more than a double keeps for certain.
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        else => return null,
    };
    return if (@abs(value) < 1 << 53) @floor(value) else null;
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
    const len = Decoder.calcSizeForSlice(segment) catch return error.MalformedToken;
    const decoded = try arena.alloc(u8, len);
    Decoder.decode(decoded, segment) catch return error.MalformedToken;
    const value = json.parse(arena, decoded) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedToken,
    };
    if (value != .object) return error.MalformedToken;
    return value.object;
}

/// A claim that is a string and not empty.
pub fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string and value.string.len != 0) value.string else null;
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
    try std.testing.expectEqualStrings("alice", stringField(try verify(a, config, token, 10), "sub").?);
    try std.testing.expectError(error.TokenNotYetValid, verify(a, config, token, 9));
    try std.testing.expectError(error.TokenExpired, verify(a, config, token, 20));
    inline for (.{ .{ "issuer", error.WrongIssuer }, .{ "audience", error.WrongAudience }, .{ "key", error.WrongSignature } }) |case| {
        var different = config;
        @field(different, case[0]) = "other";
        try std.testing.expectError(case[1], verify(a, different, token, 10));
    }
    for ([_][]const u8{ "", "a.b", "a.b.c", "a.b.c.d", token[0 .. token.len - 1], try std.mem.concat(a, u8, &.{ token, "." }) }) |malformed|
        try std.testing.expectError(error.MalformedToken, verify(a, config, malformed, 10));
    for ([_]struct { []const u8, Error }{
        .{ "{\"alg\":\"none\"}", error.WrongSignature },
        .{ "{\"alg\":\"HS256\",\"alg\":\"HS256\"}", error.MalformedToken },
        .{ "{\"alg\":\"HS256\",\"crit\":[]}", error.MalformedToken },
    }) |case| try std.testing.expectError(case[1], verify(a, config, try signTestToken(a, case[0], payload, config.key), 10));
}

test "a token's times may have a fraction, and it must expire" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: Config = .{ .key = "fixture-key-for-test-000000000000", .issuer = "fixture", .audience = "zig" };
    for ([_]struct { []const u8, ?Error }{
        .{ "\"exp\":10.5,\"nbf\":9.5", null },
        .{ "\"exp\":1735689600.123456,\"nbf\":9.12345678901234567", null },
        .{ "\"exp\":9.5", error.TokenExpired },
        .{ "\"exp\":20,\"nbf\":10.5", error.TokenNotYetValid },
        .{ "\"exp\":20,\"nbf\":\"9\"", error.MalformedToken },
        .{ "\"exp\":1e300", error.NoExpiry },
        .{ "\"exp\":\"20\"", error.NoExpiry },
        .{ "\"exp\":null", error.NoExpiry },
        .{ "\"nbf\":9", error.NoExpiry },
    }) |case| {
        const payload = try std.fmt.allocPrint(a, "{{\"iss\":\"fixture\",\"aud\":\"zig\",{s}}}", .{case[0]});
        const found = verify(a, config, try signTestToken(a, "{\"alg\":\"HS256\"}", payload, config.key), 9);
        if (case[1]) |refused| try std.testing.expectError(refused, found) else _ = try found;
    }
}

test {
    _ = jwks;
}
