//! The application owns its executable: the stock server plus its features.

const std = @import("std");
const server = @import("pg_gql_server");
const reservations = @import("features/reservations/module.zig");

pub const std_options = server.std_options;

pub fn main(init: std.process.Init.Minimal) u8 {
    return server.main(init, .{ .modules = &.{reservations.module} });
}
