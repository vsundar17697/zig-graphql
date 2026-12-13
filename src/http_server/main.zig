//! The stock server: the public server package with no application commands.

const server = @import("pg_gql_server");

pub fn main() !void {
    try server.run(.{});
}
