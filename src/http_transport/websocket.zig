//! RFC 6455 frames as a server reads and writes them. It holds no connection
//! and waits for nothing: a frame is taken from what has arrived.

const std = @import("std");

pub const Opcode = enum(u4) { continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10, _ };

pub const Frame = struct {
    opcode: Opcode,
    /// The last of its message.
    last: bool,
    payload: []u8,
    /// Bytes it took, header included.
    size: usize,
};

/// The first frame in `bytes`, unmasked in place: take it off before asking
/// again. Null while it is not whole.
pub fn next(bytes: []u8, limit: usize) error{ Malformed, TooLarge }!?Frame {
    if (bytes.len < 2) return null;
    const opcode: Opcode = @fromBackingInt(@as(u4, @truncate(bytes[0])));
    const last = bytes[0] & 0x80 != 0;
    // No extension is agreed on that would use the reserved bits, and a client
    // must mask what it sends.
    if (bytes[0] & 0x70 != 0 or bytes[1] & 0x80 == 0) return error.Malformed;
    const short = bytes[1] & 0x7f;
    switch (opcode) {
        .continuation, .text, .binary => {},
        .close, .ping, .pong => if (!last or short > 125) return error.Malformed,
        _ => return error.Malformed,
    }
    const extended: usize = switch (short) {
        126 => 2,
        127 => 8,
        else => 0,
    };
    if (bytes.len < 2 + extended) return null;
    const length: u64 = switch (short) {
        126 => std.mem.readInt(u16, bytes[2..4], .big),
        127 => std.mem.readInt(u64, bytes[2..10], .big),
        else => short,
    };
    if (length > limit) return error.TooLarge;
    const start = 2 + extended + 4;
    const size = start + @as(usize, @intCast(length));
    if (bytes.len < size) return null;
    const mask = bytes[start - 4 ..][0..4].*;
    const payload = bytes[start..size];
    for (payload, 0..) |*byte, index| byte.* ^= mask[index % 4];
    return .{ .opcode = opcode, .last = last, .payload = payload, .size = size };
}

/// What goes before `length` bytes sent as one message.
pub fn header(buffer: *[10]u8, opcode: Opcode, length: usize) []const u8 {
    buffer[0] = 0x80 | @as(u8, @backingInt(opcode));
    if (length <= 125) {
        buffer[1] = @intCast(length);
        return buffer[0..2];
    }
    if (length <= std.math.maxInt(u16)) {
        buffer[1] = 126;
        std.mem.writeInt(u16, buffer[2..4], @intCast(length), .big);
        return buffer[0..4];
    }
    buffer[1] = 127;
    std.mem.writeInt(u64, buffer[2..10], length, .big);
    return buffer[0..10];
}

test "a frame is taken once all of it is there, and unmasked" {
    // RFC 6455 section 5.7: a masked "Hello".
    const sent = [_]u8{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 };
    for (0..sent.len) |length| {
        var part = sent;
        try std.testing.expectEqual(null, try next(part[0..length], 100));
    }
    var whole = sent ++ [_]u8{0x81};
    const frame = (try next(&whole, 100)).?;
    try std.testing.expectEqualStrings("Hello", frame.payload);
    try std.testing.expectEqual(sent.len, frame.size);
    try std.testing.expect(frame.last and frame.opcode == .text);
}

test "what a client may not send is refused before its payload" {
    var buffer: [14]u8 = undefined;
    for ([_][]const u8{
        &.{ 0x81, 0x05 }, // not masked
        &.{ 0xc1, 0x85 }, // a reserved bit
        &.{ 0x83, 0x80 }, // an unknown opcode
        &.{ 0x09, 0x80 }, // a ping in parts
        &.{ 0x88, 0xfe }, // a close over 125 bytes
    }) |bytes| {
        @memcpy(buffer[0..bytes.len], bytes);
        try std.testing.expectError(error.Malformed, next(buffer[0..bytes.len], 100));
    }
    var large = [_]u8{ 0x81, 0xff } ++ @as([8]u8, @splat(0xff));
    try std.testing.expectError(error.TooLarge, next(&large, 100));
}

test "a written header says the length in as few bytes as it takes" {
    var buffer: [10]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 125 }, header(&buffer, .text, 125));
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 126, 0, 126 }, header(&buffer, .text, 126));
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 127, 0, 0, 0, 0, 0, 1, 0, 0 }, header(&buffer, .binary, 65536));
}
