//! The sockets under an HTTP/1.1 server built on std.http.Server: a listener
//! only one process can hold, idle and slow clients that take no worker,
//! deadlines on reads and writes, and a strict check of request heads.

/// Holds connections until a request has arrived, then hands them to a crew.
pub const Dispatcher = @import("dispatcher.zig");
/// Answers those requests, so many at a time.
pub const Crew = @import("crew.zig");
pub const DeadlineReader = @import("deadline_reader.zig");
pub const DeadlineWriter = @import("deadline_writer.zig");
pub const listen = @import("listener.zig").listen;
pub const wellFormed = @import("head.zig").wellFormed;
pub const websocket = @import("websocket.zig");
pub const setNonblocking = @import("socket_deadline.zig").setNonblocking;
pub const waitForPeer = @import("socket_deadline.zig").wait;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("head.zig");
    _ = websocket;
}
