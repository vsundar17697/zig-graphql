//! The id of the request this thread is serving. Every diagnostic carries it,
//! so a failure can be correlated without logging any request or row data.

threadlocal var buffer: [32]u8 = undefined;
threadlocal var set_len: usize = 0;
threadlocal var failed_state: ?[5]u8 = null;

/// Accepts exactly 32 lowercase hex digits (a W3C trace id).
pub fn set(value: *const [32]u8) void {
    buffer = value.*;
    set_len = buffer.len;
    failed_state = null;
}

pub fn clear() void {
    set_len = 0;
}

pub fn id() []const u8 {
    return if (set_len == 0) "-" else buffer[0..set_len];
}

/// Remembers the SQLSTATE of this request's last database error.
pub fn databaseFailed(code: []const u8) void {
    if (code.len == 5) failed_state = code[0..5].*;
}

pub fn sqlstate() ?[5]u8 {
    return failed_state;
}
