//! The stock server: the public server package with no application commands.

const std = @import("std");
const server = @import("pg_gql_server");

pub const std_options: std.Options = .{ .logFn = server.logFn };

pub fn main(init: std.process.Init.Minimal) u8 {
    return server.main(init, .{});
}
