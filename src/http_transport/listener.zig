//! A listening socket with SO_REUSEADDR only. std's `reuse_address` also sets
//! SO_REUSEPORT, which lets a second server bind the same port and silently
//! take a share of its connections.

const std = @import("std");

const Address = extern union {
    any: std.c.sockaddr,
    in: std.c.sockaddr.in,
    in6: std.c.sockaddr.in6,
};

pub fn listen(requested: std.Io.net.IpAddress) error{ AddressInUse, ListenFailed }!std.Io.net.Server {
    var storage: Address = undefined;
    var length: std.c.socklen_t = switch (requested) {
        .ip4 => |ip4| blk: {
            storage = .{ .in = .{ .port = std.mem.nativeToBig(u16, ip4.port), .addr = @bitCast(ip4.bytes) } };
            break :blk @sizeOf(std.c.sockaddr.in);
        },
        .ip6 => |ip6| blk: {
            storage = .{ .in6 = .{
                .port = std.mem.nativeToBig(u16, ip6.port),
                .flowinfo = ip6.flow,
                .addr = ip6.bytes,
                .scope_id = ip6.interface.index,
            } };
            break :blk @sizeOf(std.c.sockaddr.in6);
        },
    };

    const socket = std.c.socket(storage.any.family, std.c.SOCK.STREAM, 0);
    if (socket < 0) return error.ListenFailed;
    errdefer _ = std.c.close(socket);
    const on: c_int = 1;
    // Accepted connections inherit NODELAY. Without it the rest of an answer
    // written in parts waits up to 40 ms for the client to acknowledge the first.
    if (std.c.fcntl(socket, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0 or
        std.c.setsockopt(socket, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, &on, @sizeOf(c_int)) != 0 or
        std.c.setsockopt(socket, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &on, @sizeOf(c_int)) != 0)
        return error.ListenFailed;
    if (std.c.bind(socket, &storage.any, length) != 0)
        return if (std.c.errno(-1) == .ADDRINUSE) error.AddressInUse else error.ListenFailed;
    if (std.c.listen(socket, 128) != 0 or std.c.getsockname(socket, &storage.any, &length) != 0)
        return error.ListenFailed;

    // Port 0 asks the system for one; report the one it chose.
    var address = requested;
    switch (address) {
        .ip4 => |*ip4| ip4.port = std.mem.bigToNative(u16, storage.in.port),
        .ip6 => |*ip6| ip6.port = std.mem.bigToNative(u16, storage.in6.port),
    }
    return .{ .socket = .{ .handle = socket, .address = address }, .options = {} };
}
