//! Hasura-claims JWT verification. Each configured issuer has a shared HS256
//! key or the asymmetric keys of a JWK set, never both.
const std = @import("std");
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Decoder = std.base64.url_safe_no_pad.Decoder;
pub const layout = @import("claims.zig");
pub const jwks = @import("jwks.zig");

pub const Config = struct {
    /// The shared key, for HS256.
    key: []const u8 = "",
    /// Set instead of `key` for RS256, RS384, RS512 and ES256.
    keys: ?*jwks.Store = null,
    issuer: []const u8,
    audience: []const u8,
    /// Where the session is in the payload.
    claims: layout.Layout = .{ .block = .{} },
};

/// The most issuers one server takes tokens from.
pub const max_providers = 8;

/// One provider as configured, by the `PG_GQL_JWT_*` variables or as an entry
/// of `PG_GQL_JWT_PROVIDERS`.
pub const Written = struct {
    issuer: []const u8,
    audience: []const u8,
    hs256_key: ?[]const u8 = null,
    jwks_url: ?[]const u8 = null,
    jwks_file: ?[]const u8 = null,
    /// As `PG_GQL_JWT_CLAIMS`.
    claims: ?std.json.Value = null,
};

/// The provider whose issuer the token names, not yet verified: only that
/// provider's keys, audience and layout then judge it.
pub fn provider(arena: std.mem.Allocator, providers: []const Config, token: []const u8) Error!*const Config {
    if (providers.len == 1) return &providers[0];
    if (token.len > 8192) return error.InvalidToken;
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next();
    const payload = try decodeObject(arena, parts.next() orelse return error.InvalidToken);
    const issuer = try stringField(payload, "iss");
    for (providers) |*config| {
        if (std.mem.eql(u8, config.issuer, issuer)) return config;
    }
    return error.InvalidToken;
}

pub const Session = struct {
    role: []const u8,
    claims: std.json.ObjectMap,
    subject: ?[]const u8 = null,
};

pub const Error = std.mem.Allocator.Error || error{ InvalidToken, InvalidRole };

/// The claims of a token signed for this audience and good now.
pub fn claims(arena: std.mem.Allocator, config: Config, token: []const u8, now: i64) Error!std.json.ObjectMap {
    if (token.len > 8192) return error.InvalidToken;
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
        const algorithm = std.meta.stringToEnum(jwks.Algorithm, alg) orelse return error.InvalidToken;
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
    if (!matchesAudience(payload.get("aud") orelse return error.InvalidToken, config.audience))
        return error.InvalidToken;
    const expiration = payload.get("exp") orelse return error.InvalidToken;
    if (expiration != .integer or expiration.integer <= now) return error.InvalidToken;
    if (payload.get("nbf")) |nbf| {
        if (nbf != .integer or nbf.integer > now) return error.InvalidToken;
    }
    return payload;
}

pub fn verify(
    arena: std.mem.Allocator,
    config: Config,
    token: []const u8,
    requested_role: ?[]const u8,
    now: i64,
) Error!Session {
    const payload = try claims(arena, config, token, now);
    const session = try layout.session(arena, config.claims, payload);
    const default_role = try stringField(session, "x-hasura-default-role");
    const roles = session.get("x-hasura-allowed-roles") orelse return error.InvalidToken;
    if (roles != .array) return error.InvalidToken;
    const selected = requested_role orelse default_role;
    var selected_allowed = false;
    var default_allowed = false;
    for (roles.array.items) |role| {
        if (role != .string or role.string.len == 0) return error.InvalidToken;
        selected_allowed = selected_allowed or std.mem.eql(u8, role.string, selected);
        default_allowed = default_allowed or std.mem.eql(u8, role.string, default_role);
    }
    if (!default_allowed) return error.InvalidToken;
    if (!selected_allowed or std.mem.eql(u8, selected, "admin")) return error.InvalidRole;

    const subject: ?[]const u8 = if (payload.get("sub")) |value| if (value == .string) value.string else null else null;
    return .{ .role = selected, .claims = session, .subject = subject };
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

fn stringField(object: std.json.ObjectMap, name: []const u8) Error![]const u8 {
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

test "JWT binds clock, issuer, audience, algorithm and permitted roles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: Config = .{
        .key = "fixture-key-for-test-000000000000",
        .issuer = "fixture",
        .audience = "zig",
    };
    const header =
        \\{"alg":"HS256","typ":"JWT"}
    ;
    const payload =
        \\{"iss":"fixture","aud":["app","zig"],"exp":20,"nbf":10,"https://hasura.io/jwt/claims":{
        \\"x-hasura-default-role":"user","x-hasura-allowed-roles":["user","reader","admin"],"x-hasura-user-id":"alice"}}
    ;
    const token = try signTestToken(a, header, payload, config.key);
    const session = try verify(a, config, token, null, 10);
    try std.testing.expectEqualStrings("user", session.role);
    try std.testing.expectEqualStrings("alice", session.claims.get("x-hasura-user-id").?.string);
    try std.testing.expectEqualStrings("reader", (try verify(a, config, token, "reader", 19)).role);
    try std.testing.expectError(error.InvalidRole, verify(a, config, token, "admin", 19));
    try std.testing.expectError(error.InvalidRole, verify(a, config, token, "unlisted", 19));
    try std.testing.expectError(error.InvalidToken, verify(a, config, token, null, 9));
    try std.testing.expectError(error.InvalidToken, verify(a, config, token, null, 20));

    var different = config;
    different.audience = "other";
    try std.testing.expectError(error.InvalidToken, verify(a, different, token, null, 10));
    different = config;
    different.issuer = "other";
    try std.testing.expectError(error.InvalidToken, verify(a, different, token, null, 10));
    different = config;
    different.key = "different fixture key";
    try std.testing.expectError(error.InvalidToken, verify(a, different, token, null, 10));

    const unsupported = try signTestToken(a,
        \\{"alg":"none"}
    , payload, config.key);
    try std.testing.expectError(error.InvalidToken, verify(a, config, unsupported, null, 10));
    const malformed = try signTestToken(a,
        \\{"alg":"HS256","alg":"HS256"}
    , payload, config.key);
    try std.testing.expectError(error.InvalidToken, verify(a, config, malformed, null, 10));
}

test {
    _ = jwks;
    _ = @import("auth_hook.zig");
}
