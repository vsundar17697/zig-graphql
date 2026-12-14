//! Counting a request against its role's budget, which the replicas share.
const std = @import("std");
const pg_gql = @import("pg_gql");
const engine = pg_gql.engine;

const ServerContext = @import("graphql_route.zig").ServerContext;

/// How long a request waits to be counted.
const statement_ms = 1000;

pub const Verdict = enum { admitted, limited, unavailable };

pub fn take(io: std.Io, ctx: *const ServerContext, role: *const engine.Role) Verdict {
    const rate = role.controls.rate orelse return .admitted;
    const now = pg_gql.pg_wire.monotonicMs();
    if (now < rate.spent_until_ms.load(.monotonic)) return .limited;
    const taken = count(io, ctx, rate) catch |err| {
        _ = ctx.metrics.limiter_outages.fetchAdd(1, .monotonic);
        std.log.warn("rate limiter unavailable: {t}", .{err});
        return if (rate.outage == .admit) .admitted else .unavailable;
    };
    if (taken.admitted) return .admitted;
    // Nothing is left to ask about until the minute ends.
    rate.spent_until_ms.store(now + taken.reset_ms, .monotonic);
    return .limited;
}

fn count(io: std.Io, ctx: *const ServerContext, rate: *const engine.controls.Rate) !engine.rate_store.Taken {
    var lease = try ctx.pool.acquire(io);
    defer lease.release(io);
    lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
    const tenancy = ctx.tenancy;
    return engine.rate_store.take(lease.conn, .{
        .scope = if (tenancy) |pinned| pinned.schema else "",
        .tenant = if (tenancy) |pinned| pinned.tenant else "",
        .role = rate.role,
    }, rate.limit) catch |err| {
        lease.markBrokenUnless(err);
        return err;
    };
}
