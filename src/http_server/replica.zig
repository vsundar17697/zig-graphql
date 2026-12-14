//! A read replica, used while it holds everything committed longer ago than
//! the bound, and is still a standby. See docs/decisions/0026.
const std = @import("std");
const pg_gql = @import("pg_gql");
const Pool = pg_gql.pg_wire.Pool;

const interval_ms = 250;
const statement_ms = 1000;
/// Positions of the primary, one for each interval, the oldest overwritten.
const history = 256;
pub const max_lag_limit_ms = (history - 8) * interval_ms;

const Sample = struct { at_ms: i64 = 0, lsn: [24]u8 = undefined, len: u8 = 0 };

pub const Replica = struct {
    /// What routes call it.
    name: []const u8 = "replica",
    pool: Pool,
    max_lag_ms: i64,
    /// False until the first look says otherwise.
    usable: std.atomic.Value(bool) = .init(false),
    samples: [history]Sample = @splat(.{}),
    next: usize = 0,

    /// Looks at both until `stopping`.
    pub fn watch(self: *Replica, io: std.Io, primary: *Pool, stopping: *std.atomic.Value(bool)) void {
        while (!stopping.load(.acquire)) {
            const usable = self.look(io, primary) catch false;
            if (usable != self.usable.swap(usable, .monotonic))
                std.log.info("read replica {s}", .{if (usable) "in use" else "not in use: reads go to the primary"});
            std.Io.sleep(io, .fromMilliseconds(interval_ms), .awake) catch return;
        }
    }

    fn look(self: *Replica, io: std.Io, primary: *Pool) !bool {
        const now = pg_gql.pg_wire.monotonicMs();
        // A busy primary is not asked this time; its last positions stand.
        if (primary.acquireIfAvailable(io) catch null) |found| {
            var lease = found;
            defer lease.release(io);
            lease.conn.deadline_ms = now + statement_ms;
            var answer = lease.conn.query("SELECT pg_catalog.pg_current_wal_lsn()::text", &.{}) catch |err| {
                lease.markBrokenUnless(err);
                return err;
            };
            defer answer.deinit();
            const lsn = answer.rows[0].columns[0].?;
            const sample = &self.samples[self.next % history];
            sample.at_ms = now;
            sample.len = @intCast(@min(lsn.len, sample.lsn.len));
            @memcpy(sample.lsn[0..sample.len], lsn[0..sample.len]);
            self.next += 1;
        }
        const wanted = self.required(now) orelse return false;
        var lease = try self.pool.acquire(io);
        defer lease.release(io);
        lease.conn.deadline_ms = pg_gql.pg_wire.monotonicMs() + statement_ms;
        var answer = lease.conn.query("SELECT pg_catalog.pg_is_in_recovery() AND pg_catalog.pg_last_wal_replay_lsn() >= $1::pg_lsn", &.{.{ .text = wanted }}) catch |err| {
            lease.markBrokenUnless(err);
            return err;
        };
        defer answer.deinit();
        const answered = answer.rows[0].columns[0] orelse return false;
        return std.mem.eql(u8, answered, "t");
    }

    /// The earliest position seen within the bound: a replica that has it has
    /// everything older. None where the primary has not answered that lately.
    fn required(self: *const Replica, now: i64) ?[]const u8 {
        var found: ?*const Sample = null;
        for (&self.samples) |*sample| {
            if (sample.len == 0 or sample.at_ms < now - self.max_lag_ms) continue;
            if (found == null or sample.at_ms < found.?.at_ms) found = sample;
        }
        return if (found) |sample| sample.lsn[0..sample.len] else null;
    }
};

test "a replica must have what the primary had at the start of the bound" {
    var replica: Replica = .{ .pool = undefined, .max_lag_ms = 1000 };
    try std.testing.expect(replica.required(5000) == null);
    for ([_]struct { i64, []const u8 }{ .{ 3900, "0/1" }, .{ 4200, "0/2" }, .{ 4900, "0/3" } }, 0..) |sample, i| {
        replica.samples[i].at_ms = sample[0];
        replica.samples[i].len = @intCast(sample[1].len);
        @memcpy(replica.samples[i].lsn[0..sample[1].len], sample[1]);
    }
    try std.testing.expectEqualStrings("0/2", replica.required(5000).?);
    try std.testing.expect(replica.required(6000) == null);
}
