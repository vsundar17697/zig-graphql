//! What a caller who is not let in is told. A GraphQL client reads v2's words and code, and acts on
//! them: `invalid-jwt` makes it fetch a new token. A REST client gets a problem document. The HTTP
//! status is 401 or 403 for both, where v2 answers GraphQL with 200.
const std = @import("std");
const json = @import("json");
const Refusal = @import("jwt_session.zig").Refusal;
const rest_route = @import("rest_route.zig");
const routes = @import("routes.zig");

pub const Refused = struct {
    status: std.http.Status = .unauthorized,
    code: []const u8 = "access-denied",
    message: []const u8,
    /// The code of the problem document.
    problem: []const u8 = "unauthenticated",
};

pub const secret_missing: Refused = .{ .message = "\"x-hasura-admin-secret\" required, but not found" };
pub const secret_wrong: Refused = .{ .message = "invalid \"x-hasura-admin-secret\"" };
pub const token_missing: Refused = .{ .code = "invalid-headers", .message = "Missing 'Authorization' or 'Cookie' header in JWT authentication mode" };
pub const token_malformed: Refused = .{ .code = "invalid-headers", .message = "Malformed Authorization header" };
/// Two tokens, or a token beside the admin secret: none is chosen.
pub const credentials_conflict: Refused = .{ .code = "invalid-headers", .message = "a request carries one credential" };
pub const identity_missing: Refused = .{ .message = "a signed identity is required", .problem = "identity_required" };
pub const origin_missing: Refused = .{ .status = .forbidden, .message = "a cookie token writes and posts only with an allowed Origin", .problem = "origin_required" };
pub const token_elsewhere: Refused = .{ .status = .forbidden, .message = "token access is limited to application APIs", .problem = "forbidden" };
/// The caller may have the role, and this server does not.
pub const role_unknown: Refused = .{ .status = .forbidden, .message = "requested role is unavailable", .problem = "forbidden" };
pub const hook_refused: Refused = .{ .message = "Authentication hook unauthorized this request" };
pub const hook_failed: Refused = .{ .status = .service_unavailable, .code = "unexpected", .message = "Invalid response from authorization hook", .problem = "unavailable" };

/// Why a token was refused, which its bearer may know.
pub fn token(err: Refusal) Refused {
    return switch (err) {
        // What clients written for v2 look for.
        error.TokenExpired => .{ .code = "invalid-jwt", .message = "Could not verify JWT: JWTExpired" },
        error.RoleNotAllowed => .{ .status = .forbidden, .message = "Your requested role is not in allowed roles", .problem = "forbidden" },
        error.MissingClaims => .{ .code = "jwt-invalid-claims", .message = "the token has no claims where this server looks for them" },
        error.InvalidClaims => .{ .code = "jwt-invalid-claims", .message = "the token's claims are not of the form this server expects" },
        error.MissingDefaultRole => .{ .code = "jwt-missing-role-claims", .message = "JWT claim does not contain \"x-hasura-default-role\"" },
        error.MissingAllowedRoles => .{ .code = "jwt-missing-role-claims", .message = "JWT claim does not contain \"x-hasura-allowed-roles\"" },
        error.TokenNotYetValid => .{ .code = "invalid-jwt", .message = "Could not verify JWT: JWTNotYetValid" },
        error.NoExpiry => .{ .code = "invalid-jwt", .message = "Could not verify JWT: it does not say when it expires" },
        error.WrongIssuer => .{ .code = "invalid-jwt", .message = "Could not verify JWT: JWTNotInIssuer" },
        error.WrongAudience => .{ .code = "invalid-jwt", .message = "Could not verify JWT: JWTNotInAudience" },
        error.WrongSignature => .{ .code = "invalid-jwt", .message = "Could not verify JWT: JWSError JWSInvalidSignature" },
        error.MalformedToken => .{ .code = "invalid-jwt", .message = "Could not verify JWT: it is not a signed token" },
    };
}

pub fn answer(request: *std.http.Server.Request, rest: bool, refused: Refused) !void {
    if (rest) return rest_route.problem(request, refused.status, refused.problem);
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try json.write(&writer, .{ .errors = &[_]struct { message: []const u8, extensions: struct { path: []const u8 = "$", code: []const u8 } }{
        .{ .message = refused.message, .extensions = .{ .code = refused.code } },
    } }, .{});
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "www-authenticate", .value = "Bearer" },
    };
    return routes.respond(request, writer.buffered(), .{
        .status = refused.status,
        .extra_headers = headers[0..if (refused.status == .unauthorized) 3 else 2],
    });
}
