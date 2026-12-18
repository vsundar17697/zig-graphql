//! The application owns its executable: the stock server plus its features.

const server = @import("pg_gql_server");
const reservations = @import("features/reservations/module.zig");

pub fn main() !void {
    try server.run(.{ .modules = &.{reservations.module} });
}
