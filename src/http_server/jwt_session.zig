//! The session in a provider's token: which provider judges it, and the role
//! and session variables of v2's claims.
const std = @import("std");
const jwt = @import("jwt");
pub const layout = @import("claims.zig");

/// Where a request carries a provider's token.
pub const Source = union(enum) {
    /// `Authorization: Bearer <token>`.
    authorization,
    /// The value of this cookie.
    cookie: []const u8,
    /// The whole value of this header.
    header: []const u8,

    fn same(self: Source, other: Source) bool {
        return switch (self) {
            .authorization => other == .authorization,
            .cookie => |name| other == .cookie and std.mem.eql(u8, name, other.cookie),
            .header => |name| other == .header and std.ascii.eqlIgnoreCase(name, other.header),
        };
    }

    /// From v2's `header`: `{"type": "Authorization"}`, or `"Cookie"` or
    /// `"CustomHeader"` with the `name` to read.
    pub fn parse(written: ?WrittenSource) error{InvalidJwtConfiguration}!Source {
        const given = written orelse return .authorization;
        if (std.mem.eql(u8, given.type, "Authorization"))
            return if (given.name == null) .authorization else error.InvalidJwtConfiguration;
        const name = given.name orelse return error.InvalidJwtConfiguration;
        if (name.len == 0 or name.len > 64) return error.InvalidJwtConfiguration;
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) == null)
                return error.InvalidJwtConfiguration;
        }
        if (std.mem.eql(u8, given.type, "Cookie")) return .{ .cookie = name };
        if (!std.mem.eql(u8, given.type, "CustomHeader")) return error.InvalidJwtConfiguration;
        // Headers that already mean something here.
        for ([_][]const u8{ "authorization", "cookie", "host", "origin", "content-type", "content-length", "idempotency-key" }) |taken| {
            if (std.ascii.eqlIgnoreCase(name, taken)) return error.InvalidJwtConfiguration;
        }
        for ([_][]const u8{ "x-hasura-", "x-pg-gql-" }) |taken| {
            if (std.ascii.startsWithIgnoreCase(name, taken)) return error.InvalidJwtConfiguration;
        }
        return .{ .header = name };
    }
};

pub const WrittenSource = struct { type: []const u8, name: ?[]const u8 = null };

/// The token a request carries, wherever a provider looks for one.
pub const Carried = struct {
    token: ?[]const u8 = null,
    source: Source = .authorization,
    /// More than one, so none is chosen.
    conflict: bool = false,

    pub fn add(self: *Carried, providers: []const Config, header: std.http.Header) void {
        for (providers, 0..) |config, index| {
            // Providers that look in one place see one token.
            for (providers[0..index]) |earlier| {
                if (earlier.source.same(config.source)) break;
            } else switch (config.source) {
                .authorization => if (std.ascii.eqlIgnoreCase(header.name, "authorization") and header.value.len > 7 and
                    std.ascii.eqlIgnoreCase(header.value[0..7], "Bearer ")) self.take(config.source, header.value[7..]),
                .header => |name| if (std.ascii.eqlIgnoreCase(header.name, name)) self.take(config.source, header.value),
                .cookie => |name| if (std.ascii.eqlIgnoreCase(header.name, "cookie")) {
                    var pairs = std.mem.splitScalar(u8, header.value, ';');
                    while (pairs.next()) |written| {
                        const pair = std.mem.trim(u8, written, " \t");
                        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                        if (!std.mem.eql(u8, pair[0..equals], name)) continue;
                        var value = pair[equals + 1 ..];
                        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
                        // A cleared cookie is no token.
                        if (value.len != 0) self.take(config.source, value);
                    }
                },
            }
        }
    }

    fn take(self: *Carried, source: Source, token: []const u8) void {
        if (self.token != null) self.conflict = true;
        self.token = token;
        self.source = source;
    }
};

pub const Config = struct {
    token: jwt.Config,
    /// Where the session is in the payload.
    claims: layout.Layout = .{ .block = .{} },
    source: Source = .authorization,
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
    audience_claim: []const u8 = "aud",
    /// As `PG_GQL_JWT_CLAIMS`.
    claims: ?std.json.Value = null,
    header: ?WrittenSource = null,
    allowed_skew: u32 = 0,
};

/// A wider skew would outlast a token's purpose.
pub const max_skew_seconds = 600;

/// Of the providers reading where the token was found, the one whose issuer it
/// names, not yet verified: only that provider then judges it.
pub fn provider(arena: std.mem.Allocator, providers: []const Config, source: Source, token: []const u8) Error!*const Config {
    var only: ?*const Config = null;
    var count: usize = 0;
    for (providers) |*config| if (config.source.same(source)) {
        only = config;
        count += 1;
    };
    if (count == 1) return only.?;
    const issuer = try jwt.unverifiedIssuer(arena, token);
    for (providers) |*config| {
        if (config.source.same(source) and std.mem.eql(u8, config.token.issuer, issuer)) return config;
    }
    return error.WrongIssuer;
}

pub const Session = struct {
    role: []const u8,
    claims: std.json.ObjectMap,
    subject: ?[]const u8 = null,
    /// When the token stops being accepted, in Unix seconds.
    expires: i64,
};

/// Why a token gives no session.
pub const Refusal = jwt.Refusal || layout.Refusal || error{ MissingDefaultRole, MissingAllowedRoles, RoleNotAllowed };
pub const Error = std.mem.Allocator.Error || Refusal;

pub fn verify(
    arena: std.mem.Allocator,
    config: Config,
    token: []const u8,
    requested_role: ?[]const u8,
    now: i64,
) Error!Session {
    const payload = try jwt.verify(arena, config.token, token, now);
    const session = try layout.session(arena, config.claims, payload);
    const default_role = jwt.stringField(session, "x-hasura-default-role") orelse return error.MissingDefaultRole;
    const roles = session.get("x-hasura-allowed-roles") orelse return error.MissingAllowedRoles;
    if (roles != .array) return error.InvalidClaims;
    const selected = requested_role orelse default_role;
    var allowed = false;
    for (roles.array.items) |role| {
        if (role != .string or role.string.len == 0) return error.InvalidClaims;
        allowed = allowed or std.mem.eql(u8, role.string, selected);
    }
    if (!allowed or std.mem.eql(u8, selected, "admin")) return error.RoleNotAllowed;

    const subject: ?[]const u8 = if (payload.get("sub")) |value| if (value == .string) value.string else null else null;
    return .{ .role = selected, .claims = session, .subject = subject, .expires = jwt.expiry(payload).? +| config.token.skew_seconds };
}

const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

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

test "a token permits only the roles it lists, and never admin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: Config = .{ .token = .{
        .key = "fixture-key-for-test-000000000000",
        .issuer = "fixture",
        .audience = "zig",
    } };
    const token = try signTestToken(a, "{\"alg\":\"HS256\"}",
        \\{"iss":"fixture","aud":"zig","exp":20,"https://hasura.io/jwt/claims":{
        \\"x-hasura-default-role":"user","x-hasura-allowed-roles":["user","reader","admin"],"x-hasura-user-id":"alice"}}
    , config.token.key);
    const session = try verify(a, config, token, null, 10);
    try std.testing.expectEqualStrings("user", session.role);
    try std.testing.expectEqualStrings("alice", session.claims.get("x-hasura-user-id").?.string);
    try std.testing.expectEqualStrings("reader", (try verify(a, config, token, "reader", 19)).role);
    try std.testing.expectError(error.RoleNotAllowed, verify(a, config, token, "admin", 19));
    try std.testing.expectError(error.RoleNotAllowed, verify(a, config, token, "unlisted", 19));
    try std.testing.expectError(error.TokenExpired, verify(a, config, token, null, 20));
    for ([_]struct { []const u8, Error }{
        .{ "null", error.InvalidClaims },
        .{ "{\"x-hasura-default-role\":\"user\"}", error.MissingAllowedRoles },
        .{ "{\"x-hasura-allowed-roles\":[\"user\"]}", error.MissingDefaultRole },
        .{ "{\"x-hasura-default-role\":\"user\",\"x-hasura-allowed-roles\":\"user\"}", error.InvalidClaims },
        .{ "{\"x-hasura-default-role\":\"user\",\"x-hasura-allowed-roles\":[\"user\",1]}", error.InvalidClaims },
        .{ "{\"x-hasura-default-role\":\"user\",\"x-hasura-allowed-roles\":[]}", error.RoleNotAllowed },
    }) |case| {
        const payload = try std.fmt.allocPrint(a, "{{\"iss\":\"fixture\",\"aud\":\"zig\",\"exp\":20,\"https://hasura.io/jwt/claims\":{s}}}", .{case[0]});
        try std.testing.expectError(case[1], verify(a, config, try signTestToken(a, "{\"alg\":\"HS256\"}", payload, config.token.key), null, 10));
    }
    const bare = try signTestToken(a, "{\"alg\":\"HS256\"}", "{\"iss\":\"fixture\",\"aud\":\"zig\",\"exp\":20}", config.token.key);
    try std.testing.expectError(error.MissingClaims, verify(a, config, bare, null, 10));
}
