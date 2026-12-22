//! Hasura v2 metadata import.

pub const yaml = @import("yaml.zig");
pub const load = @import("load.zig");
const conversion = @import("convert.zig");
pub const convert = conversion.convert;
pub const Route = conversion.Route;
pub const Report = conversion.Report;
pub const Entry = conversion.Entry;
pub const Class = conversion.Class;
pub const tenants = @import("tenants.zig");
pub const clients = @import("clients.zig");
pub const openapi = @import("openapi.zig");

test {
    _ = yaml;
    _ = load;
    _ = tenants;
    _ = clients;
    _ = openapi;
    _ = @import("convert_test.zig");
}
