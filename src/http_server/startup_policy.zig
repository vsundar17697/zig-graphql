//! Fail-closed startup and request-origin rules (G1.01). Pure functions: the
//! server refuses to start on any violation, and there is no override flag.

const std = @import("std");
const SslMode = @import("pg_gql").pg_wire.Connection.Options.SslMode;

/// True only for names that cannot leave this machine. A comma-separated libpq
/// host list qualifies only if every entry does.
pub fn isLoopbackHost(hosts: []const u8) bool {
    var entries = std.mem.splitScalar(u8, hosts, ',');
    while (entries.next()) |host| {
        if (host.len > 0 and host[0] == '/') continue; // Unix socket directory
        if (std.ascii.eqlIgnoreCase(host, "localhost")) continue;
        const address = std.Io.net.IpAddress.parse(host, 0) catch return false;
        switch (address) {
            .ip4 => |ip| if (ip.bytes[0] != 127) return false,
            .ip6 => |ip| if (!std.mem.eql(u8, &ip.bytes, &[16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 })) return false,
        }
    }
    return true;
}

/// Running without credentials needs both an explicit opt-in and a loopback
/// listener. Credentials and dev mode together are contradictory.
pub fn checkAuth(has_admin_secret: bool, dev_mode: bool, listen_host: []const u8) !void {
    if (has_admin_secret) {
        if (dev_mode) return error.DevModeWithCredentials;
        return;
    }
    if (!dev_mode) return error.UnconfiguredAuthentication;
    if (!isLoopbackHost(listen_host)) return error.DevModeRequiresLoopbackListener;
}

/// Remote databases require full certificate and host-name verification.
/// `hostaddr` is libpq's PGHOSTADDR, which would silently redirect `host`.
pub fn databaseSslMode(host: []const u8, hostaddr: ?[]const u8, requested: ?SslMode, root_cert: ?[]const u8) !SslMode {
    if (isLoopbackHost(host) and (hostaddr == null or isLoopbackHost(hostaddr.?)))
        return requested orelse .prefer;
    if ((requested orelse .verify_full) != .verify_full) return error.RemoteDatabaseRequiresVerifyFull;
    const cert = root_cert orelse return error.RemoteDatabaseRequiresRootCertificate;
    if (cert.len == 0) return error.RemoteDatabaseRequiresRootCertificate;
    return .verify_full;
}

/// `http(s)://host[:port]`, nothing else: no wildcard, `null`, path or userinfo.
fn originHost(origin: []const u8) ?[]const u8 {
    const rest = if (std.mem.startsWith(u8, origin, "http://"))
        origin["http://".len..]
    else if (std.mem.startsWith(u8, origin, "https://"))
        origin["https://".len..]
    else
        return null;
    for (rest) |c| if (c <= ' ' or c == '/' or c == '*' or c == '@' or c == '?' or c == '#' or c == ',') return null;
    return authorityHost(rest);
}

/// The host part of `host[:port]` or `[v6][:port]`; null when malformed.
pub fn authorityHost(authority: []const u8) ?[]const u8 {
    if (authority.len == 0) return null;
    var host = authority;
    var port: []const u8 = "";
    if (authority[0] == '[') {
        const end = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        host = authority[1..end];
        port = authority[end + 1 ..];
    } else if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port = authority[colon..];
    }
    if (port.len > 0) {
        if (port[0] != ':') return null;
        _ = std.fmt.parseInt(u16, port[1..], 10) catch return null;
    }
    return if (host.len == 0 or std.mem.indexOfScalar(u8, host, ',') != null or host[0] == '/') null else host;
}

pub fn checkCorsOrigins(list: []const u8) !void {
    if (list.len == 0) return;
    var entries = std.mem.splitScalar(u8, list, ',');
    while (entries.next()) |origin| {
        if (origin.len > max_origin or originHost(origin) == null) return error.InvalidCorsOrigin;
    }
}

pub const max_origin = 255;

/// A browser request is served only from a listed origin, or, in dev mode,
/// from a page on this machine.
pub fn originAllowed(origin: []const u8, list: []const u8, dev_mode: bool) bool {
    if (origin.len > max_origin) return false;
    const host = originHost(origin) orelse return false;
    if (dev_mode and isLoopbackHost(host)) return true;
    var entries = std.mem.splitScalar(u8, list, ',');
    while (entries.next()) |allowed| if (std.mem.eql(u8, origin, allowed)) return true;
    return false;
}

test "loopback detection rejects anything that can leave the machine" {
    for ([_][]const u8{ "127.0.0.1", "127.8.9.1", "::1", "localhost", "LOCALHOST", "/var/run/postgresql", "localhost,127.0.0.1" }) |host|
        try std.testing.expect(isLoopbackHost(host));
    for ([_][]const u8{ "", "0.0.0.0", "::", "10.0.0.1", "db", "localhost.example.com", "127.0.0.1.nip.io", "localhost,db" }) |host|
        try std.testing.expect(!isLoopbackHost(host));
}

test "startup refuses unconfigured or exposed unauthenticated servers" {
    try checkAuth(true, false, "0.0.0.0");
    try checkAuth(false, true, "127.0.0.1");
    try std.testing.expectError(error.UnconfiguredAuthentication, checkAuth(false, false, "127.0.0.1"));
    try std.testing.expectError(error.DevModeRequiresLoopbackListener, checkAuth(false, true, "0.0.0.0"));
    try std.testing.expectError(error.DevModeWithCredentials, checkAuth(true, true, "127.0.0.1"));
}

test "remote databases require verify-full with a root certificate" {
    try std.testing.expectEqual(SslMode.prefer, try databaseSslMode("127.0.0.1", null, null, null));
    try std.testing.expectEqual(SslMode.disable, try databaseSslMode("localhost", null, .disable, null));
    try std.testing.expectEqual(SslMode.verify_full, try databaseSslMode("db.internal", null, null, "ca.crt"));
    for ([_]SslMode{ .disable, .allow, .prefer, .require, .verify_ca }) |weak|
        try std.testing.expectError(error.RemoteDatabaseRequiresVerifyFull, databaseSslMode("db.internal", null, weak, "ca.crt"));
    try std.testing.expectError(error.RemoteDatabaseRequiresRootCertificate, databaseSslMode("db.internal", null, null, null));
    try std.testing.expectError(error.RemoteDatabaseRequiresRootCertificate, databaseSslMode("db.internal", null, null, ""));
    try std.testing.expectError(error.RemoteDatabaseRequiresVerifyFull, databaseSslMode("localhost", "10.0.0.5", .disable, null));
}

test "CORS accepts only exact listed origins and never wildcards" {
    try checkCorsOrigins("https://app.example.com,http://localhost:5173");
    for ([_][]const u8{ "*", "null", "https://*.example.com", "https://app.example.com/", "app.example.com", "https://a.com,", "https://u@a.com", "https://a.com:x" }) |bad|
        try std.testing.expectError(error.InvalidCorsOrigin, checkCorsOrigins(bad));
    const list = "https://app.example.com";
    try std.testing.expect(originAllowed("https://app.example.com", list, false));
    try std.testing.expect(!originAllowed("https://app.example.com.evil.test", list, false));
    try std.testing.expect(!originAllowed("http://app.example.com", list, false));
    try std.testing.expect(!originAllowed("http://localhost:5173", list, false));
    try std.testing.expect(originAllowed("http://localhost:5173", "", true));
    try std.testing.expect(originAllowed("http://[::1]:5173", "", true));
    try std.testing.expect(!originAllowed("https://evil.test", "", true));
    try std.testing.expect(!originAllowed("null", "", true));
}
