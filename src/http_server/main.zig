//! The stock server: the public server package with no application commands.

const server = @import("pg_gql_server");

pub const std_options: @import("std").Options = .{ .logFn = server.logFn };

pub fn main() !void {
    try server.run(.{});
}
