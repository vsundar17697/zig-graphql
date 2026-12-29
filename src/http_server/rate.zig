//! Counting a request against its role's budget, which the replicas share.
const std = @import("std");
const json = @import("json");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;

const ServerContext = @import("graphql_route.zig").ServerContext;
const routes = @import("routes.zig");
const handler_call = @import("handler_call.zig");

/// How long a request waits to be counted.
const statement_ms = 1000;

pub const Verdict = enum { admitted, limited, unavailable };

pub fn take(io: std.Io, ctx: *const ServerContext, session: engine.Session) Verdict {
    const rate = session.role.controls.rate orelse return .admitted;
    const now = pg_gql.pg_wire.monotonicMs();
    // What is spent is remembered only of a budget there is one of: not where
    // each of many tenants has its own.
    const shared = rate.key.len == 0 and (if (ctx.tenancy) |tenancy| tenancy.rows == null else true);
    if (shared and now < rate.spent_until_ms.load(.monotonic)) return .limited;
    const taken = count(io, ctx, rate, session, now) catch |err| {
        _ = ctx.metrics.limiter_outages.fetchAdd(1, .monotonic);
        std.log.warn("rate limiter unavailable: {t}", .{err});
        return if (rate.outage == .admit) .admitted else .unavailable;
    };
    if (taken.admitted) return .admitted;
    // Nothing is left to ask about until the minute ends.
    if (shared) rate.spent_until_ms.store(now + taken.reset_ms, .monotonic);
    return .limited;
}

/// The budget's name: the role, and under it a digest of the key's values, so
/// no address or claim is stored.
fn bucketName(a: std.mem.Allocator, ctx: *const ServerContext, rate: *const engine.controls.Rate, session: engine.Session) ![]const u8 {
    if (rate.key.len == 0) return rate.role;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    const variables = try handler_call.sessionVariables(a, session);
    for (rate.key) |name| {
        if (std.mem.eql(u8, name, "ip")) {
            hash.update(clientAddress(ctx));
        } else if (variables.object.get(name)) |value| {
            hash.update(try json.text(a, value));
        }
        hash.update("\x00");
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return std.fmt.allocPrint(a, "{s}\n{s}", .{ rate.role, &std.fmt.bytesToHex(digest, .lower) });
}

/// The last entry of the header a proxy appends to, where one is named, and
/// otherwise the address the connection is from.
fn clientAddress(ctx: *const ServerContext) []const u8 {
    if (ctx.client_ip_header.len != 0) {
        var found: []const u8 = "";
        var sent = std.http.HeaderIterator.init(routes.client_head);
        while (sent.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, ctx.client_ip_header)) continue;
            const from = if (std.mem.lastIndexOfScalar(u8, header.value, ',')) |at| at + 1 else 0;
            found = std.mem.trim(u8, header.value[from..], " \t");
        }
        if (found.len != 0) return found;
    }
    return switch (routes.client_peer) {
        .ip4 => |*address| &address.bytes,
        .ip6 => |*address| &address.bytes,
    };
}

fn count(io: std.Io, ctx: *const ServerContext, rate: *engine.controls.Rate, session: engine.Session, now: i64) !engine.rate_store.Taken {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const bucket = try bucketName(arena.allocator(), ctx, rate, session);
    var lease = try ctx.pool.acquire(io);
    defer lease.release(io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
    const minute = @divFloor(now, std.time.ms_per_min);
    if (rate.key.len != 0 and rate.pruned.swap(minute, .monotonic) != minute) engine.rate_store.prune(lease.conn) catch |err| {
        lease.markBrokenUnless(err);
        return err;
    };
    const tenancy = ctx.tenancy;
    return engine.rate_store.take(lease.conn, .{
        .scope = if (tenancy) |pinned| pinned.schema else "",
        .tenant = if (tenancy) |pinned| pinned.tenant else "",
        .role = bucket,
    }, rate.limit) catch |err| {
        lease.markBrokenUnless(err);
        return err;
    };
}
