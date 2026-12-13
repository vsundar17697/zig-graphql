//! The id of the request this thread is serving. Every diagnostic carries it,
//! so a failure can be correlated without logging any request or row data.

threadlocal var buffer: [32]u8 = undefined;
threadlocal var set_len: usize = 0;

/// Accepts exactly 32 lowercase hex digits (a W3C trace id).
pub fn set(value: *const [32]u8) void {
    buffer = value.*;
    set_len = buffer.len;
}

pub fn clear() void {
    set_len = 0;
}

pub fn id() []const u8 {
    return if (set_len == 0) "-" else buffer[0..set_len];
}
