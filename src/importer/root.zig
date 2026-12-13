//! Hasura v2 metadata import.

pub const yaml = @import("yaml.zig");
pub const load = @import("load.zig");
const conversion = @import("convert.zig");
pub const convert = conversion.convert;
pub const Report = conversion.Report;
pub const Entry = conversion.Entry;
pub const Class = conversion.Class;

test {
    _ = yaml;
    _ = load;
    _ = @import("convert_test.zig");
}
